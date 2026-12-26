import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'app.dart';
import 'core/logging/app_log.dart';
import 'core/net/app_http.dart';
import 'core/platform/player_engine.dart';
import 'core/platform/player_window.dart';
import 'core/platform/portable_app_data.dart';
import 'core/platform/window_service.dart';
import 'core/theme/app_theme.dart';
import 'models/viewer_identity.dart';
import 'services/cms_source.dart';
import 'services/jar_spider_service.dart';
import 'services/js_spider_service.dart';
import 'services/js_spider/node_cat_vod.dart';
import 'services/live_service.dart';
import 'services/local_store.dart';
import 'services/player/external_playlist.dart';
import 'services/player/player_window_session.dart';
import 'services/py_spider_service.dart';
import 'services/relay/local_relay.dart';
import 'services/relay/proxy_rules.dart';
import 'services/search_service.dart';
import 'services/source_service.dart';
import 'services/support_dir_migration.dart';
import 'state/app_state.dart';
import 'ui/pages/live_player_page.dart';
import 'ui/pages/player_page.dart';
import 'ui/widgets/drive_web_login_dialog.dart';

/// 独立播放器子窗口的完整启动流程。
///
/// 它跑在独立的 Flutter 引擎/isolate 里：重新创建一套 AppState、服务与
/// 本机中继（9978 被主窗口占用时自动换临时端口），然后只渲染播放器页。
/// 主窗口的 UI 不会被遮挡。
Future<void> runStandalonePlayerWindow(String payloadPath) async {
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSizeBytes = 48 << 20;
  imageCache.maximumSize = 220;

  String? supportPath;
  if (!kIsWeb) {
    supportPath = await enablePortableAppData();
    supportPath ??= (await getApplicationSupportDirectory()).path;
    await migrateLegacySupportDir(supportPath);
  }
  await AppLog.init(supportDir: supportPath);
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    AppLog.e('flutter', '独立播放器窗口 Flutter 异常', details.exception, details.stack);
  };

  final payload = PlayerWindowPayload.decode(await _readPayload(payloadPath));
  if (payload == null) {
    AppLog.e('window', '独立播放器窗口载荷无效 $payloadPath');
    await setupStandalonePlayerWindow(title: 'MisaTV 播放器');
    runApp(
      const MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Center(
            child: Text('播放会话已失效', style: TextStyle(color: Colors.white70)),
          ),
        ),
      ),
    );
    return;
  }

  final store = await LocalStore.create();
  setupPlayerEngine(store.loadPlayerSettings().windowsRender);
  final http = AppHttp();
  final driveTokens = <String, String>{};
  final driveSeed = <String, String>{};
  final sourceService = SourceService(
    CmsSource(http),
    JsSpiderService(driveTokens: () => driveTokens, localSeed: () => driveSeed),
    PySpiderService(driveTokens: () => driveTokens),
    createJarSpiderService(
      driveTokens: () => driveTokens,
      driveSeed: () => driveSeed,
      http: http,
    ),
  );
  final state = AppState(
    store: store,
    http: http,
    sourceService: sourceService,
    searchService: SearchService(sourceService),
    liveService: LiveService(http, sourceService),
    driveTokens: driveTokens,
  );
  sourceService.jar.refreshDriveSession = state.refreshDriveSession;
  sourceService.jar.guestDriveEnabled = () =>
      state.playerSettings.driveGuestLinks;
  await state.init(playerWindow: true);
  // 子窗口的个人数据写入只进入待处理队列；每次入队尝试通知主窗口处理，
  // 发送成功不等于已持久化，确认以共享存储里的主窗口落盘回执为准。
  state.viewerRuntime?.notifyMain = () async {
    await notifyMainPlayerWindow('viewer-sync');
  };
  driveSeed.addAll(state.driveLocalSeed);
  state.addListener(
    () => driveSeed
      ..clear()
      ..addAll(state.driveLocalSeed),
  );

  final support = supportPath ?? (await getApplicationSupportDirectory()).path;
  final externalPlaylist = ExternalPlaylistService(
    sourceService: sourceService,
    parseService: state.parseService,
    config: () => state.config,
    jarReady: () => state.jarReady,
    preparePlay: state.preparePlay,
    unwrapPlayPage: state.unwrapPlayPage,
    warmUp: sourceService.jar.warmUpLocalPlayUrl,
    holdExternal: sourceService.jar.holdPlaybackForExternal,
    supportDir: support,
    relayBaseUrl: () => LocalRelay.instance.baseUrl,
  );
  state.externalPlaylist = externalPlaylist;
  await LocalRelay.instance.start(
    fileRoot: support,
    cacheDir: () => p.join(support, 'cache', 'stream'),
    cacheEnabled: () => state.playerSettings.streamCache,
    cacheLimitMb: () => state.playerSettings.streamCacheMb,
    driveTokens: () => state.driveTokens,
    rules: () => state.config?.rules ?? const [],
    purifyEnabled: () => state.playerSettings.m3u8Purify,
    davAuth: (id) => state.davService.authHeader(id),
    jvmProxyPort: () => sourceService.jar.activeHostProxyPort,
    catVodPort: (id) => NodeCatVodService.shared.ensurePort(id),
    guestDriveEnabled: () => state.playerSettings.driveGuestLinks,
    externalEpisodeResolver: externalPlaylist.resolveEpisode,
  );
  LocalRelay.instance.cacheOwnerProvider = () =>
      payload.vod?.viewerId ?? state.activeViewerId.value;
  ProxyRules.relayBase = () => LocalRelay.instance.baseUrl;
  NodeCatVodService.shared.relayBaseUrl = () => LocalRelay.instance.baseUrl;

  var closed = false;
  Future<void> shutdown() async {
    if (closed) return;
    closed = true;
    try {
      await sourceService.shutdown();
    } catch (_) {}
    try {
      await LocalRelay.instance.stop();
    } catch (_) {}
    // 关窗前先请主窗口处理未落盘队列并等待确认（有限等待；未确认项保留在
    // 共享队列，下次主窗口启动/同步时按绑定复查后重放）。
    try {
      await state.flushSecondaryViewerEvents();
    } catch (_) {}
    await notifyMainPlayerWindow('closed');
    await deletePlayerWindowPayload(payloadPath);
  }

  Future<void> close() async {
    await shutdown();
    await closeStandalonePlayerWindowNow();
  }

  await registerPlayerWindowControls(onClose: close);
  final title = payload.kind == 'vod'
      ? 'MisaTV · ${payload.vod?.detail.name ?? ''}'
      : 'MisaTV · ${payload.live?.channel.name ?? ''}';
  await setupStandalonePlayerWindow(title: _clipTitle(title));
  runApp(
    AppScope(
      state: state,
      child: _StandalonePlayerApp(
        state: state,
        payload: payload,
        onExit: close,
        onShutdown: shutdown,
      ),
    ),
  );
}

String _clipTitle(String value) {
  final text = value.trim();
  if (text.length <= 60) return text;
  return '${text.substring(0, 57)}…';
}

Future<String> _readPayload(String path) async {
  try {
    return await File(path).readAsString();
  } catch (_) {
    return '';
  }
}

class _StandalonePlayerApp extends StatefulWidget {
  const _StandalonePlayerApp({
    required this.state,
    required this.payload,
    required this.onExit,
    required this.onShutdown,
  });

  final AppState state;
  final PlayerWindowPayload payload;
  final Future<void> Function() onExit;
  final Future<void> Function() onShutdown;

  @override
  State<_StandalonePlayerApp> createState() => _StandalonePlayerAppState();
}

class _StandalonePlayerAppState extends State<_StandalonePlayerApp>
    with WindowListener {
  bool _closing = false;
  final _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) installSpiderDriveLogin(_navigatorKey);
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowClose() {
    unawaited(_close());
  }

  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    try {
      await widget.onShutdown();
    } finally {
      await closeStandalonePlayerWindowNow();
    }
  }

  Future<void> _switchSource(String keyword) async {
    await notifyMainPlayerWindow('search', arguments: {'keyword': keyword});
    await _close();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return WindowSettingsBuilder(
      state: state,
      builder: (context) => MaterialApp(
        navigatorKey: _navigatorKey,
        debugShowCheckedModeBanner: false,
        theme: AppTheme.build(state.accentColor, Brightness.light),
        darkTheme: AppTheme.build(state.accentColor, Brightness.dark),
        themeMode: state.themeMode,
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          // 必须用 cupertino_ui 的实现：该包定义了独立的 CupertinoLocalizations
          // 类型，flutter_localizations 的同名类与之不兼容，替换后 macOS/iOS 的
          // Cupertino 菜单会静默回落成英文默认值（见 ADR 002）。
          GlobalCupertinoLocalizations.delegate,
        ],
        // 无边框子窗口没有系统边缘，缩放交给 `windowFrame` 的 Flutter 边缘层。
        home: windowFrame(_home()),
      ),
    );
  }

  Widget _home() {
    final payload = widget.payload;
    final vod = payload.vod;
    if (vod != null) {
      return PlayerPage(
        preResolvedPlay: vod.initialFromEpisode ? vod.initialPlay : null,
        session: PlayerSession(
          detail: vod.detail,
          site: vod.site,
          flag: vod.flag,
          episodeIndex: vod.episodeIndex,
          episodes: vod.episodes,
          initialPlay: vod.initialFromEpisode ? null : vod.initialPlay,
          startPositionMs: vod.startPositionMs,
          ephemeral: vod.ephemeral,
          historyEpisodeIndex: vod.historyEpisodeIndex,
          viewerId: vod.viewerId == null ? null : ViewerId(vod.viewerId!),
          viewerSessionId: vod.viewerSessionId,
          versionId: vod.versionId,
          loadFullDetail: vod.loadFullDetail
              ? () => widget.state.sourceService.detail(
                  vod.site,
                  vod.detail.detailLookupId,
                  name: vod.detail.name,
                )
              : null,
        ),
        onExit: widget.onExit,
        onSwitchSource: _switchSource,
        onVideoAspect: fitAppWindowToVideo,
      );
    }
    final live = payload.live;
    if (live != null) {
      return LivePlayerPage(
        bean: live.bean,
        channel: live.channel,
        initialLine: live.initialLine,
        epg: live.epg,
        groups: live.groups,
        epgEntries: live.epgEntries,
        initialGroup: live.initialGroup,
        onExit: widget.onExit,
      );
    }
    return const Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: Text('没有可播放的会话', style: TextStyle(color: Colors.white70)),
      ),
    );
  }
}
