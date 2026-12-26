// 假 bundle 里的 ${classesJson} 后紧跟分号，花括号是必要的；lint 误判。
// ignore_for_file: unnecessary_brace_in_string_interps
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/js_spider/node_cat_vod.dart';
import 'package:kniephos/services/play_result_parser.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('猫源 .js.md5 支持 JPEG 伪装的 Node 脚本并导入完整配置', () async {
    final node = await _findNode();
    if (node == null) {
      markTestSkipped('测试机未安装 Node.js');
      return;
    }
    final root = await Directory.systemTemp.createTemp('kniephos-catvod-test-');
    // 假 bundle 必须像真 CatVodOpen 一样**自己起 HTTP 服务**。
    // runner 现在的契约是「以 index.js 为主脚本启动、等它 listen、再走 HTTP
    // 转发」；旧测试按旧契约写成了导出 Rtt(inject 对象)，与当前实现不符。
    // 假 bundle 的行数由传入的分类决定：测试后面会改脚本再拉一次，
    // 用来验证「脚本变了 → runner 重启 → 拿到新配置」。
    String fakeBundle(String classesJson) =>
        '''
import http from 'node:http';

const PORT = Number(process.env.PORT || 9988);
const config = {video: {sites: [{
  key: 'demo', name: '演示源', type: 3, api: '/spider/demo/3',
  searchable: 1, quickSearch: 1, filterable: 1
}]}};
const classes = ${classesJson};

http.createServer((req, res) => {
  res.setHeader('content-type', 'application/json');
  if (req.url === '/config') {
    res.end(JSON.stringify(config));
    return;
  }
  // 只有子路由才算命中：POST /spider/demo/3 本身必须 404，防止宿主漏拼 /home。
  if (req.url === '/spider/demo/3/home') {
    res.end(JSON.stringify({class: classes, list: []}));
    return;
  }
  if (req.url === '/spider/demo/3/play') {
    res.end(JSON.stringify({parse: 0,
      url:'https://cdn.example.test/demo.mp4?sig=a%2Bb@Referer=https://ref.example/'}));
    return;
  }
  res.statusCode = 404;
  res.end('{}');
}).listen(PORT, '127.0.0.1');
''';
    const oneClass = '[{"type_id":"movie","type_name":"电影"}]';
    var source = fakeBundle(oneClass);
    var checksum = md5.convert(utf8.encode(source)).toString();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path.endsWith('.md5')) {
        request.response.headers.contentType = ContentType.binary;
        request.response.write(checksum);
      } else {
        // 复现真实猫源：响应头声称 JPEG，正文实际是完整 Node bundle。
        request.response.headers.contentType = ContentType('image', 'jpeg');
        request.response.add(utf8.encode(source));
      }
      await request.response.close();
    });
    final service = NodeCatVodService.forTesting(root: root, node: node);
    addTearDown(() async {
      await service.dispose();
      await server.close(force: true);
      await root.delete(recursive: true);
    });

    final url = 'http://127.0.0.1:${server.port}/index.js.md5';
    HttpOverrides.global = null;
    final text = await service.loadConfig(url);
    final config = jsonDecode(text) as Map<String, dynamic>;
    // 宿主必须把 CatVodOpen 的分区配置压平为根级 sites，ConfigParser 才认。
    final sites = config['sites'] as List;
    expect(sites, hasLength(1));
    final site = SourceBean.fromJson(
      Map<String, dynamic>.from(sites.first as Map),
    );
    expect(site.api, startsWith('nodecat://'));
    expect(site.api, endsWith('/spider/demo/3'));
    expect(site.isJsSpider, isTrue);

    final home = jsonDecode(await service.invoke(site, 'home', const []));
    expect((home as Map)['class'], hasLength(1));
    final play = normalizeSpiderPlay(
      await service.invoke(site, 'play', const ['demo', 'item', []]),
      'demo',
    );
    expect(play.url, 'https://cdn.example.test/demo.mp4?sig=a%2Bb');
    expect(play.headers, {'Referer': 'https://ref.example/'});

    // 可选动作的子路由不存在（404）时返回空串，不抛错：真实猫源 bundle 大量
    // 不注册 homeVod / search，抛错会把首页 / 搜索整页拖垮。
    expect(await service.invoke(site, 'homeVod', const []), isEmpty);
    expect(await service.invoke(site, 'search', const ['关键词']), isEmpty);
    // 必需动作仍然要报错，不能被当成「没有结果」。
    await expectLater(
      service.invoke(site, 'category', const ['tid', '1', true, {}]),
      throwsA(isA<SourceException>()),
    );

    source = fakeBundle(
      '[{"type_id":"movie","type_name":"电影"},'
      '{"type_id":"series","type_name":"剧集"}]',
    );
    checksum = md5.convert(utf8.encode(source)).toString();
    await service.loadConfig(url);
    final refreshed = jsonDecode(await service.invoke(site, 'home', const []));
    expect((refreshed as Map)['class'], hasLength(2));
  });

  test('bundle 自指地址改写成中继路由，并可经中继取回', () async {
    final node = await _findNode();
    if (node == null) {
      markTestSkipped('测试机未安装 Node.js');
      return;
    }
    final root = await Directory.systemTemp.createTemp(
      'kniephos-catvod-relay-',
    );
    // 真实猫源会把「指向自己端口的绝对地址」写进响应（封面 / 播放代理）。
    const source = '''
import http from 'node:http';

const PORT = Number(process.env.PORT || 9988);
const config = {video: {sites: [{
  key: 'demo', name: '演示源', type: 3, api: '/spider/demo/3', searchable: 1
}]}};

http.createServer((req, res) => {
  if (req.url === '/config') {
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify(config));
    return;
  }
  if (req.url === '/spider/demo/3/home') {
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify({
      class: [], list: [],
      self: 'http://127.0.0.1:' + PORT + '/imageProxy?url=a'
    }));
    return;
  }
  if (req.url.startsWith('/imageProxy')) {
    res.end('IMAGE-BYTES');
    return;
  }
  res.statusCode = 404;
  res.end('{}');
}).listen(PORT, '127.0.0.1');
''';
    final checksum = md5.convert(utf8.encode(source)).toString();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path.endsWith('.md5')) {
        request.response.write(checksum);
      } else {
        request.response.add(utf8.encode(source));
      }
      await request.response.close();
    });
    final service = NodeCatVodService.forTesting(root: root, node: node);
    await LocalRelay.instance.start(
      fileRoot: root.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
      catVodPort: (id) => service.ensurePort(id),
    );
    service.relayBaseUrl = () => LocalRelay.instance.baseUrl;
    addTearDown(() async {
      await service.dispose();
      await LocalRelay.instance.stop();
      await server.close(force: true);
      await root.delete(recursive: true);
    });

    HttpOverrides.global = null;
    final url = 'http://127.0.0.1:${server.port}/index.js.md5';
    final text = await service.loadConfig(url);
    final site = SourceBean.fromJson(
      Map<String, dynamic>.from(
        (jsonDecode(text) as Map<String, dynamic>)['sites'].first as Map,
      ),
    );

    final home = jsonDecode(await service.invoke(site, 'home', const []));
    final self = (home as Map)['self'] as String;
    // 地址不再绑定随机端口，而是稳定的中继路由。
    expect(self, startsWith('${LocalRelay.instance.baseUrl}/nodecat/'));
    expect(self, contains('/imageProxy?url=a'));

    // 经中继取回：即使此刻进程端口与写进地址时不同也能拿到内容。
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(self));
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      expect(response.statusCode, 200);
      expect(body, 'IMAGE-BYTES');
    } finally {
      client.close(force: true);
    }
  });

  test('新式猫源（CJS 导出 start/stop）由宿主调用 start() 后导入', () async {
    final node = await _findNode();
    if (node == null) {
      markTestSkipped('测试机未安装 Node.js');
      return;
    }
    final root = await Directory.systemTemp.createTemp('kniephos-catpaw-test-');
    // 新一代猫源（CatPaw / panzy）：bundle 是 CJS，导出 {start, stop}，**绝不自
    // 启动**，而且只认 DEV_HTTP_PORT / DEV_HTTP_HOST（不读 PORT）。宿主必须
    // require 之后调用 start()，否则服务永远不 listen —— 表现为导入一直转圈。
    const source = '''
const http = require('node:http');

let server = null;

function start() {
  return new Promise((resolve) => {
    server = http.createServer((req, res) => {
      res.setHeader('content-type', 'application/json');
      if (req.url === '/config') {
        res.end(JSON.stringify({video: {sites: [{
          key: 'demo', name: '演示源', type: 3, api: '/spider/demo/3',
          searchable: 1, quickSearch: 1
        }]}}));
        return;
      }
      if (req.url === '/spider/demo/3/home') {
        res.end(JSON.stringify({
          class: [{type_id: 'movie', type_name: '电影'}], list: []
        }));
        return;
      }
      res.statusCode = 404;
      res.end('{}');
    }).listen(
      Number(process.env.DEV_HTTP_PORT || 0),
      process.env.DEV_HTTP_HOST || '127.0.0.1',
      resolve
    );
  });
}

function stop() {
  return new Promise((resolve) => {
    if (!server) { resolve(); return; }
    server.close(() => resolve());
  });
}

module.exports = { start, stop };
''';
    final checksum = md5.convert(utf8.encode(source)).toString();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path.endsWith('.md5')) {
        request.response.write(checksum);
      } else {
        request.response.add(utf8.encode(source));
      }
      await request.response.close();
    });
    final service = NodeCatVodService.forTesting(root: root, node: node);
    addTearDown(() async {
      await service.dispose();
      await server.close(force: true);
      await root.delete(recursive: true);
    });

    HttpOverrides.global = null;
    final url = 'http://127.0.0.1:${server.port}/index.js.md5';
    final text = await service.loadConfig(url);
    final config = jsonDecode(text) as Map<String, dynamic>;
    final sites = config['sites'] as List;
    expect(sites, hasLength(1));
    final site = SourceBean.fromJson(
      Map<String, dynamic>.from(sites.first as Map),
    );
    expect(site.api, startsWith('nodecat://'));
    expect(site.api, endsWith('/spider/demo/3'));

    final home = jsonDecode(await service.invoke(site, 'home', const []));
    expect((home as Map)['class'], hasLength(1));
  });

  test('Dart 定制版新式猫源依赖 catServerFactory / catDartServerPort 全局也能启动', () async {
    final node = await _findNode();
    if (node == null) {
      markTestSkipped('测试机未安装 Node.js');
      return;
    }
    final root = await Directory.systemTemp.createTemp('kniephos-catpaw-dart-');
    // 这类 bundle 的 start() 直接引用宿主注入的全局：catServerFactory 用来建
    // HTTP 服务器，catDartServerPort() 返回 Dart 消息桥端口（桌面端没有，返回 0
    // 表示不启用）；并且会读传入的 start(config) 里的 config.color。
    // runner 不补齐这两个全局时，start() 直接抛
    // `catServerFactory is not defined`，导入报「猫源 Node 服务启动失败」。
    const source = '''
const http = require('node:http');

let server = null;

function start(config) {
  return new Promise((resolve) => {
    const color = config.color || [];
    server = catServerFactory((req, res) => {
      res.setHeader('content-type', 'application/json');
      if (req.url === '/config') {
        res.end(JSON.stringify({
          color,
          video: {sites: [{
            key: 'demo', name: '演示源', type: 3, api: '/spider/demo/3',
            searchable: 1, quickSearch: 1
          }]}
        }));
        return;
      }
      if (req.url === '/spider/demo/3/home') {
        res.end(JSON.stringify({
          class: [{type_id: 'movie', type_name: '电影'}], list: [],
          dartPort: catDartServerPort()
        }));
        return;
      }
      res.statusCode = 404;
      res.end('{}');
    }, {});
    server.listen(
      Number(process.env.DEV_HTTP_PORT || 0),
      process.env.DEV_HTTP_HOST || '127.0.0.1',
      resolve
    );
  });
}

function stop() {
  return new Promise((resolve) => {
    if (!server) { resolve(); return; }
    server.close(() => resolve());
  });
}

module.exports = { start, stop };
''';
    final checksum = md5.convert(utf8.encode(source)).toString();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path.endsWith('.md5')) {
        request.response.write(checksum);
      } else {
        request.response.add(utf8.encode(source));
      }
      await request.response.close();
    });
    final service = NodeCatVodService.forTesting(root: root, node: node);
    addTearDown(() async {
      await service.dispose();
      await server.close(force: true);
      await root.delete(recursive: true);
    });

    HttpOverrides.global = null;
    final url = 'http://127.0.0.1:${server.port}/index.js.md5';
    final text = await service.loadConfig(url);
    final config = jsonDecode(text) as Map<String, dynamic>;
    final sites = config['sites'] as List;
    expect(sites, hasLength(1));
    final site = SourceBean.fromJson(
      Map<String, dynamic>.from(sites.first as Map),
    );
    expect(site.api, startsWith('nodecat://'));
    expect(site.api, endsWith('/spider/demo/3'));

    final home =
        jsonDecode(await service.invoke(site, 'home', const [])) as Map;
    expect(home['class'], hasLength(1));
    expect(home['dartPort'], 0);
  });

  for (final fullOnly in [false, true]) {
    final scenario = fullOnly
        ? 'CatPaw 缓存不同步时复核，/config 返回 404 时从 /full-config 导入绝对地址'
        : 'CatPaw 校验含 BOM 的脚本原始字节，拒绝摘要不符的更新并保留旧进程';
    test(scenario, () async {
      final node = await _findNode();
      if (node == null) {
        markTestSkipped('测试机未安装 Node.js');
        return;
      }
      final root = await Directory.systemTemp.createTemp(
        'kniephos-catpaw-port-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final service = NodeCatVodService.forTesting(root: root, node: node)
        ..relayBaseUrl = () => 'http://127.0.0.1:9978';
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() async {
        HttpOverrides.global = previous;
        await service.dispose();
        await server.close(force: true);
        await root.delete(recursive: true);
      });

      final route = fullOnly ? '/full-config' : '/config';
      final listen = fullOnly
          ? '{ port: Number(process.env.DEV_HTTP_PORT), host: process.env.DEV_HTTP_HOST }'
          : "0, '127.0.0.1'";
      final source =
          '''
let server;
let reads = 0;
module.exports.start = () => new Promise((resolve, reject) => {
  if (process.env.SKIP_DANMU_API_BOOT !== '1') {
    reject(new Error('missing optional service setting'));
    return;
  }
  server = globalThis.catServerFactory((req, res) => {
    res.setHeader('content-type', 'application/json');
    const base = 'http://127.0.0.1:' + server.address().port;
    if (req.url === '$route') {
      ++reads;
      res.end(JSON.stringify({video: {sites: [{
        key: 'dynamic', name: '本地测试', type: 3, api: base + '/spider/dynamic/3'
      }]}}));
    } else if (req.method === 'POST' && req.url === '/spider/dynamic/3/home') {
      res.end(JSON.stringify({pid: process.pid, reads, cover: base + '/imageProxy'}));
    } else {
      res.writeHead(404);
      res.end('{}');
    }
  });
  server.once('error', reject);
  server.listen($listen, resolve);
});
module.exports.stop = () => new Promise(resolve => server.close(resolve));
''';
      var bytes = <int>[
        if (!fullOnly) ...[0xef, 0xbb, 0xbf],
        ...utf8.encode(source),
      ];
      final checksum = md5.convert(bytes).toString();
      final rechecks = <String>[];
      server.listen((request) async {
        final recheck =
            request.headers.value(HttpHeaders.cacheControlHeader) == 'no-cache';
        if (recheck) rechecks.add(request.uri.path);
        if (request.uri.path == '/index.js.md5') {
          request.response.write(fullOnly && !recheck ? '0' * 32 : checksum);
        } else if (request.uri.path == '/index.js') {
          request.response.add(bytes);
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}/index.js.md5';
      final config = jsonDecode(await service.loadConfig(url)) as Map;
      final site = SourceBean.fromJson(
        (config['sites'] as List).single as Map<String, dynamic>,
      );
      final id = Uri.parse(site.api).host;
      expect(id, matches(RegExp(r'^[a-f0-9]{32}$')));
      expect(site.api, 'nodecat://$id/spider/dynamic/3');
      Future<Map> home() async =>
          jsonDecode(await service.invoke(site, 'home', const [])) as Map;
      final initial = await home();
      expect(initial['reads'], 1);
      expect(initial['cover'], 'http://127.0.0.1:9978/nodecat/$id/imageProxy');
      expect(initial['pid'], isPositive);
      if (fullOnly) {
        expect(rechecks, ['/index.js.md5', '/index.js']);
        return;
      }

      // 服务端始终返回旧摘要，即使重新取链也不能执行或覆盖已缓存的脚本。
      final cached = File(p.join(root.path, '$id.js'));
      final before = await cached.readAsBytes();
      final marker = File(p.join(root.path, 'unexpected-start'));
      bytes = utf8.encode(
        "require('node:fs').writeFileSync(${jsonEncode(marker.path)}, 'started');\n$source",
      );
      await expectLater(
        service.loadConfig(url),
        throwsA(isA<SourceException>()),
      );
      expect(await marker.exists(), isFalse);
      expect(before.take(3), [0xef, 0xbb, 0xbf]);
      expect(await cached.readAsBytes(), before);
      expect(rechecks, ['/index.js.md5', '/index.js']);
      expect((await home())['pid'], initial['pid']);
    });
  }
}

Future<String?> _findNode() async {
  for (final candidate in [
    'node',
    if (Platform.isWindows)
      p.join(Directory.current.path, 'runtime', 'node', 'node.exe'),
    if (!Platform.isWindows)
      p.join(Directory.current.path, 'runtime', 'node', 'bin', 'node'),
    r'E:\Cache\npm-global\node.exe',
  ]) {
    try {
      final result = await Process.run(candidate, const ['--version']);
      if (result.exitCode == 0) return candidate;
    } catch (_) {}
  }
  return null;
}
