import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/relay/local_relay.dart';

void main() {
  const mib = 1024 * 1024;
  const size = 2080273750;
  final relay = LocalRelay.instance;
  final requests = <String?>[];
  late HttpServer upstream;
  late Directory dir;
  late HttpClient client;
  late Uri endpoint;
  var changeTag = false;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('misa-bili-');
    await relay.start(
      fileRoot: dir.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
      cacheDir: () => dir.path,
      cacheEnabled: () => true,
    );
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      final range = req.headers.value('range');
      requests.add(range);
      final total = req.uri.path == '/short.mp4' ? mib + 6 : size;
      final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range ?? '');
      if (m == null || req.headers.value('referer') == null) {
        res.statusCode = 400;
        await res.close();
        return;
      }
      final start = int.parse(m[1]!);
      final end = min(total - 1, int.parse(m[2]!));
      final length = end - start + 1;
      if (length > 8 * mib) {
        res.statusCode = 416;
        await res.close();
        return;
      }
      res.statusCode = 206;
      res.headers.set('Content-Type', 'video/mp4');
      res.headers.set('Content-Range', 'bytes $start-$end/$total');
      res.headers.set('ETag', changeTag && start > 0 ? '"v2"' : '"v1"');
      res.contentLength = length;
      final data = Uint8List(length);
      data.first = (start ~/ mib) % 256;
      data.last = end % 256;
      res.add(data);
      await res.close();
    });
  });
  setUp(() {
    client = HttpClient();
    requests.clear();
    changeTag = false;
    endpoint = Uri.parse(
      relay.playUrl(
        'http://127.0.0.1:${upstream.port}/video.mp4',
        provider: 'bili',
      ),
    );
  });
  tearDown(() => client.close(force: true));
  tearDownAll(() async {
    await relay.stop();
    await upstream.close(force: true);
    await dir.delete(recursive: true);
  });

  test('长 MP4 头部限量且不丢失总长，允许立即跳至文件尾', () async {
    final req = await client.getUrl(endpoint);
    req.headers.set('range', 'bytes=0-');
    final response = await req.close();
    expect(requests.first, 'bytes=0-${mib - 1}');
    expect(response.statusCode, 206);
    expect(response.contentLength, size);
    expect(
      response.headers.value('content-range'),
      'bytes 0-${size - 1}/$size',
    );
    expect(response.headers.value('accept-ranges'), 'bytes');
    await response.first;
    final tail = await client.getUrl(endpoint);
    tail.headers.set('range', 'bytes=${size - 1024}-');
    final result = await tail.close();
    expect(result.statusCode, 206);
    expect(result.contentLength, 1024);
    expect(
      result.headers.value('content-range'),
      'bytes ${size - 1024}-${size - 1}/$size',
    );
    expect((await result.expand((e) => e).last), (size - 1) % 256);
  });

  test('无 Range 仍是完整 200，跨块时字节连续', () async {
    final uri = Uri.parse(
      relay.playUrl(
        'http://127.0.0.1:${upstream.port}/short.mp4',
        provider: 'bili',
      ),
    );
    final response = await (await client.getUrl(uri)).close();
    expect(response.statusCode, 200);
    expect(response.headers.value('content-range'), isNull);
    expect(response.contentLength, mib + 6);
    final bytes = await response.fold(BytesBuilder(), (b, e) => b..add(e));
    expect(bytes.takeBytes().sublist(mib - 1), [255, 1, 0, 0, 0, 0, 5]);
    expect(requests, ['bytes=0-${mib - 1}', 'bytes=$mib-${mib + 5}']);
  });

  test('连续三次跨段取流后按指定结束位置停止', () async {
    final req = await client.getUrl(endpoint);
    final last = mib * 17 + 3;
    req.headers.set('range', 'bytes=0-$last');
    final response = await req.close();
    expect(response.statusCode, 206);
    expect(response.headers.value('content-range'), 'bytes 0-$last/$size');
    expect(await response.fold<int>(0, (sum, c) => sum + c.length), last + 1);
    expect(requests, [
      'bytes=0-${mib - 1}',
      'bytes=$mib-${mib * 9 - 1}',
      'bytes=${mib * 9}-${mib * 17 - 1}',
      'bytes=${mib * 17}-$last',
    ]);
    // 已写入前面的缓存块后，重新起播不能把整集截断在第一块。
    final again = await client.getUrl(endpoint);
    again.headers.set('range', 'bytes=0-');
    final replay = await again.close();
    expect(replay.contentLength, size);
    await replay.first;
  });

  test('跨块不拼接已变化的资源', () async {
    changeTag = true;
    // 使用独立资源，确保请求真的跨越两次上游读取，不命中上一用例的缓存。
    final uri = Uri.parse(
      relay.playUrl(
        'http://127.0.0.1:${upstream.port}/changed.mp4',
        provider: 'bili',
      ),
    );
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=0-${mib + 5}');
    final response = await req.close();
    await expectLater(
      response.drain<void>().timeout(const Duration(seconds: 4)),
      throwsA(isA<HttpException>()),
    );
  });

  test('DASH 分片不加入 MP4 分段策略', () async {
    final uri = Uri.parse(
      relay.playUrl(
        'http://127.0.0.1:${upstream.port}/track.m4s',
        provider: 'bili',
      ),
    );
    final response = await (await client.getUrl(uri)).close();
    await response.drain<void>();
    expect(requests, [null]);
  });
}
