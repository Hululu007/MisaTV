import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/user_data.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/open_player.dart';
import 'package:kniephos/ui/pages/player_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _site = SourceBean(key: 'source', name: '测试源', type: 1, api: '');
const _stream = 'https://example.invalid/fresh.mp4';

class _Routes extends NavigatorObserver {
  late Route<dynamic> top;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    top = route;
  }
}

class _Source extends SourceService {
  _Source(AppHttp http)
    : super(
        CmsSource(http),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(http: http),
      );

  final calls = <(String, String)>[];
  PlayResult play = const PlayResult(url: _stream);
  Completer<void>? wait;

  @override
  Future<PlayResult> resolvePlay({
    required SourceBean site,
    required SiteConfig config,
    required String flag,
    required String rawUrl,
    bool jarReady = false,
  }) async {
    calls.add((flag, rawUrl));
    await wait?.future;
    return play;
  }
}

PlayerSession _session({
  bool follow = false,
  PlayResult? initial,
  bool ephemeral = false,
}) {
  final episodes = [
    if (follow) Episode(name: '第1集', url: 'raw-1'),
    Episode(name: '第8集', url: initial?.url ?? 'raw-8'),
  ];
  return PlayerSession(
    detail: VodDetail(
      id: 'series',
      name: '剧集',
      sourceKey: _site.key,
      flags: const ['line'],
      episodes: {'line': episodes},
    ),
    site: _site,
    episodes: episodes,
    flag: 'line',
    episodeIndex: follow ? 1 : 0,
    historyEpisodeIndex: follow ? null : 7,
    startPositionMs: 75300,
    initialPlay: initial,
    ephemeral: ephemeral,
    loadFullDetail: follow ? null : () async => null,
  );
}

void main() {
  late Directory dir;
  late AppState app;
  late _Source source;
  late String path;
  late BuildContext context;
  late _Routes routes;
  final launches = <List<String>>[];
  final executables = <String>[];
  Future<void> launch(String executable, List<String> args) async {
    executables.add(executable);
    launches.add(args);
  }

  setUp(() async {
    executables.clear();
    launches.clear();
    routes = _Routes();
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('misa-resume-');
    path = '${dir.path}/mpv.exe';
    File(path).createSync();
    final http = AppHttp();
    source = _Source(http);
    app = AppState(
      store: await LocalStore.create(),
      http: http,
      sourceService: source,
      searchService: SearchService(source),
      liveService: LiveService(http, source),
      driveTokens: <String, String>{},
    );
    app.playerSettings = PlayerSettings(
      defaultPlayer: defaultCustomPlayerId(path),
      useFfmpeg: false,
    );
    app.debugSetConfig(const SiteConfig(sites: [_site]));
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          navigatorObservers: [routes],
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                context = ctx;
                return const Text('列表');
              },
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('历史快开重新取链一次，默认播放器收到断点，保留原始集号与描述符', (tester) async {
    await pump(tester);
    await openVodPlayer(context, app, _session(), startExternalProcess: launch);
    expect(executables, [path]);
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    final history = app.historyFor('source', 'series')!;
    expect(history.episodeIndex, 7);
    expect(history.rawUrl, 'raw-8');
    expect(history.positionMs, 75300);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('追片选集只取当前集，无痕时不落历史', (tester) async {
    await pump(tester);
    app.playerSettings = app.playerSettings.copyWith(
      incognito: true,
      popOutPlayer: true,
    );
    await openVodPlayer(
      context,
      app,
      _session(follow: true),
      startExternalProcess: launch,
    );
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    expect(app.historyFor('source', 'series'), isNull);
  });

  testWidgets('旧版直链历史直接移交，不当作新描述符保存，临时会话不改历史', (tester) async {
    await pump(tester);
    await openVodPlayer(
      context,
      app,
      _session(initial: const PlayResult(url: _stream)),
      startExternalProcess: launch,
    );
    expect(source.calls, isEmpty);
    expect(app.historyFor('source', 'series')!.rawUrl, isEmpty);
    await openVodPlayer(
      context,
      app,
      _session(
        follow: true,
        ephemeral: true,
        initial: const PlayResult(url: 'https://example.invalid/temp.mp4'),
      ),
      startExternalProcess: launch,
    );
    expect(launches, hasLength(2));
    expect(app.historyFor('source', 'series')!.url, _stream);
  });

  testWidgets('异步取链期间切换订阅时取消本次启动', (tester) async {
    await pump(tester);
    source.wait = Completer<void>();
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: launch,
    );
    app.activeProfileId = 'other';
    source.wait!.complete();
    await opening;
    expect(launches, isEmpty);
    expect(app.historyFor('source', 'series'), isNull);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('进程创建失败，内置回退复用取链结果且不再尝试外部播放器', (tester) async {
    await pump(tester);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: (exe, args) async {
        await launch(exe, args);
        throw StateError('创建失败');
      },
    );
    await tester.idle();
    final page =
        (routes.top as MaterialPageRoute).builder(context) as PlayerPage;
    expect(page.preResolvedPlay, source.play);
    expect(page.session.initialPlay, isNull);
    expect(page.onInitialPlayResolved, isNull);
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, hasLength(1));
    expect(app.historyFor('source', 'series'), isNull);
    Navigator.of(context).pop();
    await opening;
  });

  testWidgets('强制内嵌会话不提前请求蜘蛛也不移交', (tester) async {
    await pump(tester);
    app.playerSettings = app.playerSettings.copyWith(popOutPlayer: true);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      forceEmbedded: true,
      startExternalProcess: launch,
    );
    await tester.idle();
    final page =
        (routes.top as MaterialPageRoute).builder(context) as PlayerPage;
    expect(page.preResolvedPlay, isNull);
    expect(page.onInitialPlayResolved, isNull);
    expect(source.calls, isEmpty);
    expect(launches, isEmpty);
    Navigator.of(context).pop();
    await opening;
  });

  testWidgets('开启内置独立窗口时，解析后的历史续播仍优先交给外部播放器', (tester) async {
    await pump(tester);
    app.playerSettings = app.playerSettings.copyWith(popOutPlayer: true);
    source.play = const PlayResult(url: _stream, parse: 1);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: launch,
    );
    for (var i = 0; i < 45; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    expect(find.byType(PlayerPage), findsNothing);
    await opening;
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('需要解析时等内置页面拿到直链后移交一次并返回', (tester) async {
    await pump(tester);
    source.play = const PlayResult(url: _stream, parse: 1);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: launch,
    );
    for (var i = 0; i < 45; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    expect(find.byType(PlayerPage), findsNothing);
    expect(app.historyFor('source', 'series')!.rawUrl, 'raw-8');
    await opening;
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
