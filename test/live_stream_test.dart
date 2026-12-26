import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/live/live_stream.dart';
import 'package:kniephos/services/live_parser.dart';
import 'package:kniephos/services/parse/parse_service.dart';
import 'package:kniephos/services/relay/local_relay.dart';

void main() {
  late LiveStreamSession session;
  setUp(() => session = LiveStreamSession());
  tearDown(() => session.close());

  Future<LivePlayback> open(
    String url, {
    SniffFn? sniff,
    Map<String, String>? headers,
  }) => session.prepare(
    url,
    headers: headers ?? {},
    sniff: sniff ?? (_) async => fail('不应嗅探'),
    allowProxy: (_) async => false,
  );

  test('网页台保留带井号的路由、备选线路和嗅探结果的请求头', () async {
    final groups = LiveParser.parseToGroups(
      '电视台,webview://https://example.org/#/live?id=8#https://backup.example.org/a.m3u8',
    );
    final urls = groups.single.channels.single.urls;
    expect(urls, hasLength(2));
    final result = await open(
      urls.first,
      sniff: (page) async {
        expect(page, 'https://example.org/#/live?id=8');
        return const SniffHit(
          url: 'https://media.example.org/get?id=4',
          headers: {'Referer': 'https://example.org/'},
          webMediaKind: WebMediaKind.hls,
        );
      },
      headers: {'Cookie': 'private'},
    );
    expect(result.hls, isTrue);
    expect(result.headers, {'Referer': 'https://example.org/'});
    expect(result.url, 'https://media.example.org/get?id=4');
    expect((await open(urls.last)).hls, isTrue);
    final mixed = LiveParser.parseToGroups(
      '频道,https://example.org/first.m3u8# webview://https://example.org/#/live',
    );
    expect(mixed.single.channels.single.urls, [
      'https://example.org/first.m3u8',
      'webview://https://example.org/#/live',
    ]);
    expect(
      LiveParser.parseToGroups('频道,webview://file:///etc/passwd'),
      isEmpty,
    );
  });

  test('切台关闭会话后，不使用迟到的嗅探地址', () async {
    await expectLater(
      open(
        'webview://https://example.org/',
        sniff: (_) async {
          await session.close();
          return const SniffHit(url: 'https://example.org/old.m3u8');
        },
      ),
      throwsA(isA<SourceException>()),
    );
  });

  test('TXT 末尾的代理参数与签名、路径中的 @ 独立，必须确认才能连接', () async {
    for (final raw in [
      'https://stream.example.org/x@JSBC',
      'https://example.org/a.m3u8?s=1%2B2&fmt=ts',
    ]) {
      final input = '$raw&socks5=8.8.8.8:1234';
      final split = splitLiveProxy(input);
      expect(split.url, raw);
      expect(split.proxy!.isSocks5, isTrue);
      expect(split.proxy!.port, 1234);
      await expectLater(open(input), throwsA(isA<SourceException>()));
    }
    expect(
      () => splitLiveProxy('https://example.org/&socks5=127.0.0.1:22'),
      throwsA(isA<SourceException>()),
    );
    expect(
      () => splitLiveProxy('http://192.168.1.5/live&socks5=8.8.8.8:1234'),
      throwsA(isA<SourceException>()),
    );
    expect(
      () => splitLiveProxy('rtsp://example.org/live&socks5=8.8.8.8:1234'),
      throwsA(isA<SourceException>()),
    );
  });

  test('频道独立中继仅允许已登记地址，清单和分片均使用频道客户端', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final calls = <String>[];
    server.listen((req) async {
      calls.add(req.uri.path);
      expect(req.headers.value('user-agent'), 'test-live');
      if (req.uri.path == '/a.m3u8') {
        req.response.headers.set(
          'content-type',
          'application/vnd.apple.mpegurl',
        );
        req.response.write('#EXTM3U\n#EXTINF:4,\nseg.ts\n');
      } else {
        req.response.headers.set('content-type', 'video/mp2t');
        req.response.write('data');
      }
      await req.response.close();
    });
    final relay = await LocalRelay.forLive(
      HttpClient()..findProxy = (_) => 'PROXY 127.0.0.1:${server.port}',
    );
    addTearDown(relay.stop);
    final url = relay.playUrl(
      'http://video.example.org/a.m3u8',
      headers: {'User-Agent': 'test-live'},
    );
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    Future<HttpClientResponse> fetch(String u) async =>
        (await client.getUrl(Uri.parse(u))).close();
    expect((await fetch('$url&url=http://other.example.org/')).statusCode, 403);
    expect((await fetch('${relay.baseUrl}/media')).statusCode, 403);
    final playlist = await utf8.decoder.bind(await fetch(url)).join();
    final seg = playlist.trim().split('\n').last;
    expect(seg, startsWith(relay.baseUrl));
    expect(await utf8.decoder.bind(await fetch(seg)).join(), 'data');
    expect(calls, ['/a.m3u8', '/seg.ts']);
    for (var i = 0; i < 3998; i++) {
      relay.playUrl('http://video.example.org/$i.ts');
    }
    expect((await fetch(url)).statusCode, 200);
    relay.playUrl('http://video.example.org/new.ts');
    expect((await fetch(url)).statusCode, 200);
    expect((await fetch(seg)).statusCode, 403);
  });

  test('上游已失效或返回限流信息时不把错误页交给播放器', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      if (req.uri.path == '/missing.php') {
        req.response.statusCode = 404;
      } else {
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"message":"limited"}');
      }
      await req.response.close();
    });
    for (final path in ['/missing.php', '/live']) {
      await expectLater(
        open('http://127.0.0.1:${server.port}$path'),
        throwsA(isA<SourceException>()),
      );
    }
  });

  test('PHP 重定向与 JSON 取址跨站移除凭据，无后缀 HLS 按内容识别', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final calls = <String>[];
    server.listen((req) async {
      calls.add(req.uri.path);
      expect(req.headers.value('user-agent'), 'custom');
      if (req.uri.path == '/php') {
        req.response.statusCode = 302;
        req.response.headers.set('location', '/get.js?id=1');
      } else if (req.uri.path == '/get.js') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'data': {
              'url': 'https://media.example.org/channel.m3u8?token=1%2B2',
            },
          }),
        );
      } else {
        req.response.headers.contentType = ContentType.text;
        req.response.write('#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:8\n');
      }
      await req.response.close();
    });
    final result = await open(
      '$base/php',
      headers: {
        'User-Agent': 'custom',
        'Authorization': 'private',
        'Cookie': 'private',
      },
    );
    expect(result.url, 'https://media.example.org/channel.m3u8?token=1%2B2');
    expect(result.hls, isTrue);
    expect(result.headers, {'User-Agent': 'custom'});
    expect(
      (await open('$base/live', headers: {'user-agent': 'custom'})).hls,
      isTrue,
    );
    expect(calls, ['/php', '/get.js', '/live']);
  });
}
