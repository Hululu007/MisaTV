import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalHttp extends HttpOverrides {}

class _SupportPath extends PathProviderPlatform {
  _SupportPath(this.root);
  final Directory root;
  @override
  Future<String> getApplicationSupportPath() async => root.path;
}

List<int> _jar(int seed, {String name = 'classes.dex'}) {
  final random = Random(seed);
  return ZipEncoder().encode(
    Archive()..addFile(
      ArchiveFile.bytes(name, List.generate(2048, (_) => random.nextInt(256))),
    ),
  );
}

class _FakeHttp extends AppHttp {
  _FakeHttp(this.responses);

  final Map<String, String> responses;
  final List<String> requests = [];

  @override
  Future<HttpResponseText> getText(
    String url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 15),
    bool useDoh = false,
  }) async {
    requests.add(url);
    final body = responses[url];
    if (body == null) throw Exception('404: $url');
    return HttpResponseText(url, body, 200, 'application/json');
  }

  @override
  Future<HttpResponseText?> probeText(
    String url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 15),
    int maxBytes = 32 << 10,
    bool useDoh = false,
    bool skipBinaryMedia = false,
  }) async => null;
}

Future<AppState> _newApp(AppHttp http) async {
  final tokens = <String, String>{};
  final source = SourceService(
    CmsSource(http),
    JsSpiderService(driveTokens: () => tokens, localSeed: () => {}),
    PySpiderService(driveTokens: () => tokens),
    JarSpiderService(
      driveTokens: () => tokens,
      driveSeed: () => {},
      http: http,
    ),
  );
  return AppState(
    store: await LocalStore.create(),
    http: http,
    sourceService: source,
    searchService: SearchService(source),
    liveService: LiveService(http, source),
    driveTokens: tokens,
  );
}

String _siteConfig(String key) => jsonEncode({
  'sites': [
    {
      'key': key,
      'name': key.toUpperCase(),
      'type': 0,
      'api': 'https://$key.example/api',
    },
  ],
});

const _urlOne = 'https://one.example/config.json';
const _urlTwo = 'https://two.example/config.json';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory supportDir;
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    supportDir = await Directory.systemTemp.createTemp(
      'kniephos-profile-test-',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => supportDir.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, null);
    await supportDir.delete(recursive: true);
  });

  group('同地址 JAR 更新', () {
    late HttpServer server;
    late List<int> bytes;
    late String url;
    late List<String?> validators;
    Completer<void>? pause304;
    late Completer<void> received304;
    setUp(() async {
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _SupportPath(supportDir);
      addTearDown(() => PathProviderPlatform.instance = paths);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      bytes = _jar(1);
      validators = [];
      pause304 = null;
      received304 = Completer<void>();
      url = 'http://127.0.0.1:${server.port}/spider.jar';
      server.listen((req) async {
        final etag = req.headers.value('if-none-match');
        validators.add(etag);
        final res = req.response;
        res.headers.set('etag', '"v1"');
        if (etag == '"v1"') {
          if (!received304.isCompleted) received304.complete();
          await pause304?.future;
          res.statusCode = HttpStatus.notModified;
        } else {
          res.add(bytes);
        }
        await res.close();
      });
    });

    for (final md5 in [false, true]) {
      test(
        '刷新订阅直接更新已用包、未使用的包不下载，声明 MD5=$md5',
        () => HttpOverrides.runWithHttpOverrides(() async {
          final jar = md5 ? '$url;md5;${crypto.md5.convert(bytes)}' : url;
          final http = _FakeHttp({
            _urlOne: jsonEncode({
              'spider': jar,
              'sites': [
                {'key': 'a', 'name': 'A', 'type': 3, 'api': 'csp_A'},
                {
                  'key': 'b',
                  'name': 'B',
                  'type': 3,
                  'api': 'csp_B',
                  'jar': jar,
                },
                {
                  'key': 'c',
                  'name': 'C',
                  'type': 3,
                  'api': 'csp_C',
                  'jar': '$url?unused',
                },
              ],
            }),
          });
          final app = await _newApp(http);
          await app.importFromUrl(_urlOne);
          final service = app.sourceService.jar;
          const site = SourceBean(key: 'a', name: 'A', type: 3, api: 'csp_A');
          final firstBytes = bytes;
          final original = await service.acquireJar(site);
          expect(await original.readAsBytes(), bytes);
          expect(validators, [null]);
          bytes = _jar(2);
          await app.refreshProfile(app.profiles.single.id);
          expect(validators, [null, null]);
          final fresh = await service.acquireJar(site);
          expect(fresh.path, isNot(original.path));
          expect(await fresh.readAsBytes(), bytes);
          expect(await original.readAsBytes(), firstBytes);
          final next = JarSpiderService()..globalJar = jar;
          await next.purgeJarCaches(service.jarKeysOf(app.config!));
          expect(original.existsSync(), isFalse);
          expect((await next.acquireJar(site)).path, fresh.path);
          await next.refreshCachedJars(app.config!, force: false);
          expect(validators, [null, null, '"v1"']);
          expect((await next.acquireJar(site)).path, fresh.path);
          await next.purgeJarCaches({});
          expect(fresh.existsSync(), isFalse);
        }, _LocalHttp()),
      );
    }

    test(
      '旧版周更标记不阻止启动检查，坏包回退，并发刷新只回源一次',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final service = JarSpiderService()..globalJar = url;
        const site = SourceBean(key: 'a', name: 'A', type: 3, api: 'csp_A');
        final original = await service.acquireJar(site);
        File('${original.path}.checked')
            .writeAsStringSync(DateTime.now().toIso8601String());
        final next = JarSpiderService()..globalJar = url;
        final config = SiteConfig(spider: url);
        bytes = _jar(3);
        final goodBytes = bytes;
        await next.refreshCachedJars(config, force: false);
        final updated = await next.acquireJar(site);
        expect(updated.readAsBytesSync(), bytes);
        expect(validators.length, 2);
        bytes = List.filled(2048, 60);
        await Future.wait(
          List.generate(5, (_) => next.refreshCachedJars(config)),
        );
        expect(validators.length, 3);
        expect((await next.acquireJar(site)).readAsBytesSync(), goodBytes);
        await server.close(force: true);
        await next.refreshCachedJars(config);
        expect((await next.acquireJar(site)).readAsBytesSync(), goodBytes);
      }, _LocalHttp()),
    );

    test(
      '未刷新订阅时首次调用也检查，碰上手动刷新仍强制回源一次',
      () => HttpOverrides.runWithHttpOverrides(() async {
        const site = SourceBean(key: 'a', name: 'A', type: 3, api: 'csp_A');
        final config = SiteConfig(spider: url);
        final old = JarSpiderService()..globalJar = url;
        await old.acquireJar(site);
        final restarted = JarSpiderService()..globalJar = url;
        pause304 = Completer<void>();
        final reading = restarted.acquireJar(site);
        await received304.future.timeout(const Duration(seconds: 4));
        bytes = _jar(7);
        final forced = Future.wait(
          List.generate(3, (_) => restarted.refreshCachedJars(config)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pause304!.complete();
        await reading;
        await forced;
        expect((await restarted.acquireJar(site)).readAsBytesSync(), bytes);
        expect(validators, [null, '"v1"', null]);
      }, _LocalHttp()),
    );

    test(
      'Android 同址更新切换实例键和 DexClassLoader 路径，错误格式不替换',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final jar = JarSpiderAndroidService(
          driveTokens: () => {},
          driveSeed: () => {},
        )..globalJar = url;
        const site = SourceBean(key: 'a', name: 'A', type: 3, api: 'csp_A');
        final config = SiteConfig(spider: url);
        const channel = MethodChannel('com.kniephos.kniephos/spider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final loads = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'loadSpider') loads.add(call);
          return {'ok': true, 'data': 'ok'};
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await jar.live(site, '');
        bytes = _jar(2);
        await jar.refreshCachedJars(config);
        await jar.live(site, '');
        expect(loads.length, 2);
        expect(
          loads.last.arguments['paths'],
          isNot(equals(loads.first.arguments['paths'])),
        );
        expect(
          loads.last.arguments['instanceKey'],
          isNot(loads.first.arguments['instanceKey']),
        );
        final goodBytes = bytes;
        bytes = _jar(4, name: 'A.class');
        await jar.refreshCachedJars(config);
        await jar.live(site, '');
        expect(loads.length, 2);
        expect((await jar.acquireJar(site)).readAsBytesSync(), goodBytes);
      }, _LocalHttp()),
    );
  });

  for (final suffix in ['/?ac=list&token=a%2Bb', '']) {
    test('CMS 直链预览、导入、刷新及查询参数 $suffix', () async {
      final url = 'https://cms.example/api.php/provide/vod$suffix';
      const page =
          '{"code":1,"list":[{"vod_id":42,"vod_name":"示例"}],'
          '"class":[{"type_id":3,"type_name":"电影"}]}';
      final http = _FakeHttp({url: page});
      final app = await _newApp(http);
      final preview = await app.previewImportFromUrl(url);
      expect(preview.siteCount, 1);
      expect(preview.text, isNot(contains('vod_name')));
      await app.commitImportPreview(preview);
      final site = app.activeSite!;
      expect(site.type, 1);
      expect(site.api, url);
      expect(site.name, 'cms.example');
      final cms = CmsSource(http);
      expect((await cms.home(site)).classes.single.id, '3');
      final detail = suffix.isEmpty
          ? '$url?ac=detail'
          : url.replaceFirst('ac=list', 'ac=detail');
      http.responses['$detail&t=3&pg=1'] = page;
      http.responses['$detail&ids=42'] = page;
      http.responses['$detail&wd=test'] = page;
      expect((await cms.category(site, '3', '1', {})).items.single.id, '42');
      expect((await cms.detail(site, '42'))!.name, '示例');
      expect((await cms.search(site, 'test')).single.id, '42');
      http.responses[url] = page.replaceFirst('示例', '新片');
      await app.refreshProfile(app.profiles.single.id);
      expect(app.activeSite!.key, site.key);
      expect(app.profiles.single.url, url);
      expect(app.profiles.single.rawJson, isNot(contains('新片')));
    });
  }

  test('CMS 中文域名分类、详情及播放地址的签名和尾部头处理', () async {
    const api = 'https://例子.test/cms?ac=list&token=first&token=second';
    const normalized =
        'https://xn--fsqu00a.test/cms?ac=detail&token=first&token=second';
    const media = 'https://例子.test/video.mp4?sig=a%2Bb&token=ref@v=2';
    const cleanMedia =
        'https://xn--fsqu00a.test/video.mp4?sig=a%2Bb&token=ref@v=2';
    const play = '$media@Referer=https://ref.example/';
    final page = jsonEncode({
      'class': [
        {'type_id': 3, 'type_name': '电影'},
      ],
      'list': [
        {
          'vod_id': '42',
          'vod_name': '示例',
          'vod_play_from': '线路',
          'vod_play_url': '正片\$$play',
        },
      ],
    });
    final http = _FakeHttp({
      '$normalized&t=3&pg=1': page,
      '$normalized&ids=42': page,
      '$normalized&wd=demo': page,
    });
    final app = await _newApp(http);
    const site = SourceBean(key: 'cms', name: 'CMS', type: 1, api: api);
    final cms = CmsSource(http);
    expect((await cms.category(site, '3', '1', {})).items.single.id, '42');
    expect((await cms.search(site, 'demo')).single.id, '42');
    final detail = (await cms.detail(site, '42'))!;
    final episode = detail.episodes.values.single.single;
    final result = await app.sourceService.resolvePlay(
      site: site,
      config: const SiteConfig(),
      flag: '线路',
      rawUrl: episode.url,
    );
    expect(result.url, cleanMedia);
    expect(result.headers, {'Referer': 'https://ref.example/'});
  });

  test('从无斜杠中文根地址导入订阅并浏览其相对 CMS 地址', () async {
    const subscription = 'https://例子.test';
    const normalized = 'https://xn--fsqu00a.test';
    const api = '$normalized/cms';
    final http = _FakeHttp({
      normalized: '{"sites":[{"key":"demo","type":1,"api":"./cms"}]}',
      api:
          '{"class":[{"type_id":3,"type_name":"电影"}],'
          '"list":[{"vod_id":42,"vod_name":"示例"}]}',
    });
    final app = await _newApp(http);
    final preview = await app.previewImportFromUrl(subscription);
    expect(preview.siteCount, 1);
    await app.commitImportPreview(preview);
    expect(app.activeSite!.api, api);
    final home = await app.sourceService.cms.home(app.activeSite!);
    expect(home.classes.single.id, '3');
    expect(home.items.single.id, '42');
    expect(http.requests, containsAllInOrder([normalized, api]));
  });

  test('CMS 接口报错和普通 JSON 列表不导入，已有 TVBox 配置优先', () async {
    const url = 'https://cms.example/api.php/provide/vod';
    const page = '{"list":[{"vod_id":42,"vod_name":"示例"}]}';
    final http = _FakeHttp({url: '{"code":0,"list":[]}', _urlOne: page});
    final app = await _newApp(http);
    for (final invalid in [url, _urlOne]) {
      await expectLater(
        app.previewImportFromUrl(invalid),
        throwsFormatException,
      );
    }
    http.responses[url] = jsonEncode({
      ...jsonDecode(page) as Map,
      ...jsonDecode(_siteConfig('one')) as Map,
    });
    await app.importFromUrl(url);
    expect(app.activeSite!.key, 'one');
  });

  test('只改名：不发请求、写入名称时间戳', () async {
    final http = _FakeHttp({_urlOne: _siteConfig('one')});
    final app = await _newApp(http);
    await app.importFromUrl(_urlOne);
    final id = app.profiles.single.id;
    http.requests.clear();

    final outcome = await app.updateProfile(id, name: '我的订阅');

    expect(outcome, isNull);
    expect(http.requests, isEmpty);
    expect(app.profiles.single.name, '我的订阅');
    expect(app.profiles.single.nameUpdatedAt, isNotNull);
    expect(app.profiles.single.url, _urlOne);
  });

  test('改地址成功：内容换新、旧墓碑清空、旧内容进订阅历史', () async {
    final http = _FakeHttp({
      _urlOne: _siteConfig('one'),
      _urlTwo: _siteConfig('two'),
    });
    final app = await _newApp(http);
    await app.importFromUrl(_urlOne);
    final id = app.profiles.single.id;
    final oldRawJson = app.profiles.single.rawJson;
    app.profiles = [
      app.profiles.single.copyWith(
        deletedSiteKeys: const ['ghost'],
        addedSiteKeys: const ['local'],
      ),
    ];

    final outcome = await app.updateProfile(id, url: _urlTwo);

    expect(outcome, isNotNull);
    final after = app.profiles.single;
    expect(after.url, _urlTwo);
    expect(after.rawJson, contains('"two"'));
    expect(after.deletedSiteKeys, isEmpty);
    expect(after.addedSiteKeys, isEmpty);
    expect(after.lastRefreshAt, isNotNull);
    expect(app.profileHistory.any((s) => s.rawJson == oldRawJson), isTrue);
    expect(app.profileHistory.first.url, _urlOne);
  });

  test('改地址失败：档案保持原样', () async {
    final http = _FakeHttp({_urlOne: _siteConfig('one')});
    final app = await _newApp(http);
    await app.importFromUrl(_urlOne);
    final id = app.profiles.single.id;
    final before = app.profiles.single;

    await expectLater(
      app.updateProfile(id, url: 'https://missing.example/config.json'),
      throwsA(anything),
    );

    final after = app.profiles.single;
    expect(after.id, before.id);
    expect(after.url, before.url);
    expect(after.rawJson, before.rawJson);
    expect(after.deletedSiteKeys, before.deletedSiteKeys);
    expect(after.addedSiteKeys, before.addedSiteKeys);
  });

  test('改地址失败时名称仍然保存', () async {
    final http = _FakeHttp({_urlOne: _siteConfig('one')});
    final app = await _newApp(http);
    await app.importFromUrl(_urlOne);
    final id = app.profiles.single.id;

    await expectLater(
      app.updateProfile(
        id,
        name: '我的订阅',
        url: 'https://missing.example/config.json',
      ),
      throwsA(anything),
    );

    expect(app.profiles.single.name, '我的订阅');
    expect(app.profiles.single.url, _urlOne);
  });

  test('地址与其它订阅重复时拒绝', () async {
    final http = _FakeHttp({
      _urlOne: _siteConfig('one'),
      _urlTwo: _siteConfig('two'),
    });
    final app = await _newApp(http);
    await app.importFromUrl(_urlOne);
    await app.importFromUrl(_urlTwo);
    final one = app.profiles.firstWhere((p) => p.url == _urlOne);

    await expectLater(
      app.updateProfile(one.id, url: _urlTwo),
      throwsA(
        isA<AppException>().having(
          (e) => e.message,
          'message',
          contains('已存在于订阅'),
        ),
      ),
    );
    expect(app.profiles.firstWhere((p) => p.id == one.id).url, _urlOne);
  });

  test('多仓子仓不允许改地址', () async {
    final app = await _newApp(_FakeHttp({}));
    app.profiles = [
      ConfigProfile(
        id: 'child',
        name: '子仓',
        url: _urlOne,
        rawJson: _siteConfig('one'),
        importedAt: DateTime(2026),
        depotId: 'https://depot.example/dc.txt',
        depotName: '多仓',
      ),
    ];

    await expectLater(
      app.updateProfile('child', url: _urlTwo),
      throwsA(
        isA<AppException>().having(
          (e) => e.message,
          'message',
          contains('多仓子仓'),
        ),
      ),
    );
  });

  test('本地档案只能改名称，传地址时按协议校验拒绝', () async {
    final app = await _newApp(_FakeHttp({}));
    app.profiles = [
      ConfigProfile(
        id: 'local',
        name: '本地配置',
        url: '',
        rawJson: _siteConfig('one'),
        importedAt: DateTime(2026),
      ),
    ];

    final outcome = await app.updateProfile('local', name: '我的本地');
    expect(outcome, isNull);
    expect(app.profiles.single.name, '我的本地');

    await expectLater(
      app.updateProfile('local', url: 'ftp://example.com/config.json'),
      throwsA(
        isA<AppException>().having(
          (e) => e.message,
          'message',
          contains('http'),
        ),
      ),
    );
  });
}
