import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';

import '../core/app_version.dart';
import '../core/logging/app_log.dart';
import '../core/logging/log_redact.dart';
import '../core/net/app_http.dart';
import '../core/net/proxy_config.dart';
import '../core/net/proxy_runtime.dart';
import '../core/net/url_utils.dart';
import '../core/platform/system_notification_bridge.dart';
import '../core/utils/json_utils.dart';
import '../models/dav.dart';
import '../models/drive_account.dart';
import '../models/live.dart';
import '../models/media_server.dart';
import '../models/nav_bar_position.dart';
import '../models/site_config.dart';
import '../models/source_health.dart';
import '../models/sync_settings.dart';
import '../models/user_data.dart';
import '../models/vod.dart';
import '../models/xunlei_account.dart';
import '../services/backup_data.dart';
import '../services/viewer/member_runtime.dart';
import '../services/viewer/history_progress_applier.dart';
import '../services/viewer/playback_target.dart';
import '../services/viewer/progress_merge.dart';
import '../services/viewer/progress_service.dart'
    show BundleImportChannel, BundleImportOutcome;
import '../services/viewer/legacy_sync_guard.dart';
import '../models/viewer_identity.dart' show MediaTarget, ViewerId, ViewerKind;
import '../services/config_parser.dart';
import '../services/content_filter.dart';
import '../services/matching/episode_normalizer.dart';
import '../services/player/player_assistant_prefs.dart';
import '../services/viewing/viewing_event_store.dart';
import '../services/viewing_stats/viewing_stats.dart';
import '../ui/widgets/follow_center/follow_center.dart';
import '../services/danmaku/danmaku_service.dart';
import '../services/danmaku/danmaku_settings.dart';
import '../services/discover/discover_service.dart';
import '../services/drive/drive_line_hint.dart';
import '../services/drive/baidu_session.dart';
import '../services/drive/bili_session.dart';
import '../services/drive/pan115_session.dart';
import '../services/drive/quark_session.dart';
import '../services/drive/uc_session.dart';
import '../services/artwork/artwork_service.dart';
import '../services/jvm/jvm_runtime.dart';
import '../services/jar_spider/spider_failure.dart';
import '../services/jar_spider/warmup_plan.dart';
import '../services/js_spider/cat_config_bridge.dart';
import '../services/js_spider/node_cat_vod.dart';
import '../services/lan/flow_payload.dart';
import '../services/lan/lan_discovery.dart';
import '../services/lan/lan_server.dart';
import '../services/media/local_media_service.dart';
import '../services/media/media_server_service.dart';
import '../services/party/watch_party.dart';
import '../services/py_spider/py_runtime.dart';
import '../services/kazumi/kazumi_rule.dart';
import '../services/live/epg_service.dart';
import '../services/live/live_ua_policy.dart';
import '../services/player/external_playlist.dart';
import '../services/player/external_players.dart';
import '../services/player/skip_segments.dart';
import '../services/relay/local_relay.dart';
import '../services/relay/relay_access.dart';
import '../services/relay/proxy_rules.dart';
import '../services/live_service.dart';
import '../services/local_store.dart';
import '../services/parse/parse_service.dart';
import '../services/play_page_unwrap.dart';
import '../services/quotes/quote_service.dart';
import '../services/search_service.dart';
import '../services/source_circuit_breaker.dart';
import '../services/source_service.dart';
import '../services/spider_debug/spider_debug_service.dart';
import '../ui/widgets/family_profiles/family_profiles.dart';
import '../services/subtitle/subtitle_service.dart';
import '../services/sync/history_sync.dart';
import '../services/sync/profile_name_sync.dart';
import '../services/sync/sync_bundle.dart';
import '../services/sync/sync_device.dart';
import '../services/download/download_settings.dart';
import '../services/download/video_download_manager.dart';
import '../services/playback/playback_in_use.dart';
import '../services/torrent/download_manager.dart';
import '../services/torrent/torrent_play.dart';
import '../services/torrent/xunlei_cloud.dart';
import '../services/webdav/dav_service.dart';

class ImportOutcome {
  const ImportOutcome({
    required this.profile,
    required this.report,
    this.warnings = const [],
    this.mergedCount = 0,
    this.depotChildCount = 0,
  });

  final ConfigProfile profile;
  final ImportReport report;
  final List<String> warnings;
  final int mergedCount;
  final int depotChildCount;

  int get siteCount => report.total;
}

/// 导入前的差异预览。只解析、不落盘；确认后再走 [AppState.commitImportPreview]。
class ImportPreview {
  const ImportPreview({
    required this.text,
    required this.url,
    required this.baseUrl,
    required this.name,
    required this.siteCount,
    required this.liveCount,
    required this.added,
    required this.removed,
    required this.changed,
    this.warnings = const [],
    this.depotEntries = const [],
    this.nameIsCustom = false,
  });

  final String text;
  final String url;
  final String baseUrl;
  final String name;
  final int siteCount;
  final int liveCount;
  final int added;
  final int removed;
  final int changed;
  final List<String> warnings;
  final List<MultiConfigEntry> depotEntries;

  /// [name] 是否来自用户手填（否则是按 URL 自动生成的）。
  ///
  /// 只有用户手填的名字才写 `ConfigProfile.nameUpdatedAt` 并参与跨端同步。
  final bool nameIsCustom;

  bool get isLiveOnly => siteCount == 0 && liveCount > 0;
  bool get isDepot => depotEntries.isNotEmpty;
}

class AppException implements Exception {
  AppException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _AppPlaybackBinding {
  _AppPlaybackBinding({
    required this.session,
    required this.target,
    required this.seq,
    required this.viewerId,
    required this.historyKey,
    required this.episodeToken,
  });

  final PlaybackSession session;
  final MediaTarget target;
  int seq;
  final ViewerId viewerId;
  final String historyKey;

  /// 打开该会话时的线路/集名/集下标绑定：换集后的新绑定不得接收旧集迟到写入。
  final String episodeToken;
}

class AppState extends ChangeNotifier {
  AppState({
    required this.store,
    required this.http,
    required this.sourceService,
    required this.searchService,
    required this.liveService,
    required this.driveTokens,
  });

  final LocalStore store;
  final AppHttp http;
  final SourceService sourceService;
  final SearchService searchService;
  final LiveService liveService;
  late final ParseService parseService = ParseService(http);
  late final SubtitleService subtitleService = SubtitleService(
    tokens: () => {'assrt': assrtToken},
    customApis: () => customSubtitleApis,
  );
  late final DanmakuService danmakuService = DanmakuService(
    settingsJson: () => {'danmaku': danmakuSettings.toJsonString()},
  );
  late final QuoteService quoteService = QuoteService(http, store);
  late final DiscoverService discoverService = DiscoverService(http);

  /// 沉浸观影横图封面：按设置优先级从豆瓣 / TMDB / IMDb 解析。
  late final ArtworkService artworkService = ArtworkService(
    http,
    () => playerSettings,
    store: store,
  );
  late final EpgService epgService = EpgService();
  late final DavService davService = DavService(store);

  /// 多端同步设置（设备名 / WebDAV 目标 / 局域网配对码）。
  SyncSettings syncSettings = const SyncSettings();

  /// Emby / Jellyfin 服务器管理。
  late final MediaServerService mediaServers = MediaServerService(store, http);

  /// 本地媒体库（扫描用户选择的文件夹）。
  late final LocalMediaService localMedia = LocalMediaService(store);

  /// aria2 下载管理器（桌面端在 main 里接入同一个 BT 引擎）。
  final DownloadManager downloadManager = DownloadManager();

  /// 播放器「下载视频」的任务管理：记录持久化，支持暂停 / 继续 / 删除。
  ///
  /// 成员、下载许可、在播占用都从这里实时取：异步下载/清理完成时复核，
  /// 切档或儿童撤权后不会继续操作别人的文件。
  late final VideoDownloadManager videoDownloads = VideoDownloadManager(
    store,
    settingsStore: DownloadSettingsStore(),
    currentMemberIdProvider: () => activeViewerId.value,
    allowsDownloadOperationProvider: (surface) =>
        _activeFamilyMember?.allowDownloads ?? true,
    inUsePathsProvider: () => PlaybackInUseRegistry.paths,
  );

  /// 局域网同步服务：给其他设备提供同步包与「一起看」房间。
  late final LanServer lanServer = LanServer(
    deviceName: () => syncDeviceName,
    token: () => syncSettings.lanToken,
    snapshot: buildSyncBundle,
    apply: applySyncBundle,
    onFlow: _onFlowReceived,
    onFlowProgress: _onFlowProgress,
    devicePlatform: () => flowDevicePlatform,
  );

  /// 局域网设备发现（UDP 广播）。只有用户打开「设备流转」时才启动，
  /// 避免平时无谓地占用 9981 端口与发广播。
  ///
  /// `deviceId` 用同步设置里持久化的设备 ID，重启后保持一致，对端才能正确去重。
  late final LanDiscovery lanDiscovery = LanDiscovery(
    deviceId: syncSettings.deviceId,
    deviceName: () => syncDeviceName,
  );

  /// 本机平台标识，流转列表里显示图标用。
  String get flowDevicePlatform {
    if (kIsWeb) return 'web';
    return defaultTargetPlatform.name;
  }

  /// 收到别的设备推来的流转。
  ///
  /// 这里只做「接受」：真正的播放在 UI 层（需要 context 才能推路由），
  /// 通过 [onFlowRequest] 回调交给界面，界面接住后播完再回来。
  Future<FlowAck> _onFlowReceived(
    FlowPayload payload,
    String remoteHost,
  ) async {
    final handler = onFlowRequest;
    if (handler == null) {
      return const FlowAck(accepted: false, message: '当前设备未就绪，稍后再试');
    }
    try {
      final message = await handler(payload, remoteHost);
      if (message == null) {
        return const FlowAck(accepted: true);
      }
      return FlowAck(accepted: false, message: message);
    } catch (e) {
      AppLog.w('lan', '处理设备流转失败', e);
      return FlowAck(accepted: false, message: '接收失败：$e');
    }
  }

  /// 收到接收方回传的播放进度（它退出播放 / 播完时）。
  ///
  /// 接收端的流转会话是 ephemeral，不写它自己的历史；进度只能从这里回来，
  /// 否则本机续播位置永远停在推出去那一刻。
  Future<void> _onFlowProgress(FlowProgress progress) async {
    AppLog.i(
      'lan',
      '收到流转进度回传：来自 ${progress.fromDevice} 《${progress.vodName}》'
          '${progress.episodeName} ${progress.positionMs}ms',
    );
    final sourceKey = progress.sourceKey.trim();
    final vodId = progress.vodId.trim();
    if (sourceKey.isEmpty || vodId.isEmpty) {
      AppLog.w('lan', '流转进度缺少 sourceKey / vodId，无法定位历史条目');
      return;
    }
    final existing = historyFor(sourceKey, vodId);
    if (existing == null) {
      AppLog.i('lan', '本机没有这条历史，忽略进度回传');
      return;
    }
    await updateHistoryProgress(
      '$sourceKey|$vodId',
      progress.positionMs,
      progress.durationMs > 0 ? progress.durationMs : existing.durationMs,
    );
  }

  /// 收到流转时的实际处理器，由 UI 层注入（它需要 context 打开播放器）。
  /// 返回 null 表示已接受并开始播放；返回字符串表示拒绝原因。
  Future<String?> Function(FlowPayload payload, String remoteHost)?
  onFlowRequest;

  /// 当前是否有播放器页面处于打开状态。
  ///
  /// 设备流转要用它决定「直接播」还是「先弹确认」：正在看片时被别人的流转
  /// 打断体验很差。播放器页在 initState / dispose 里设置与清除。
  bool isPlayingSomething = false;

  /// 「一起看」房间状态（房主 / 观众）。
  late final WatchPartyService watchParty = WatchPartyService(
    deviceName: () => syncDeviceName,
  );

  /// 本机显示名：用户没填时用系统主机名。
  String get syncDeviceName {
    final custom = syncSettings.deviceName.trim();
    return custom.isEmpty ? defaultSyncDeviceName() : custom;
  }

  /// 修改局域网里展示的设备名（同步 / 一起看 / 设备流转共用）。
  ///
  /// 设备发现与服务端都持有 `() => syncDeviceName` 回调，改名后下一轮公告
  /// 立即生效，不需要重启。
  Future<void> setDeviceName(String value) async {
    final name = value.trim();
    syncSettings = syncSettings.copyWith(
      deviceName: name.length > 32 ? name.substring(0, 32) : name,
    );
    await store.saveSyncSettings(syncSettings);
    notifyListeners();
  }

  /// 磁力（BT）播放编排：桌面端在 main 里注入；Web 版为 null。
  TorrentPlay? torrentPlay;

  /// 蜘蛛调试服务（默认关闭）：设置页与 `--dart-define` 可开启。
  final SpiderDebugService spiderDebug = SpiderDebugService();

  /// 第三方播放器的选集列表：桌面端在 main 里注入；Web 版为 null。
  ExternalPlaylistService? externalPlaylist;

  /// 迅雷云盘（磁力离线下载）；桌面端 main 注入 TorrentPlay 时复用同一实例。
  late final XunleiCloudService xunleiCloudService = XunleiCloudService(
    store: store,
    logger: (message) => AppLog.i('xunlei', message),
    onChanged: () {
      _syncDriveTokens();
      notifyListeners();
    },
  );

  XunleiAccount get xunleiAccount => xunleiCloudService.account;

  /// 详情页点演员 / 推荐条目后，让搜索页执行一次全源搜索（序号变化即触发）。
  String? pendingSearchKeyword;
  int pendingSearchSeq = 0;

  /// 外部发起的搜索要锁定的站点 key；null = 搜全部源。
  ///
  /// 点播页的「仅搜索当前站点」用它把搜索范围收窄到当前选中的站点。
  String? pendingSearchSiteKey;

  /// provider → Cookie；由本类维护，蜘蛛服务读取以注入 ext。
  final Map<String, String> driveTokens;

  bool ready = false;
  List<ConfigProfile> profiles = [];

  /// 01C-3：成员运行时（默认成员 + 主/子窗口写入隔离）。
  ViewerMemberRuntime? viewerRuntime;

  /// 当前活动成员；旧用户默认进入默认成员，旧个人数据归默认成员。
  ViewerId activeViewerId = ViewerId.defaultMember;

  /// 诊断/选源按成员隔离使用的键（保持默认成员旧键名 'default' 兼容）。
  String get activeMemberKey =>
      activeViewerId.isDefaultMember ? 'default' : activeViewerId.value;

  bool get isSecondaryViewerWindow => viewerRuntime?.secondaryWindow ?? false;

  final Map<String, _AppPlaybackBinding> _playbackBindings = {};
  int _playbackSessionSeq = 0;

  int get _historyKeepLimit =>
      playerSettings.historyLimit.clamp(30, 500).toInt();

  /// 独立播放器窗口载荷生成时绑定成员与会话：之后主窗口切换成员也不改变
  /// 这次子窗口播放的归属。
  Future<({String sessionId, String viewerId})?>
  prepareStandalonePlaybackBinding({
    required VodDetail detail,
    required SourceBean? site,
    required String flag,
    required int episodeIndex,
    required String episodeName,
    int totalEpisodes = 0,
  }) async {
    final runtime = viewerRuntime;
    if (runtime == null) return null;
    final owner = activeViewerId;
    final key = '${detail.sourceKey}|${detail.id}';
    final target = buildPlaybackTarget(
      detail: detail,
      site: site,
      flag: flag,
      episodeIndex: episodeIndex,
      episodeName: episodeName,
      profileId: activeProfileId,
      totalEpisodes: totalEpisodes,
    );
    final sessionId =
        'win-${DateTime.now().microsecondsSinceEpoch}-${++_playbackSessionSeq}';
    final session = await runtime.prepareMainSession(
      sessionId: sessionId,
      viewerId: owner,
      target: target,
      historyKey: key,
      meta: _historyTargetMeta(
        detail: detail,
        site: site,
        flag: flag,
        episodeIndex: episodeIndex,
        episodeName: episodeName,
      ),
      explicitReplay: true,
      authorizationRef: 'ui',
    );
    if (session == null) return null;
    return (sessionId: sessionId, viewerId: owner.value);
  }

  Map<String, String> _historyTargetMeta({
    required VodDetail detail,
    required SourceBean? site,
    required String flag,
    required int episodeIndex,
    required String episodeName,
  }) => {
    'name': detail.name,
    'sourceName': site?.displayName ?? '',
    'flag': flag,
    'episodeName': episodeName,
    'episodeIndex': '$episodeIndex',
    if (detail.detailRequestId.isNotEmpty)
      'detailRequestId': detail.detailRequestId,
    if (detail.remarks.isNotEmpty) 'remarks': detail.remarks,
  };

  void _reloadActiveHistoryFromStore(ViewerId viewer, {bool notify = true}) {
    if (viewer != activeViewerId) return;
    history = store.loadHistory()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (notify) notifyListeners();
  }

  /// 主窗口真实播放器的打开/进度保存：统一走成员会话校验 + 目标增量写入。
  Future<bool> _recordPlaybackOpenViaRuntime({
    required ViewerMemberRuntime runtime,
    required ViewerId owner,
    required MediaTarget target,
    required HistoryItem item,
    required String historyKey,
    required Map<String, String> meta,
    required String episodeToken,
    String? sessionId,
  }) async {
    final sid =
        sessionId ??
        'main-${DateTime.now().microsecondsSinceEpoch}-${++_playbackSessionSeq}';
    final session = await runtime.prepareMainSession(
      sessionId: sid,
      viewerId: owner,
      target: target,
      historyKey: historyKey,
      meta: meta,
      explicitReplay: true,
      authorizationRef: 'ui',
    );
    if (session == null) return false;
    final binding = _AppPlaybackBinding(
      session: session,
      target: target,
      seq: 1,
      viewerId: owner,
      historyKey: historyKey,
      episodeToken: episodeToken,
    );
    _playbackBindings[historyKey] = binding;
    final event = PendingProgressEvent(
      idempotencyId: 'm-${session.sessionId}-1',
      sessionId: session.sessionId,
      viewerId: session.viewerId,
      target: session.target,
      clearEpoch: session.clearEpoch,
      recordGeneration: session.recordGeneration,
      seq: 1,
      positionMs: item.positionMs,
      durationMs: item.durationMs,
      sentAtMs: item.updatedAt,
    );
    final decision = await runtime.submitMainEvent(
      session,
      event,
      fullItem: item,
    );
    if (decision.accepted || decision.reason == MergeReason.duplicateIgnored) {
      _reloadActiveHistoryFromStore(owner);
      return true;
    }
    AppLog.w(
      'viewer',
      '主窗口历史写入未接受：${decision.reason.name} ${decision.message ?? ''}',
    );
    return false;
  }

  /// 订阅原文快照（每个档案最多 3 份，总量最多 12 份），回滚用。
  List<ConfigSnapshot> profileHistory = [];
  String? activeProfileId;

  /// 订阅解析出的基础配置（不含本地 Kazumi 规则源）。
  SiteConfig? _config;

  /// 换配置时同步刷新「代理规则」：TVBox `rules[].hosts` 命中的请求走本机中继。
  void _setConfig(SiteConfig? value) {
    _config = value;
    ProxyRules.current = ProxyRules.fromRules(value?.rules ?? const []);
  }

  /// 测试用：直接注入订阅配置，不经过网络/档案解析。
  @visibleForTesting
  void debugSetConfig(SiteConfig? value) => _setConfig(value);

  /// 用户导入的 Kazumi 规则；启动时合并进 [config]。
  List<KazumiRule> kazumiRules = const [];

  SiteConfig? _kazumiMerged;
  SiteConfig? _kazumiMergedBase;
  int _kazumiRev = 0;

  /// 当前生效配置 = 订阅配置 + 本地 Kazumi 规则源。
  SiteConfig? get config {
    final base = _config;
    if (base == null) return null;
    if (kazumiRules.isEmpty) return base;
    final cached = _kazumiMerged;
    if (cached != null &&
        _kazumiMergedBase == base &&
        _kazumiRev == _kazumiMergedRev) {
      return cached;
    }
    final sites = <SourceBean>[...base.sites];
    final keys = {for (final site in sites) site.key};
    final deleted = activeProfile?.deletedSiteKeys.toSet() ?? const <String>{};
    for (final rule in kazumiRules) {
      final bean = rule.toSourceBean();
      if (deleted.contains(bean.key)) continue;
      if (keys.add(bean.key)) sites.add(bean);
    }
    final merged = SiteConfig(
      sites: sites,
      parses: base.parses,
      lives: base.lives,
      flags: base.flags,
      spider: base.spider,
      jarCache: base.jarCache,
      danmaku: base.danmaku,
      wallpaper: base.wallpaper,
      hosts: base.hosts,
      rules: base.rules,
      doh: base.doh,
      ads: base.ads,
      proxy: base.proxy,
      headers: base.headers,
    );
    _kazumiMerged = merged;
    _kazumiMergedBase = base;
    _kazumiMergedRev = _kazumiRev;
    return merged;
  }

  int _kazumiMergedRev = 0;

  String? activeSiteKey;

  /// 当前直播订阅（独立于点播档案，切换点播不会改变它）。
  String? activeLiveProfileId;

  /// 当前直播订阅解析后的配置（只取 lives；点播的 config 仍是 activeProfile）。
  SiteConfig? liveConfig;

  /// 当前直播源（按 `名称|地址` 记录），直播页与设置页共用。
  String? activeLiveKey;
  ThemeMode themeMode = ThemeMode.system;
  int accentIndex = 0;

  NavBarPosition navBarPosition = NavBarPosition.bottom;

  /// 导航栏尺寸：0 紧凑 / 1 标准 / 2 较大 / 3 超大。
  int navBarSize = 1;

  /// 自动隐藏时从所选边缘滑出。
  bool navBarAutoHide = false;

  /// 首页每行封面数：0 = 自动（按窗口宽度），4-8 = 固定列数。
  int homeColumns = 0;

  /// 首页分类浏览方式：0 = 换页（上一页 / 下一页），1 = 瀑布（滑到底自动加载）。
  int homeBrowseMode = 0;

  /// 直播页频道布局：0 = 网格（一行多个），1 = 平铺（一行一个，完整显示标题）。
  int liveLayoutMode = 0;

  /// 收藏的直播频道（`直播源|分组|频道名`），跨启动保留。
  Set<String> liveFavorites = <String>{};

  /// 首页顶部是否显示影视台词轮换。
  bool showMovieQuotes = true;

  /// 记住的启动窗口大小（逻辑像素）；null = 按显示器比例自动计算。
  Size? rememberedWindowSize;

  /// 首次启动的用户协议是否已同意（同意后不再弹窗）。
  bool eulaAccepted = false;
  List<FavoriteItem> favorites = [];
  List<HistoryItem> history = [];

  /// 历史墓碑：删除 / 清空的版本号。合并外部历史时用它挡住「复活」。
  HistoryTombstones historyTombstones = HistoryTombstones.empty;
  List<String> searchHistory = [];
  PlayerSettings playerSettings = const PlayerSettings();

  /// 内置代理（HTTP / SOCKS5）：Dart、JVM、Python 网络都走同一个本机桥。
  ProxyConfig proxy = const ProxyConfig();
  Map<String, DriveAccount> driveAccounts = {};
  final Set<String> _refreshingDriveSessions = {};

  /// 跳过片头片尾记录（键 `资源|集`；本集无记录时沿用资源最近一次设置）。
  Map<String, SkipRecord> skipSegments = {};

  /// 按选择时间排列的字幕记忆。旧版无 mode 的记录为在线字幕 p/i/n。
  Map<String, Map<String, String>> subtitleChoices = {};

  Map<String, String>? playerSubtitleChoiceFor(
    String resource,
    String episode,
  ) {
    final exact = subtitleChoices['$resource|$episode'];
    if (exact != null && exact.isNotEmpty) return exact;
    // 文件和在线字幕只适用于原集。资源 ID 本身可能含有分隔符。
    for (final key in subtitleChoices.keys.toList().reversed) {
      if (key.lastIndexOf('|') != resource.length ||
          !key.startsWith(resource)) {
        continue;
      }
      final choice = subtitleChoices[key]!;
      if (const {'embedded', 'off', 'auto'}.contains(choice['mode'])) {
        return choice;
      }
    }
    return null;
  }

  /// 取本集记录的上次选择（无则 null）。
  Map<String, String>? subtitleChoiceFor(String resource, String episode) {
    final exact = subtitleChoices['$resource|$episode'];
    if (exact != null && exact.isNotEmpty) return exact;
    // 没有本集记录时沿用同资源最近一次（连续看剧时不必每集重选）。
    for (final e in subtitleChoices.entries) {
      if (e.key.startsWith('$resource|') && e.value.isNotEmpty) return e.value;
    }
    return null;
  }

  /// 记住本集用了哪条字幕。
  Future<void> saveSubtitleChoice({
    required String resource,
    required String episode,
    required String providerId,
    required String id,
    required String name,
  }) => savePlayerSubtitleChoice(resource, episode, {
    'p': providerId,
    'i': id,
    'n': name,
  });

  Future<void> savePlayerSubtitleChoice(
    String resource,
    String episode,
    Map<String, String> choice,
  ) async {
    final key = '$resource|$episode';
    subtitleChoices.remove(key);
    subtitleChoices[key] = Map.of(choice);
    // 总共保留最近的 200 条选择。
    if (subtitleChoices.length > 200) {
      final keys = subtitleChoices.keys.take(subtitleChoices.length - 200);
      for (final k in keys.toList()) {
        subtitleChoices.remove(k);
      }
    }
    await store.saveSubtitleChoices(subtitleChoices);
    notifyListeners();
  }

  /// 清掉本集的字幕记忆（用户点「关闭字幕」时）。
  Future<void> clearSubtitleChoice({
    required String resource,
    required String episode,
  }) async {
    subtitleChoices.remove('$resource|$episode');
    await store.saveSubtitleChoices(subtitleChoices);
    notifyListeners();
  }

  /// 源健康度落盘防抖：一轮搜索会连续触发几十次成功/失败回调。
  Timer? _sourceHealthSaveTimer;

  /// 本地导入的直播线路：独立于订阅，切档案 / 刷新订阅都不会丢。
  List<LiveBean> localLives = [];
  String assrtToken = '';
  String customSubtitleApis = '';

  /// 自定义直播 UA 设置（默认 UA + 按接口的例外规则）；空 = 沿用自动探测。
  LiveUaPolicy liveUaPolicy = LiveUaPolicy.none;
  DanmakuSettings danmakuSettings = DanmakuSettings.defaults();
  ContentFilterSettings contentFilter = ContentFilterSettings.defaults();

  /// JAR / DEX 蜘蛛源是否可用：桌面端取决于 JVM 运行时是否已安装，
  /// 安卓端由 ART / DexClassLoader 原生加载，天然就绪。
  bool jarReady = false;

  static const accentPalette = <Color>[
    Color(0xFF8FBF8F), // 抹茶绿（Kazumi 风格）
    Color(0xFF7EA6E0), // 雾蓝
    Color(0xFFE0A27E), // 暖橙
    Color(0xFFC48FD1), // 薰衣草
    Color(0xFFE07E8C), // 莓红
  ];

  Color get accentColor =>
      accentPalette[accentIndex.clamp(0, accentPalette.length - 1)];

  ConfigProfile? get activeProfile {
    for (final p in profiles) {
      if (p.id == activeProfileId) return p;
    }
    return null;
  }

  ConfigProfile? get activeLiveProfile {
    for (final p in profiles) {
      if (p.id == activeLiveProfileId) return p;
    }
    return null;
  }

  /// 点播订阅：过滤掉纯直播订阅，避免它把点播配置清空。
  List<ConfigProfile> get vodProfiles =>
      profiles.where((p) => !p.isLiveOnly).toList();

  /// 可作为直播订阅的档案（含 lives 的 JSON 或纯 M3U/TXT 订阅）。
  List<ConfigProfile> get liveProfiles =>
      profiles.where((p) => p.liveCount > 0).toList();

  /// 非多仓的点播档案：选源弹层里仍用芯片快捷切换。
  List<ConfigProfile> get standaloneVodProfiles =>
      vodProfiles.where((p) => !p.isDepotChild).toList();

  /// 多仓分组：只聚合元数据，不解析未加载子仓的正文。
  List<ConfigDepotGroup> get depotGroups {
    final order = <String>[];
    final byId = <String, List<ConfigProfile>>{};
    for (final profile in profiles) {
      if (!profile.isDepotChild) continue;
      if (!byId.containsKey(profile.depotId)) order.add(profile.depotId);
      byId.putIfAbsent(profile.depotId, () => []).add(profile);
    }
    return [
      for (final id in order)
        ConfigDepotGroup(
          id: id,
          name: byId[id]!.first.depotName.trim().isNotEmpty
              ? byId[id]!.first.depotName.trim()
              : id,
          children: byId[id]!
            ..sort((a, b) => a.depotOrder.compareTo(b.depotOrder)),
        ),
    ];
  }

  SourceBean? get activeSite {
    final c = config;
    if (c == null) return null;
    for (final s in c.sites) {
      if (s.key == activeSiteKey) return s;
    }
    return fallbackSite;
  }

  /// 按 key 找站点：搜索结果 / 详情目录可能来自非当前源。
  SourceBean? siteByKey(String key) {
    if (key.isEmpty) return null;
    for (final site in config?.sites ?? const <SourceBean>[]) {
      if (site.key == key) return site;
    }
    return null;
  }

  /// 自动选源时优先 CMS / JS / PY，最后才用 JAR（部分 JAR 源是加固壳，未必能跑）。
  /// Kazumi 规则源的首页是通用新番榜单，不抢占默认源。
  SourceBean? get fallbackSite {
    for (final s in usableSites) {
      if (s.supported && !s.isKazumi) return s;
    }
    for (final s in usableSites) {
      if (s.supported) return s;
    }
    return usableSites.isNotEmpty ? usableSites.first : null;
  }

  /// JAR 源是否可用取决于 JVM 运行时是否已安装。
  bool isSiteUsable(SourceBean site) =>
      site.supported || (jarReady && site.isJarSpider);

  /// 当前站点是豆瓣推荐源：点击条目要改为全源搜索，而不是进详情页。
  bool get activeSiteIsDouban => activeSite?.isDouban ?? false;

  /// 条目所属站点是否是豆瓣推荐源（历史 / 收藏 / 搜索结果共用）。
  bool isDoubanSourceKey(String key) {
    if (key.isEmpty) return false;
    for (final site in config?.sites ?? const <SourceBean>[]) {
      if (site.key == key) return site.isDouban;
    }
    return false;
  }

  List<SourceBean> get usableSites =>
      config?.sites.where(isSiteUsable).toList() ?? const [];

  /// 直播播放要用的 host → 请求头规则。
  ///
  /// 直播订阅和点播订阅可能是两份档案：先取直播订阅自己的，再补充点播
  /// 订阅里的规则（同一 host 以直播订阅为准）。
  List<HeaderRule> get liveHeaderRules {
    final out = <HeaderRule>[];
    final seen = <String>{};
    for (final rule in <HeaderRule>[
      ...?liveConfig?.headers,
      ...?config?.headers,
    ]) {
      if (seen.add(rule.host.toLowerCase())) out.add(rule);
    }
    return out;
  }

  List<LiveBean> get lives {
    final subscription = liveConfig?.lives ?? const <LiveBean>[];
    if (localLives.isEmpty) return subscription;
    final out = <LiveBean>[...subscription];
    final seen = <String>{for (final bean in subscription) liveKeyOf(bean)};
    for (final bean in localLives) {
      if (seen.add(liveKeyOf(bean))) out.add(bean);
    }
    return out;
  }

  String liveKeyOf(LiveBean bean) => '${bean.name}|${bean.url}';

  /// 原始 JSON 条目的直播 key；与 ConfigParser 一样，url 为空时回落到 api。
  static String rawLiveKeyOf(Object? item, [int index = 0]) {
    if (item is! Map) return '';
    final rawUrl = (item['url'] ?? '').toString();
    final url = rawUrl.trim().isNotEmpty
        ? rawUrl
        : (item['api'] ?? '').toString();
    final rawName = (item['name'] ?? '').toString();
    final name = rawName.trim().isEmpty ? '线路${index + 1}' : rawName;
    return '$name|$url';
  }

  static int _rawLiveIndex(List<dynamic> lives, String key) {
    for (var i = 0; i < lives.length; i++) {
      if (rawLiveKeyOf(lives[i], i) == key) return i;
    }
    return -1;
  }

  /// 当前直播源的下标：没设置或配置里已不存在时回落到第一条。
  int get activeLiveIndex {
    final list = lives;
    if (list.isEmpty) return 0;
    final index = list.indexWhere((b) => liveKeyOf(b) == activeLiveKey);
    return index < 0 ? 0 : index;
  }

  LiveBean? get activeLive => lives.isEmpty ? null : lives[activeLiveIndex];

  Future<void> setActiveLive(LiveBean bean) async {
    final key = liveKeyOf(bean);
    if (key == activeLiveKey) return;
    activeLiveKey = key;
    await store.setActiveLiveKey(key);
    notifyListeners();
  }

  int get _subscriptionLiveCount => liveConfig?.lives.length ?? 0;

  /// 编辑一条直播源：订阅线路写回原始 JSON，本地线路写回本地列表。
  Future<bool> updateLiveSource(int index, LiveBean bean) async {
    final list = lives;
    if (index < 0 || index >= list.length) return false;
    final oldKey = liveKeyOf(list[index]);
    final newKey = liveKeyOf(bean);
    final wasActive = activeLiveKey == oldKey;
    if (index >= _subscriptionLiveCount) {
      final localIndex = index - _subscriptionLiveCount;
      if (localIndex < 0 || localIndex >= localLives.length) return false;
      localLives[localIndex] = bean;
      await store.saveLocalLives(localLives);
      if (wasActive) {
        activeLiveKey = newKey;
        await store.setActiveLiveKey(activeLiveKey);
      }
      notifyListeners();
      return true;
    }
    final profile = activeLiveProfile;
    final ok = await _editRawLives(
      (rawLives) {
        final rawIndex = _rawLiveIndex(rawLives, oldKey);
        if (rawIndex < 0) return;
        final old = rawLives[rawIndex];
        final entry = old is Map
            ? Map<String, dynamic>.from(old)
            : <String, dynamic>{};
        entry['name'] = bean.name;
        final type = bean.type.trim();
        entry['type'] = int.tryParse(type) ?? (type.isEmpty ? 0 : type);
        // 有的源只写 `api` 不写 `url`：沿用原字段，避免凭空多出一个 url。
        final hasUrl = (entry['url'] ?? '').toString().trim().isNotEmpty;
        if (hasUrl || entry['api'] == null) {
          entry['url'] = bean.url;
        } else {
          entry['api'] = bean.url;
        }
        if (bean.epg.trim().isEmpty) {
          entry.remove('epg');
        } else {
          entry['epg'] = bean.epg.trim();
        }
        if (bean.timeZone.trim().isEmpty) {
          entry.remove('timeZone');
        } else {
          entry['timeZone'] = bean.timeZone.trim();
        }
        // 自定义 UA：留空就删掉该字段，让加载时回落到自动探测
        // （已知服务用其指定 UA，其余用 okhttp/3.12.0）。
        if (bean.ua.trim().isEmpty) {
          entry.remove('ua');
        } else {
          entry['ua'] = bean.ua.trim();
        }
        rawLives[rawIndex] = entry;
      },
      markRestored: {newKey},
      removeAdded: {oldKey},
      markAdded: profile?.addedLiveKeys.contains(oldKey) == true
          ? {newKey}
          : const {},
    );
    if (ok && wasActive) {
      activeLiveKey = newKey;
      await store.setActiveLiveKey(activeLiveKey);
      notifyListeners();
    }
    return ok;
  }

  /// 删除一条直播源；删掉的正好是当前线路时回落到第一条。
  ///
  /// 订阅线路同时写入 tombstone，刷新订阅时不会重新出现。
  Future<bool> removeLiveSource(int index) async {
    final list = lives;
    if (index < 0 || index >= list.length) return false;
    if (index >= _subscriptionLiveCount) {
      final localIndex = index - _subscriptionLiveCount;
      if (localIndex < 0 || localIndex >= localLives.length) return false;
      final removed = localLives.removeAt(localIndex);
      if (activeLiveKey == liveKeyOf(removed)) {
        activeLiveKey = lives.isNotEmpty ? liveKeyOf(lives.first) : null;
        await store.setActiveLiveKey(activeLiveKey);
      }
      await store.saveLocalLives(localLives);
      notifyListeners();
      return true;
    }
    final key = liveKeyOf(list[index]);
    final removed = await _editRawLives((rawLives) {
      for (var i = rawLives.length - 1; i >= 0; i--) {
        if (rawLiveKeyOf(rawLives[i], i) == key) rawLives.removeAt(i);
      }
    }, markDeleted: {key});
    if (removed) return true;
    final profile = activeLiveProfile;
    if (profile == null) return false;
    return _removeLiveByTombstone(profile, key);
  }

  /// 新增一条本地直播线路（已复制到应用数据目录）。
  Future<void> addLocalLive(LiveBean bean, {bool activate = true}) async {
    localLives = [
      ...localLives.where((e) => liveKeyOf(e) != liveKeyOf(bean)),
      bean,
    ];
    await store.saveLocalLives(localLives);
    if (activate) {
      activeLiveKey = liveKeyOf(bean);
      await store.setActiveLiveKey(activeLiveKey);
    }
    notifyListeners();
  }

  /// 手机协助等入口提交的本地直播源：同名按替换处理，避免出现两条同名线路。
  ///
  /// 只动本地列表，不改写订阅原文；是否替换由调用方在电视本机确认。
  Future<void> upsertLocalLive(LiveBean bean, {bool activate = true}) async {
    localLives = [
      ...localLives.where(
        (e) => e.name != bean.name && liveKeyOf(e) != liveKeyOf(bean),
      ),
      bean,
    ];
    await store.saveLocalLives(localLives);
    if (activate) {
      activeLiveKey = liveKeyOf(bean);
      await store.setActiveLiveKey(activeLiveKey);
    }
    notifyListeners();
  }

  /// 非标准订阅（无法改写原文）也能删直播：只记墓碑并从可见配置里过滤。
  Future<bool> _removeLiveByTombstone(ConfigProfile profile, String key) async {
    final SiteConfig parsed;
    try {
      parsed = ConfigParser.parse(
        profile.rawJson,
        baseUrl: profile.resolveBaseUrl,
        jarReady: jarReady,
      ).config;
    } catch (_) {
      return false;
    }
    if (!parsed.lives.any((live) => liveKeyOf(live) == key)) return false;
    return _commitLiveConfig(
      profile,
      rawJson: profile.rawJson,
      config: parsed,
      markDeleted: {key},
    );
  }

  /// 在当前配置的 rawJson 里改 `lives`，重新解析后落盘。
  ///
  /// 只有 JSON 订阅能这样改；解析失败或没有 `lives` / `live` 数组时返回 false。
  /// 两个字段名都要认：有的订阅只写 `live`，[addLivesToProfile] 也是同一套判断，
  /// 否则会出现「加得进去、却删不掉 / 改不了」的割裂。
  Future<bool> _editRawLives(
    void Function(List<dynamic> rawLives) mutate, {
    Set<String> markDeleted = const {},
    Set<String> markRestored = const {},
    Set<String> markAdded = const {},
    Set<String> removeAdded = const {},
  }) async {
    final profile = activeLiveProfile;
    if (profile == null) return false;
    final Map<String, dynamic> root;
    try {
      final decoded = parseJsonLenient(profile.rawJson);
      if (decoded is! Map) return false;
      root = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return false;
    }
    final field = root['lives'] is List
        ? 'lives'
        : (root['live'] is List ? 'live' : 'lives');
    final rawLives = root[field];
    if (rawLives is! List) return false;

    mutate(rawLives);
    final rawJson = const JsonEncoder.withIndent('  ').convert(root);
    final parsed = ConfigParser.parse(
      rawJson,
      baseUrl: profile.resolveBaseUrl,
      jarReady: jarReady,
    ).config;
    return _commitLiveConfig(
      profile,
      rawJson: rawJson,
      config: parsed,
      markDeleted: markDeleted,
      markRestored: markRestored,
      markAdded: markAdded,
      removeAdded: removeAdded,
    );
  }

  /// 统一提交直播档案变更，确保删除墓碑和本地线路标记不会在重建档案时丢失。
  Future<bool> _commitLiveConfig(
    ConfigProfile profile, {
    required String rawJson,
    required SiteConfig config,
    Set<String> markDeleted = const {},
    Set<String> markRestored = const {},
    Set<String> markAdded = const {},
    Set<String> removeAdded = const {},
  }) async {
    final deletedLiveKeys = <String>{...profile.deletedLiveKeys, ...markDeleted}
      ..removeAll(markRestored);
    final addedLiveKeys = <String>{...profile.addedLiveKeys}
      ..removeAll(markDeleted)
      ..removeAll(removeAdded)
      ..addAll(markAdded);
    final effective = _withoutDeletedLives(config, deletedLiveKeys.toList());
    profiles = [
      for (final p in profiles)
        if (p.id == profile.id)
          p.copyWith(
            rawJson: rawJson,
            report: profile.report,
            liveCount: effective.lives.length,
            deletedLiveKeys: deletedLiveKeys.toList(),
            addedLiveKeys: addedLiveKeys.toList(),
          )
        else
          p,
    ];
    if (profile.id == activeLiveProfileId) {
      liveConfig = effective;
      final remaining = lives;
      if (remaining.isEmpty) {
        activeLiveKey = null;
      } else if (!remaining.any((b) => liveKeyOf(b) == activeLiveKey)) {
        activeLiveKey = liveKeyOf(remaining.first);
      }
      await store.setActiveLiveKey(activeLiveKey);
    }
    if (profile.id == activeProfileId) {
      _setConfig(effective);
    }
    await _persistProfiles();
    notifyListeners();
    return true;
  }

  ImportReport get activeReport => activeProfile?.report ?? ImportReport.empty;

  /// 安装 / 删除 JVM 运行时后刷新可用性（触发界面重算）。
  Future<void> refreshJarReady() async {
    final ready = await JvmRuntime.jarSpiderReady();
    if (ready == jarReady) return;
    jarReady = ready;
    _syncGlobalJar();
    await _refreshReports();
    notifyListeners();
  }

  /// 体检单个源：真实调用主页并分类，失败只记录原因，不向界面抛错。
  Future<SourceHealth> probeSite(SourceBean site) async {
    if (!isSiteUsable(site)) {
      return SourceHealth(
        key: site.key,
        name: site.displayName,
        status: 'error',
        message: site.unsupportedReason.isEmpty
            ? '该源当前不可用'
            : site.unsupportedReason,
      );
    }
    try {
      final stopwatch = Stopwatch()..start();
      final result = await sourceService
          .home(site)
          .timeout(Duration(seconds: site.timeout + 25));
      stopwatch.stop();
      // 体检成功即自愈：清掉该源的连续失败与冷却，下一次聚合搜索会重新纳入。
      searchService.markSiteHealthy(site);
      return SourceHealth.fromHome(
        site,
        result,
      ).withElapsed(stopwatch.elapsedMilliseconds);
    } on TimeoutException {
      searchService.markSiteFailed(site, '主页请求超时');
      return SourceHealth.failure(site, '主页请求超时（${site.timeout + 25} 秒）');
    } catch (e) {
      searchService.markSiteFailed(site, e);
      // 体验话术：告诉用户「为什么失败 + 下一步做什么」，原文仍在日志里。
      final failure = classifySpiderFailure(
        e,
        runtimeInstalled: await runtimeStatusFor(site),
      );
      return SourceHealth.failure(site, failure.message);
    }
  }

  /// 该源依赖的运行时是否已安装；与源无关时返回 null。
  ///
  /// 用于区分「真的没装」与「装了但损坏」：两者都报“缺少运行时”，
  /// 但提示语应该不同（去安装 vs 去重装）。
  Future<bool?> runtimeStatusFor(SourceBean site) async {
    if (site.isPySpider) return PyRuntime.instance.installed();
    if (site.isJarSpider) return JvmRuntime.instance.installed();
    return null;
  }

  void _scheduleSourceHealthSave() {
    _sourceHealthSaveTimer?.cancel();
    _sourceHealthSaveTimer = Timer(const Duration(milliseconds: 800), () {
      unawaited(
        store.setSourceHealthJson(searchService.breaker.exportJsonString()),
      );
    });
  }

  /// 仍在冷却中的源（设置页「源健康」展示）。
  List<({SourceBean site, SourceCircuitRecord record})> get coolingSources {
    final out = <({SourceBean site, SourceCircuitRecord record})>[];
    final now = DateTime.now();
    for (final site in config?.sites ?? const <SourceBean>[]) {
      final key = SearchService.healthKeyOf(site);
      final record = searchService.breaker.recordOf(key);
      if (record == null || !now.isBefore(record.cooldownUntil)) continue;
      out.add((site: site, record: record));
    }
    out.sort(
      (a, b) => a.record.cooldownUntil.compareTo(b.record.cooldownUntil),
    );
    return out;
  }

  /// 手动重置某个源（不传 key 时清空全部）的健康度。
  Future<void> resetSourceHealth([String? healthKey]) async {
    searchService.breaker.reset(healthKey);
    await store.setSourceHealthJson(searchService.breaker.exportJsonString());
    notifyListeners();
  }

  Future<void> resetSourceHealthOf(SourceBean site) =>
      resetSourceHealth(SearchService.healthKeyOf(site));

  /// 批量源审计：并发 4 个 `probeSite`，结果按站点顺序流式回填。
  ///
  /// 与单源「体检」共用同一条调用链，所以成功 / 失败也会同步到健康度。
  bool auditingSources = false;
  int auditDone = 0;
  int auditTotal = 0;
  List<SourceHealth> auditResults = const [];

  Future<void> auditSources() async {
    if (auditingSources) return;
    final sites = usableSites;
    if (sites.isEmpty) return;
    auditingSources = true;
    auditDone = 0;
    auditTotal = sites.length;
    auditResults = const [];
    notifyListeners();
    final results = List<SourceHealth?>.filled(sites.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= sites.length) return;
        results[index] = await probeSite(sites[index]);
        auditDone++;
        auditResults = [for (final item in results) ?item];
        notifyListeners();
      }
    }

    await Future.wait([
      for (var i = 0; i < 4 && i < sites.length; i++) worker(),
    ]);
    auditResults = [for (final item in results) ?item];
    auditingSources = false;
    notifyListeners();
  }

  String auditReportText() {
    final buffer = StringBuffer()
      ..writeln('MisaTV 源审计')
      ..writeln(DateTime.now().toIso8601String())
      ..writeln('共 ${auditResults.length} 个源');
    for (final health in auditResults) {
      buffer.writeln(
        '${health.ok ? 'OK' : 'FAIL'}\t${health.name}\t${health.statusLabel}\t'
        '${health.elapsedMs}ms\t${health.message}',
      );
    }
    return buffer.toString();
  }

  /// JVM 安装状态变化后重算各配置的导入诊断（JAR 源不再固定降级）。
  Future<void> _refreshReports() async {
    final updated = <ConfigProfile>[];
    for (final p in profiles) {
      if (p.rawJson.trim().isEmpty) {
        updated.add(p);
        continue;
      }
      try {
        final parsed = ConfigParser.parse(
          p.rawJson,
          baseUrl: p.resolveBaseUrl,
          jarReady: jarReady,
        );
        updated.add(p.copyWith(report: parsed.report));
      } catch (_) {
        updated.add(p);
      }
    }
    profiles = updated;
    await _persistProfiles();
  }

  void _syncGlobalJar() {
    final jar = config?.spider ?? '';
    sourceService.setGlobalJar(jar);
  }

  /// 清理不再被任何配置引用的 JAR 缓存（删除站点 / 订阅时同步回收）。
  ///
  /// 任何一个配置解析失败就放弃本次清理，避免把还在用的 JAR 误删。
  Future<void> _purgeUnusedJars() async {
    final keep = <String>{};
    for (final p in profiles) {
      if (p.rawJson.trim().isEmpty) continue;
      try {
        final parsed = ConfigParser.parse(
          p.rawJson,
          baseUrl: p.resolveBaseUrl,
          jarReady: jarReady,
        );
        keep.addAll(sourceService.jar.jarKeysOf(parsed.config));
      } catch (_) {
        return;
      }
    }
    await sourceService.jar.purgeJarCaches(keep);
  }

  /// [playerWindow] = 独立播放器子窗口：只加载播放必需的偏好与配置，
  /// 不探测网盘登录态、不改档案、不清理 JAR 缓存，避免和主窗口互相干扰。
  Future<void> init({bool playerWindow = false}) async {
    profiles = store.loadProfiles();
    profileHistory = store.loadProfileHistory();
    // 源健康度跨启动保留：失效源在冷却期内直接跳过，重启后不用再打一遍。
    searchService.breaker.importJsonString(store.sourceHealthJson);
    searchService.onHealthChanged = _scheduleSourceHealthSave;
    activeProfileId = store.activeProfileId;
    activeSiteKey = store.activeSiteKey;
    activeLiveProfileId = store.activeLiveProfileId;
    activeLiveKey = store.activeLiveKey;
    themeMode = switch (store.themeMode) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    accentIndex = store.accentIndex.clamp(0, accentPalette.length - 1);
    navBarSize = store.navBarSize.clamp(0, 3);
    navBarPosition = store.navBarPosition;
    navBarAutoHide = store.navBarAutoHide;
    homeColumns = store.homeColumns <= 0 ? 0 : store.homeColumns.clamp(4, 8);
    homeBrowseMode = store.homeBrowseMode == 1 ? 1 : 0;
    liveLayoutMode = store.liveLayoutMode == 1 ? 1 : 0;
    liveFavorites = store.loadLiveFavorites().toSet();
    showMovieQuotes = store.showMovieQuotes;
    rememberedWindowSize = store.loadWindowSize();
    eulaAccepted = store.eulaAccepted;
    // 01C-3：显式创建/读取默认成员（幂等）；启动不切换已有活动成员。
    // 独立播放器窗口作为子窗口：个人数据写入进入待处理队列，不覆盖共享偏好。
    viewerRuntime = await ViewerMemberRuntime.bootstrap(
      store,
      secondaryWindow: playerWindow,
    );
    activeViewerId = viewerRuntime!.activeViewerId;
    favorites = store.loadFavorites()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    history = store.loadHistory()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    historyTombstones = store.loadHistoryTombstones();
    searchHistory = store.loadSearchHistory();
    playerSettings = store.loadPlayerSettings();
    sourceService.js.setWorkerCount(playerSettings.jsWorkerPool ? 3 : 1);
    sourceService.jar.setKeepHostsWarm(playerSettings.keepSpiderHosts);
    sourceService.jar.setServePoolSize(playerSettings.spiderPoolSize);
    proxy = ProxyConfig.fromJsonString(store.proxyJson);
    await _applyEffectiveProxy();
    skipSegments = store.loadSkipSegments();
    subtitleChoices = store.loadSubtitleChoices();
    driveAccounts = store.loadDriveAccounts();
    if (!playerWindow) xunleiCloudService.load();
    davService.load();
    syncSettings = store.loadSyncSettings();
    _flowReceiveWanted = store.flowReceiveEnabled;
    mediaServers.load();
    localMedia.load();
    videoDownloads.loadIfNeeded();
    if (syncSettings.lanToken.trim().isEmpty) {
      syncSettings = syncSettings.copyWith(lanToken: newSyncPairingToken());
      unawaited(store.saveSyncSettings(syncSettings));
    }
    // 设备流转的稳定标识：旧档案没有，首次加载时生成并落盘。
    if (syncSettings.deviceId.trim().isEmpty) {
      syncSettings = syncSettings.ensureDeviceId();
      unawaited(store.saveSyncSettings(syncSettings));
    }
    localLives = store.loadLocalLives();
    assrtToken = store.assrtToken;
    customSubtitleApis = store.customSubtitleApis;
    liveUaPolicy = LiveUaPolicy.fromJsonString(store.liveUaPolicyJson);
    LiveUaPolicy.current = liveUaPolicy;
    danmakuSettings = DanmakuSettings.fromJsonString(store.danmakuSettingsJson);
    contentFilter = ContentFilterSettings.fromJsonString(
      store.contentFilterJson,
    );
    kazumiRules = store
        .loadKazumiRules()
        .map(KazumiRule.fromJson)
        .where((rule) => rule.valid)
        .toList();
    // 清理旧版本遗留的搜索耗时档案（该功能已移除）。
    unawaited(store.dropLegacySourceSpeed());
    _syncDriveTokens();
    if (!playerWindow) {
      // 启动时探测已保存的网盘登录态（吸收新 __puus / 识别访客 Cookie），不阻塞首屏。
      // 115 与哔哩只做「有凭据才探」：没有凭据时 _refreshDriveSession 会直接返回。
      unawaited(_refreshDriveSession('quark'));
      unawaited(_refreshDriveSession('uc'));
      unawaited(_refreshDriveSession('baidu'));
      unawaited(_refreshDriveSession('115'));
      unawaited(_refreshDriveSession('bili'));
    }
    final active = activeProfile;
    // 老版本把纯直播订阅当成点播档案：启动时把点播切回第一个真正含站点的档案。
    if (active != null && active.isLiveOnly && activeLiveProfileId == null) {
      activeLiveProfileId = active.id;
    }
    if (active == null || active.isLiveOnly) {
      final vod = vodProfiles;
      activeProfileId = vod.isNotEmpty ? vod.first.id : null;
    }
    if (activeLiveProfileId == null) {
      final preferred = activeProfile;
      if (preferred != null && preferred.liveCount > 0) {
        activeLiveProfileId = preferred.id;
      } else if (liveProfiles.isNotEmpty) {
        activeLiveProfileId = liveProfiles.first.id;
      }
    } else if (!profiles.any(
      (p) => p.id == activeLiveProfileId && p.liveCount > 0,
    )) {
      activeLiveProfileId = liveProfiles.isNotEmpty
          ? liveProfiles.first.id
          : null;
    }
    jarReady = await JvmRuntime.jarSpiderReady();
    if (!playerWindow &&
        jarReady &&
        profiles.any(
          (p) => p.report.items.any((i) => i.reason == 'UNSUPPORTED_JAR'),
        )) {
      await _refreshReports();
    }
    _loadActiveConfig();
    _loadActiveLiveConfig();
    _syncGlobalJar();
    if (!playerWindow) {
      await store.setActiveProfileId(activeProfileId);
      await store.setActiveLiveProfileId(activeLiveProfileId);
      await _purgeUnusedJars();
    }
    ready = true;
    if (const bool.fromEnvironment('MISA_NOTIFY_SMOKE')) {
      // 原生通知端到端自检：只在显式 --dart-define 下执行，不影响正常启动。
      unawaited(() async {
        await Future<void>.delayed(const Duration(seconds: 3));
        final shown = await SystemNotificationBridge.show(
          id: 'smoke',
          title: 'MisaTV 通知自检',
          body: '合成测试通知（不会跳转）',
        );
        AppLog.i('notify', '原生通知自检 shown=$shown');
      }());
    }
    notifyListeners();
    AppLog.i(
      'state',
      '初始化完成 档案=${profiles.length} 源=${config?.sites.length ?? 0} '
          '直播订阅=${activeLiveProfile?.name ?? '-'} 直播线路=${lives.length} '
          '收藏=${favorites.length} 历史=${history.length} jarReady=$jarReady',
    );
  }

  /// 创建一个成员：不复制默认成员数据，不自动授权。
  Future<ViewerMemberRecord?> createViewerMember({
    required String id,
    required String displayName,
    ViewerKind kind = ViewerKind.standard,
    String avatarAssetKey = 'avatar_builtin_default',
    int maxRating = 18,
    bool allowDownloads = true,
    bool allowSearch = true,
  }) async {
    final runtime = viewerRuntime;
    if (runtime == null) return null;
    return runtime.createMember(
      id: id,
      displayName: displayName,
      kind: kind,
      avatarAssetKey: avatarAssetKey,
      maxRating: maxRating,
      allowDownloads: allowDownloads,
      allowSearch: allowSearch,
    );
  }

  List<ViewerMemberRecord> get viewerMembers =>
      viewerRuntime?.members ?? const <ViewerMemberRecord>[];

  static const FamilyLimits _deviceFamilyLimits = (
    maxRating: 18,
    allowSearch: true,
    allowDownloads: true,
  );

  FamilyMember? get _activeFamilyMember {
    final record = activeViewerMember;
    if (record == null) return null;
    return (
      id: record.id.value,
      name: record.displayName,
      avatarKey: record.avatarAssetKey,
      child: record.kind == ViewerKind.child,
      isDefault: record.isDefault,
      maxRating: record.maxRating,
      allowSearch: record.allowSearch,
      allowDownloads: record.allowDownloads,
    );
  }

  /// 当前档案是否受到比“默认全开”更严的限制。
  bool get familyRestrictedActive {
    final member = _activeFamilyMember;
    if (member == null) return false;
    return member.child ||
        member.maxRating < familyRatingMax ||
        !member.allowSearch ||
        !member.allowDownloads;
  }

  /// 内容入口统一判定：先过内容过滤，再过档案分级/搜索/下载限制。
  ///
  /// 目前主工程没有可信年龄分级来源，受限档案按“未知分级不可见”处理；
  /// 默认成人档案（18/允许搜索/允许下载）保持原有完整列表。
  bool familyAllowsFavorite(FavoriteItem item) => familyAllowsVod(
    VodItem(
      id: item.vodId,
      name: item.name,
      pic: item.pic,
      remarks: item.remarks,
      year: item.year,
      type: item.type,
      sourceKey: item.sourceKey,
      sourceName: item.sourceName,
    ),
    surface: 'favorite',
  );

  bool familyAllowsHistory(HistoryItem item) => familyAllowsVod(
    VodItem(
      id: item.vodId,
      name: item.name,
      pic: item.pic,
      remarks: item.remarks,
      sourceKey: item.sourceKey,
      sourceName: item.sourceName,
    ),
    surface: 'history',
  );

  /// 儿童明确许可：由家长验证后按“档案+订阅+稳定作品”三元组放宽未知分级。
  /// 与 C 的页面共用同一存储键与格式。
  static const String kFamilyAllowanceStoreKey =
      'kniephos.family.allowances.v1';
  String? _allowanceRawCache;
  FamilyAllowanceBook _allowanceBookCache = FamilyAllowanceBook.empty();

  FamilyAllowanceBook get familyAllowances {
    final raw = store.readRawMeta(kFamilyAllowanceStoreKey);
    if (raw == _allowanceRawCache) return _allowanceBookCache;
    _allowanceRawCache = raw;
    if (raw == null || raw.trim().isEmpty) {
      _allowanceBookCache = FamilyAllowanceBook.empty();
      return _allowanceBookCache;
    }
    try {
      _allowanceBookCache =
          FamilyAllowanceBook.tryFromJson(jsonDecode(raw)) ??
          FamilyAllowanceBook.empty();
    } catch (_) {
      _allowanceBookCache = FamilyAllowanceBook.empty();
    }
    return _allowanceBookCache;
  }

  /// 稳定作品标识（许可、通知、统计共用；不含链接）。
  static String workKeyForVod(VodItem item) => '${item.sourceKey}|${item.id}';

  /// 许可写入/撤回后刷新可见性与搜索建议缓存。
  void refreshFamilyVisibility() {
    _allowanceRawCache = null;
    notifyListeners();
  }

  bool familyAllowsVod(VodItem item, {required String surface}) {
    final member = _activeFamilyMember;
    if (member == null) return true;
    if (!familyRestrictedActive) {
      return !contentFilter.blocksVod(item);
    }
    final blocked = contentFilter.blocksVod(item);
    final approved = familyAllowances.allows(
      memberId: member.id,
      profileId: activeProfileId ?? '',
      workId: workKeyForVod(item),
    );
    final verdict = familyContentVerdict(
      member: member,
      device: _deviceFamilyLimits,
      surface: surface,
      blockedByFilter: blocked,
      rating: null,
      guardianApproved: approved,
    );
    return verdict == FamilyContentVerdict.allowed ||
        verdict == FamilyContentVerdict.guardianApproved;
  }

  /// 媒体库/服务器播放入口的范围授权；C 页面的成员可见性在打开前也会筛选。
  ///
  /// 拒绝伪造的空范围、未知服务器和未绑定服务器用户；本地媒体库要求至少
  /// 有一个已授权目录。真实目录/服务器条目的细粒度校验由 C 的适配器回填。
  bool allowsPersistentScope({
    required String scopeKind,
    required String mediaScopeId,
    required String workId,
    required String resourceRef,
  }) {
    if (resourceRef.trim().isEmpty || mediaScopeId.trim().isEmpty) {
      return false;
    }
    if (scopeKind == 'mediaLibrary') {
      return localMedia.dirs.isNotEmpty;
    }
    if (scopeKind == 'mediaServer') {
      return mediaServers.servers.any(
        (server) =>
            server.id == mediaScopeId && server.userId.trim().isNotEmpty,
      );
    }
    return false;
  }

  /// 当前档案可见的收藏（普通、沉浸、TV 计数与列表共用同一判定）。
  List<FavoriteItem> get visibleFavorites =>
      favorites.where(familyAllowsFavorite).toList(growable: false);

  /// 当前档案可见的历史。
  List<HistoryItem> get visibleHistory =>
      history.where(familyAllowsHistory).toList(growable: false);

  /// 当前档案可见的收藏更新数（受限内容不计数）。
  int get visibleFavoriteUpdateCount =>
      visibleFavorites.where((f) => f.hasUpdate).length;

  ViewerMemberRecord? get activeViewerMember =>
      viewerRuntime?.memberById(activeViewerId);

  Future<bool> updateViewerMember(ViewerMemberRecord record) async {
    final runtime = viewerRuntime;
    if (runtime == null) return false;
    final ok = await runtime.updateMember(record);
    if (ok) notifyListeners();
    return ok;
  }

  /// 切换活动成员：页面与个人数据读写跟随当前成员（不触碰设备级订阅/凭据）。
  Future<bool> switchViewerMember(ViewerId id) async {
    final runtime = viewerRuntime;
    if (runtime == null) return false;
    final ok = await runtime.switchActiveMember(id);
    if (!ok) return false;
    // 切档立即让所有进行中的收藏/追更检查失效，切回原档案也不复活旧结果。
    _favoriteCheckGen++;
    favoriteChecking = false;
    activeViewerId = id;
    await reloadUserDataFromStore();
    return true;
  }

  /// 成员同步包导入入口（设置/同步适配层调用）：按成员归属校验后落盘。
  Future<BundleImportOutcome?> importViewerSyncBundle({
    required ViewerSyncBundle bundle,
    required ViewerId localViewerId,
    required bool pairedExplicitly,
    ViewerPairingRegistry? pairings,
    String? localDeviceId,
    String? remoteDeviceId,
    BundleImportChannel channel = BundleImportChannel.localRestore,
  }) async {
    final runtime = viewerRuntime;
    if (runtime == null) return null;
    final outcome = await runtime.importSyncBundle(
      bundle: bundle,
      localViewerId: localViewerId,
      pairedExplicitly: pairedExplicitly,
      pairings: pairings,
      localDeviceId: localDeviceId,
      remoteDeviceId: remoteDeviceId,
      channel: channel,
    );
    if (outcome.applied) {
      await reloadUserDataFromStore();
    }
    return outcome;
  }

  /// 主窗口处理子窗口待确认事件/个人数据队列（串行、幂等、确认后清除）。
  Future<void> syncChildViewerEvents() async {
    final runtime = viewerRuntime;
    if (runtime == null || runtime.secondaryWindow) return;
    final outcome = await runtime.processPending();
    if (outcome.personalApplied > 0 ||
        outcome.accepted > 0 ||
        outcome.ignored > 0) {
      await reloadUserDataFromStore();
    }
  }

  /// 主窗口收到子窗口 sync/closed 通知后的统一入口：先落盘子窗口队列再重载。
  Future<void> handleChildWindowSync() async {
    await syncChildViewerEvents();
    await reloadUserDataFromStore();
  }

  /// 独立播放器窗口关闭前：请求主窗口确认，有限等待队列清空。
  Future<void> flushSecondaryViewerEvents({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final runtime = viewerRuntime;
    if (runtime == null || !runtime.secondaryWindow) return;
    try {
      await runtime.notifyMain?.call();
    } catch (_) {}
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      await runtime.reloadRuntime();
      if (runtime.personalQueue.isEmpty &&
          runtime.storage.pendingQueue.isEmpty) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 独立播放器窗口关闭后，把另一个引擎写回的历史与设置重新读进主窗口。
  ///
  /// 两个窗口是不同 Flutter 引擎、不同 isolate，不能共享内存对象；子窗口
  /// 写 shared_preferences 后主窗口必须 reload 才能看到最新进度。
  Future<void> reloadUserDataFromStore() async {
    await store.reload();
    videoDownloads.mergeFromStore();
    favorites = store.loadFavorites()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    history = store.loadHistory()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    historyTombstones = store.loadHistoryTombstones();
    searchHistory = store.loadSearchHistory();
    playerSettings = store.loadPlayerSettings();
    sourceService.js.setWorkerCount(playerSettings.jsWorkerPool ? 3 : 1);
    sourceService.jar.setKeepHostsWarm(playerSettings.keepSpiderHosts);
    sourceService.jar.setServePoolSize(playerSettings.spiderPoolSize);
    skipSegments = store.loadSkipSegments();
    subtitleChoices = store.loadSubtitleChoices();
    driveAccounts = store.loadDriveAccounts();
    _syncDriveTokens();
    assrtToken = store.assrtToken;
    customSubtitleApis = store.customSubtitleApis;
    liveUaPolicy = LiveUaPolicy.fromJsonString(store.liveUaPolicyJson);
    LiveUaPolicy.current = liveUaPolicy;
    danmakuSettings = DanmakuSettings.fromJsonString(store.danmakuSettingsJson);
    contentFilter = ContentFilterSettings.fromJsonString(
      store.contentFilterJson,
    );
    notifyListeners();
  }

  void _loadActiveConfig() {
    // 换档案 / 恢复备份后，旧订阅的同关键词结果不能继续命中。
    searchService.clearCache();
    final profile = activeProfile;
    if (profile == null) {
      _setConfig(null);
      activeSiteKey = null;
      _syncGlobalJar();
      return;
    }
    try {
      final parsed = ConfigParser.parse(
        profile.rawJson,
        baseUrl: profile.resolveBaseUrl,
        jarReady: jarReady,
      );
      final effective = _withoutDeletedSites(
        parsed.config,
        profile.deletedSiteKeys,
      );
      _setConfig(effective);
      final current = activeSiteKey;
      final valid = config?.sites.any((s) => s.key == current) ?? false;
      if (!valid) {
        activeSiteKey = fallbackSite?.key;
      }
    } catch (_) {
      _setConfig(null);
      activeSiteKey = null;
    }
    // 全局 spider jar 必须跟着当前档案一起换：切换到另一份订阅后仍用旧 jar，
    // 站点类（如 DoubanAmns / DoubanGuard）会 ClassNotFoundException，
    // 表现就是「快速切换订阅后必须重启才能打开」。
    _syncGlobalJar();
    // 把猫源配置中心里已登录、而 App 还没有的网盘凭据补进来（→ SpiderEnv → jar 源）。
    unawaited(syncCatCookiesOnStart());
  }

  /// 导入 / 更新 Kazumi 规则（同名同 key 覆盖），并立即合并到源列表。
  ///
  /// 返回本次新增的条目数（更新已有规则不算新增）。
  Future<int> importKazumiRules(List<KazumiRule> incoming) async {
    if (incoming.isEmpty) return 0;
    final map = {for (final rule in kazumiRules) rule.key: rule};
    final before = map.length;
    for (final rule in incoming) {
      if (rule.valid) map[rule.key] = rule;
    }
    kazumiRules = map.values.toList();
    _kazumiRev++;
    await store.saveKazumiRules([for (final rule in kazumiRules) rule.raw]);
    final current = activeSiteKey;
    if (current == null ||
        !(config?.sites.any((site) => site.key == current) ?? false)) {
      activeSiteKey = fallbackSite?.key;
      await store.setActiveSiteKey(activeSiteKey);
    }
    notifyListeners();
    return kazumiRules.length - before;
  }

  /// 删除一条 Kazumi 规则；若正在使用该源则切回可用源。
  Future<void> removeKazumiRule(String key) async {
    final next = kazumiRules.where((rule) => rule.key != key).toList();
    if (next.length == kazumiRules.length) return;
    kazumiRules = next;
    _kazumiRev++;
    await store.saveKazumiRules([for (final rule in kazumiRules) rule.raw]);
    final current = activeSiteKey;
    if (current != null &&
        !(config?.sites.any((site) => site.key == current) ?? false)) {
      activeSiteKey = fallbackSite?.key;
      await store.setActiveSiteKey(activeSiteKey);
    }
    notifyListeners();
  }

  /// 去掉用户已删除的源（兼容非严格 JSON 订阅：ConfigParser 能解析即可）。
  static SiteConfig _withoutDeletedSites(
    SiteConfig config,
    List<String> deletedKeys,
  ) {
    if (deletedKeys.isEmpty || config.sites.isEmpty) return config;
    final keep = [
      for (final site in config.sites)
        if (!deletedKeys.contains(site.key)) site,
    ];
    if (keep.length == config.sites.length) return config;
    return SiteConfig(
      sites: keep,
      parses: config.parses,
      lives: config.lives,
      flags: config.flags,
      spider: config.spider,
      jarCache: config.jarCache,
      danmaku: config.danmaku,
      wallpaper: config.wallpaper,
      hosts: config.hosts,
      rules: config.rules,
      doh: config.doh,
      ads: config.ads,
      proxy: config.proxy,
      headers: config.headers,
    );
  }

  /// 去掉用户已删除的直播线路（档案里的 tombstone 随备份持久化）。
  static SiteConfig _withoutDeletedLives(
    SiteConfig config,
    List<String> deletedKeys,
  ) {
    if (deletedKeys.isEmpty || config.lives.isEmpty) return config;
    final deleted = deletedKeys.toSet();
    final keep = [
      for (final live in config.lives)
        if (!deleted.contains('${live.name}|${live.url}')) live,
    ];
    if (keep.length == config.lives.length) return config;
    return SiteConfig(
      sites: config.sites,
      parses: config.parses,
      lives: keep,
      flags: config.flags,
      spider: config.spider,
      jarCache: config.jarCache,
      danmaku: config.danmaku,
      wallpaper: config.wallpaper,
      hosts: config.hosts,
      rules: config.rules,
      doh: config.doh,
      ads: config.ads,
      proxy: config.proxy,
      headers: config.headers,
    );
  }

  /// 解析当前直播订阅（与点播档案完全独立）；本地直播线路追加在最后。
  void _loadActiveLiveConfig() {
    final profile = activeLiveProfile;
    liveConfig = null;
    if (profile != null) {
      try {
        liveConfig = _withoutDeletedLives(
          ConfigParser.parse(
            profile.rawJson,
            baseUrl: profile.resolveBaseUrl,
            jarReady: jarReady,
          ).config,
          profile.deletedLiveKeys,
        );
      } catch (_) {
        liveConfig = null;
      }
    }
    final availableLives = lives;
    if (availableLives.isEmpty) {
      activeLiveKey = null;
    } else if (!availableLives.any((b) => liveKeyOf(b) == activeLiveKey)) {
      activeLiveKey = liveKeyOf(availableLives.first);
    }
  }

  bool isFavoriteSite(String key) =>
      activeProfileId != null &&
      store.siteFavorites(activeProfileId!).contains(key);

  Future<void> toggleFavoriteSite(String profileId, String key) async {
    final keys = store.siteFavorites(profileId).toSet();
    if (!keys.remove(key)) keys.add(key);
    await store.saveSiteFavorites(profileId, keys.toList());
    notifyListeners();
  }

  // 只在打开收藏夹时解析有收藏的订阅，不请求尚未加载的子仓。
  Iterable<({ConfigProfile profile, SourceBean site})> favoriteSites() sync* {
    for (final profile in vodProfiles) {
      final keys = store.siteFavorites(profile.id).toSet();
      if (keys.isEmpty || profile.isLazy) continue;
      SiteConfig? source;
      try {
        source = profile.id == activeProfileId
            ? config
            : ConfigParser.parse(
                profile.rawJson,
                baseUrl: profile.resolveBaseUrl,
                jarReady: jarReady,
              ).config;
      } catch (_) {
        continue;
      }
      for (final site in source?.sites ?? const <SourceBean>[]) {
        if (keys.contains(site.key) &&
            !profile.deletedSiteKeys.contains(site.key)) {
          yield (profile: profile, site: site);
        }
      }
    }
  }

  Future<void> setActiveSite(String key) async {
    activeSiteKey = key;
    await store.setActiveSiteKey(key);
    notifyListeners();
  }

  Future<ImportOutcome> importFromUrl(String url, {String? name}) async {
    final payload = await _loadImportUrl(url, name: name);
    return _importText(
      payload.text,
      url: payload.url,
      baseUrl: payload.baseUrl,
      name: payload.name,
      nameIsCustom: payload.nameIsCustom,
    );
  }

  /// 导入前预览：拉取 / 解析订阅并与当前点播档案比较，不落盘。
  Future<ImportPreview> previewImportFromUrl(String url, {String? name}) async {
    final payload = await _loadImportUrl(url, name: name);
    return _buildImportPreview(
      payload.text,
      url: payload.url,
      baseUrl: payload.baseUrl,
      name: payload.name,
      nameIsCustom: payload.nameIsCustom,
    );
  }

  Future<ImportPreview> previewImportText(String text, {String? name}) async {
    if (text.trim().isEmpty) throw AppException('请粘贴配置 JSON');
    return _buildImportPreview(
      text,
      url: '',
      baseUrl: '',
      name: name,
      nameIsCustom: (name ?? '').trim().isNotEmpty,
    );
  }

  /// 确认预览后真正落盘（沿用预览阶段已经拉到的原文，避免二次请求）。
  Future<ImportOutcome> commitImportPreview(ImportPreview preview) {
    return _importText(
      preview.text,
      url: preview.url,
      baseUrl: preview.baseUrl,
      name: preview.name,
      nameIsCustom: preview.nameIsCustom,
    );
  }

  /// 供单测使用：暴露私有的 .js.md5 识别逻辑。
  @visibleForTesting
  static String? catJsMd5TargetForTest(String url) => _catJsMd5Target(url);

  /// 把 `xxx.js.md5` 识别成猫源脚本地址；不是这类地址时返回 null。
  ///
  /// CatVod 生态里 `xxx.js.md5` 是一个**校验摘要文件**（内容是 32 位十六进制
  /// md5），真正的蜘蛛脚本在同目录的 `xxx.js`。实测：
  ///   `https://9280.kstore.vip/cat/index.js.md5` → 32 字节 hex
  ///   `https://9280.kstore.vip/cat/index.js`     → 6.6 MB 脚本，
  ///   且它的 md5 与摘要文件完全一致。
  ///
  /// 除了 `.js.md5`，也兼容 `.js.md5?x=1` 这种带查询串的写法。
  static String? _catJsMd5Target(String url) => catVodScriptUrl(url);

  Future<
    ({String text, String url, String baseUrl, String name, bool nameIsCustom})
  >
  _loadImportUrl(String url, {String? name}) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) throw AppException('请输入订阅地址');
    final custom = (name ?? '').trim().isNotEmpty;
    // CatVodOpen 的 `.js.md5` 是 Node.js 服务包，不是 QuickJS 蜘蛛。
    // 必须先把 bundle 启动起来读取它生成的完整 `/config`，再导入各站点；
    // 旧实现只造一条指向 6.6MB bundle 的 type=3 源，QuickJS 既不支持 Node
    // 内置模块，也不支持入口的 top-level await，必然加载失败。
    final md5Spider = _catJsMd5Target(trimmed);
    if (md5Spider != null) {
      final label = custom
          ? name!.trim()
          : _nameFromUrl(trimmed, profiles.length + 1);
      AppLog.i('import', '识别为猫源 Node 服务，地址=${redactUrl(trimmed)}');
      final text = await NodeCatVodService.shared.loadConfig(trimmed);
      return (
        text: text,
        url: trimmed,
        baseUrl: '',
        name: label,
        nameIsCustom: custom,
      );
    }
    // 先只读开头几十 KB：直播单常常有好几 MB 且生成很慢，整份下完再判断
    // 会让导入卡几十秒甚至超时。开头认出是 M3U / TXT 就直接登记为直播订阅，
    // 直播页打开时再按需拉整份。
    // GitHub raw 国内常被墙：探测优先走 jsDelivr 镜像，失败再回原始地址。
    final probeTargets = <String>[
      ...githubMirrorUrls(normalizeHostUrl(trimmed)),
      trimmed,
    ];
    HttpResponseText? probe;
    for (final candidate in probeTargets) {
      probe = await http.probeText(
        candidate,
        headers: const {'User-Agent': 'okhttp/3.12.0'},
        timeout: const Duration(seconds: 20),
        // 纯 HTTP 接口容易被运营商劫持到反诈页，探测也优先走 DoH 拿真实 IP。
        useDoh: candidate.toLowerCase().startsWith('http://'),
      );
      if (probe != null) break;
    }
    final probeHead = (probe?.body ?? '').trimLeft();
    final probedLive =
        probeHead.startsWith('#EXTM3U') ||
        probeHead.startsWith('#EXTINF') ||
        (!probeHead.startsWith('{') &&
            !probeHead.startsWith('[') &&
            probeHead.isNotEmpty &&
            _looksLikeLiveList(probeHead));
    if (probedLive) {
      final label = custom
          ? name!.trim()
          : _nameFromUrl(trimmed, profiles.length + 1);
      final liveJson = jsonEncode({
        'lives': [
          {'name': label, 'api': trimmed, 'type': 0, 'timeout': 30},
        ],
      });
      return (
        text: liveJson,
        url: trimmed,
        baseUrl: '',
        name: label,
        nameIsCustom: custom,
      );
    }
    final res = await _fetchSubscription(trimmed);
    final raw = res.body;
    _ensureTextResponse(raw, res.contentType);
    // 有的订阅把 JSON 包成 base64 / CBC 密文，先解一层再判断形态。
    final body = ConfigParser.decodeUrlSubscription(raw, trimmed);
    if (_looksLikeLiveList(body)) {
      // 直播列表不是 TVBox 配置：包成只含 live 的配置，直播页即可直接使用。
      final label = custom
          ? name!.trim()
          : _nameFromUrl(trimmed, profiles.length + 1);
      final liveJson = jsonEncode({
        'lives': [
          {'name': label, 'api': trimmed, 'type': 0, 'timeout': 30},
        ],
      });
      return (
        text: liveJson,
        url: trimmed,
        baseUrl: '',
        name: label,
        nameIsCustom: custom,
      );
    }
    if (!body.contains('{') && !body.contains('[')) {
      throw AppException('返回内容不是 TVBox 订阅配置（可能是加密、图片或已失效的接口）');
    }
    // 实际取到配置的地址（可能是 GitHub 镜像）才是相对路径的解析基准。
    return (
      text: body,
      url: trimmed,
      baseUrl: res.url,
      name: (name ?? '').trim(),
      nameIsCustom: custom,
    );
  }

  ImportPreview _buildImportPreview(
    String text, {
    required String url,
    required String baseUrl,
    String? name,
    bool nameIsCustom = false,
  }) {
    final body = ConfigParser.decodePayload(text);
    final parsed = ConfigParser.parse(
      body,
      baseUrl: baseUrl.isEmpty ? url : baseUrl,
      jarReady: jarReady,
    );
    if (parsed.multiUrls.isNotEmpty) {
      final label = (name ?? '').trim().isNotEmpty
          ? name!.trim()
          : (url.isEmpty ? '本地多仓' : _nameFromUrl(url, profiles.length + 1));
      return ImportPreview(
        text: body,
        url: url,
        baseUrl: baseUrl,
        name: label,
        siteCount: 0,
        liveCount: 0,
        added: 0,
        removed: 0,
        changed: 0,
        warnings: [
          ...parsed.warnings,
          '多仓：共 ${parsed.multiUrls.length} 个子仓；导入后仅加载第一个，其余切换时拉取',
        ],
        depotEntries: parsed.multiUrls,
        nameIsCustom: nameIsCustom,
      );
    }
    final current = activeProfile;
    final currentConfig = current == null
        ? const SiteConfig()
        : ConfigParser.parse(
            current.rawJson,
            baseUrl: current.resolveBaseUrl,
            jarReady: jarReady,
          ).config;
    final newSites = {for (final site in parsed.config.sites) site.key: site};
    final oldSites = {for (final site in currentConfig.sites) site.key: site};
    var added = 0;
    var removed = 0;
    var changed = 0;
    for (final entry in newSites.entries) {
      final old = oldSites[entry.key];
      if (old == null) {
        added++;
        continue;
      }
      if (old.api != entry.value.api ||
          old.type != entry.value.type ||
          old.name != entry.value.name) {
        changed++;
      }
    }
    for (final key in oldSites.keys) {
      if (!newSites.containsKey(key)) removed++;
    }
    final newLives = {
      for (final live in parsed.config.lives) '${live.name}|${live.url}': live,
    };
    final oldLives = {
      for (final live in currentConfig.lives) '${live.name}|${live.url}': live,
    };
    for (final key in newLives.keys) {
      if (!oldLives.containsKey(key)) added++;
    }
    for (final key in oldLives.keys) {
      if (!newLives.containsKey(key)) removed++;
    }
    final label = (name ?? '').trim().isNotEmpty
        ? name!.trim()
        : (url.isEmpty ? '本地配置' : _nameFromUrl(url, profiles.length + 1));
    return ImportPreview(
      text: body,
      url: url,
      baseUrl: baseUrl,
      name: label,
      siteCount: parsed.config.sites.length,
      liveCount: parsed.config.lives.length,
      added: added,
      removed: removed,
      changed: changed,
      warnings: parsed.warnings,
      nameIsCustom: nameIsCustom,
    );
  }

  /// 订阅拉取阶梯（对齐 winbox）：
  /// 中文域名先转 punycode → 纯 HTTP 接口先走 DoH 拿真实 IP（绕运营商劫持）
  /// → 默认请求 → okhttp UA + Referer → 带上本次会话 Cookie →
  /// HTTPS 域名出 HTML/劫持时再用 DoH 兜底 → 同路径换协议再试。
  ///
  /// 整条阶梯 60 秒截止，避免一串失败尝试把导入拖到几分钟。
  Future<HttpResponseText> _fetchSubscription(String url) async {
    final target = normalizeHostUrl(url);
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    final plainHttp = target.toLowerCase().startsWith('http://');
    HttpResponseText? first;
    Object? firstError;

    // 纯 HTTP 接口容易被运营商劫持（未备案域名会被跳到反诈页），
    // 先走 DoH 拿真实 IP，既快又能绕开 20 多秒的跳转超时。
    if (plainHttp) {
      final viaDoh = await _retryWithClientUa(
        target,
        deadline: deadline,
        useDoh: true,
      );
      if (viaDoh != null && !_needsUaRetry(viaDoh.body, viaDoh.contentType)) {
        return viaDoh;
      }
    }

    try {
      first = await http.getText(target, timeout: const Duration(seconds: 25));
      if (!_needsUaRetry(first.body, first.contentType)) return first;
    } catch (e) {
      firstError = e;
      // 超时也可能只是服务端不认这个 UA（例如 live.catvod.com 对 okhttp/4.x
      // 直接挂住不回包），所以仍要继续跑 UA 阶梯；真正的慢站点最多多等一轮。
    }

    // HTTPS 通常不会明文跳反诈页，真出现 HTML/劫持时再用 DoH 兜底。
    if (!plainHttp) {
      final viaDoh = await _retryWithClientUa(
        target,
        deadline: deadline,
        useDoh: true,
      );
      if (viaDoh != null && !_needsUaRetry(viaDoh.body, viaDoh.contentType)) {
        return viaDoh;
      }
    }

    final retry = await _retryWithClientUa(target, deadline: deadline);
    if (retry != null && !_needsUaRetry(retry.body, retry.contentType)) {
      return retry;
    }

    // 有些镜像先种 Cookie，第二次带 Cookie 才给内容。
    final cookie = http.cookiesFor(target);
    if (cookie.isNotEmpty) {
      final withCookie = await _retryWithClientUa(
        target,
        deadline: deadline,
        cookie: cookie,
      );
      if (withCookie != null &&
          !_needsUaRetry(withCookie.body, withCookie.contentType)) {
        return withCookie;
      }
    }

    final alt = protocolAltUrl(target);
    if (alt.isNotEmpty) {
      final altRes = await _retryWithClientUa(alt, deadline: deadline);
      if (altRes != null && !_needsUaRetry(altRes.body, altRes.contentType)) {
        return altRes;
      }
      final altDoh = await _retryWithClientUa(
        alt,
        deadline: deadline,
        useDoh: true,
      );
      if (altDoh != null && !_needsUaRetry(altDoh.body, altDoh.contentType)) {
        return altDoh;
      }
    }

    if (first != null) return first;
    throw firstError ?? AppException('订阅请求失败');
  }

  Future<HttpResponseText?> _retryWithClientUa(
    String url, {
    required DateTime deadline,
    String cookie = '',
    bool useDoh = false,
  }) async {
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= const Duration(seconds: 2)) return null;
    final referer = siteRootOf(url);
    try {
      return await http.getText(
        url,
        headers: {
          'User-Agent': 'okhttp/3.12.0',
          if (referer.isNotEmpty) 'Referer': referer,
          if (cookie.isNotEmpty) 'Cookie': cookie,
        },
        timeout: remaining < const Duration(seconds: 25)
            ? remaining
            : const Duration(seconds: 25),
        useDoh: useDoh,
      );
    } catch (_) {
      return null;
    }
  }

  bool _needsUaRetry(String body, String contentType) {
    final type = contentType.toLowerCase();
    if (type.startsWith('image/') ||
        type.startsWith('video/') ||
        type.startsWith('audio/')) {
      // 伪装成图片的 JSON 是合法配置；真是图片就换链路再试。
      return !ConfigParser.looksLikeJsonBody(body);
    }
    final head = body.trimLeft().replaceFirst('\uFEFF', '').trimLeft();
    if (head.startsWith('<')) return true;
    if (_looksLikeLiveList(body)) return false;
    return !body.contains('{') && !body.contains('[');
  }

  /// 提前拦住图片 / 网页 / 二进制内容，避免只报「JSON 不合法」。
  void _ensureTextResponse(String body, String contentType) {
    // 图片里夹带 base64 订阅（饭太硬 /tv）是合法载体，先放行。
    if (!identical(ConfigParser.decodeEmbeddedBase64Payload(body), body)) {
      return;
    }
    final head = body.trimLeft().replaceFirst('\uFEFF', '').trimLeft();
    // 很多国产接口会把 JSON 配置伪装成 image/jpeg（挂在图床 CDN 上躲封禁，
    // 例如 tvbox.王二小放牛娃.top），正文是 JSON 就按配置处理，不看 Content-Type。
    if (ConfigParser.looksLikeJsonBody(head)) return;
    final type = contentType.toLowerCase();
    if (type.startsWith('image/') ||
        type.startsWith('video/') ||
        type.startsWith('audio/')) {
      throw AppException('该地址返回的是图片/媒体文件，不是 TVBox 配置（源可能已失效）');
    }
    if (head.isEmpty) throw AppException('订阅内容为空');
    if (head.startsWith('<')) {
      throw AppException('订阅返回的是网页而不是配置 JSON（可能被站点重定向或需要特定 UA）');
    }
    final textual =
        type.isEmpty ||
        type.contains('json') ||
        type.startsWith('text/') ||
        type.contains('javascript') ||
        type.contains('xml');
    if (!textual) {
      final probe = head.length > 1024 ? head.substring(0, 1024) : head;
      if ('\uFFFD'.allMatches(probe).length > 32) {
        throw AppException('该地址返回的是二进制内容，不是 TVBox 配置（源可能已失效）');
      }
    }
  }

  /// m3u / TVBox 直播文本（`频道名,地址`）。
  ///
  /// 只看开头：TVBox JSON 配置里也可能出现 `#EXTINF`（去广告正则里常带
  /// `#EXT-X-DISCONTINUITY…#EXTINF:3,…`），按「正文任意位置包含标记」判断
  /// 会把 JSON 订阅误当成直播单，导致点播站点一条都导不进去。
  bool _looksLikeLiveList(String body) {
    final text = body.trimLeft().replaceFirst('\uFEFF', '').trimLeft();
    if (text.isEmpty) return false;
    if (text.startsWith('{') || text.startsWith('[')) return false;
    final firstLine = text.split('\n').first.trim().toUpperCase();
    if (firstLine.startsWith('#EXTM3U') || firstLine.startsWith('#EXTINF')) {
      return true;
    }
    if (text.contains('#genre#')) return true;
    var hits = 0;
    var total = 0;
    for (final line
        in text
            .split('\n')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .take(40)) {
      if (line.startsWith('#')) continue;
      total++;
      if (line.contains(',') &&
          RegExp(r'https?://|rtmp://|rtsp://|p3p://|mitv://').hasMatch(line)) {
        hits++;
      }
    }
    return total >= 3 && hits / total > 0.6;
  }

  Future<ImportOutcome> importFromJson(String text, {String? name}) async {
    if (text.trim().isEmpty) throw AppException('请粘贴配置 JSON');
    return _importText(
      text,
      url: '',
      name: name ?? '本地配置',
      nameIsCustom: (name ?? '').trim().isNotEmpty,
    );
  }

  /// 本地文本导入（本地 .json / 本地 .py / 本地包生成的配置）。
  Future<ImportOutcome> importFromLocalText(String text, {String? name}) {
    if (text.trim().isEmpty) throw AppException('本地配置文件为空');
    return _importText(
      text,
      url: '',
      name: name,
      nameIsCustom: (name ?? '').trim().isNotEmpty,
    );
  }

  /// 重新拉取某个订阅并就地替换（保留该档案已删除源的墓碑）。
  ///
  /// [overrideUrl] 用于「改订阅地址」：先用新地址拉取，成功后在 [_importText]
  /// 末尾与 url / baseUrl / rawJson 一起落盘；任何失败都不会写 `profiles`，
  /// 相当于自动回滚到原地址与原内容。
  /// [clearLocalEdits] 为 true 时丢弃旧订阅的删除墓碑与本地并入的源：它们属于
  /// 旧订阅，套到新订阅上会误删同 key 的源。
  Future<ImportOutcome> refreshProfile(
    String id, {
    bool activate = true,
    bool automatic = false,
    String? overrideUrl,
    bool clearLocalEdits = false,
  }) async {
    final profile = _profileById(id);
    if (profile == null) throw AppException('配置不存在');
    final url = (overrideUrl ?? profile.url).trim();
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(url)) {
      throw AppException('本地配置没有可刷新的订阅地址');
    }
    // 订阅内容可能换了 PY 脚本地址或直接替换了脚本内容：本次会话的旧缓存作废。
    sourceService.py.clearScriptCache();
    final sw = Stopwatch()..start();
    AppLog.i('import', '刷新订阅开始 name=${profile.name} url=${redactUrl(url)}');
    try {
      if (_catJsMd5Target(url) != null) {
        final payload = await _loadImportUrl(url, name: profile.name);
        final outcome = await _importText(
          payload.text,
          url: payload.url,
          baseUrl: payload.baseUrl,
          name: profile.name,
          replaceProfileId: id,
          activate: activate,
          requireContent: true,
          automatic: automatic,
          clearLocalEdits: clearLocalEdits,
        );
        AppLog.i(
          'import',
          '刷新猫源完成 name=${profile.name} ${sw.elapsedMilliseconds}ms',
        );
        return outcome;
      }
      final res = await _fetchSubscription(url);
      final raw = res.body;
      _ensureTextResponse(raw, res.contentType);
      final body = ConfigParser.decodeUrlSubscription(raw, url);
      if (_looksLikeLiveList(body)) {
        final liveJson = jsonEncode({
          'lives': [
            {'name': profile.name, 'api': url, 'type': 0},
          ],
        });
        return await _importText(
          liveJson,
          url: url,
          baseUrl: res.url,
          name: profile.name,
          replaceProfileId: id,
          activate: activate,
          requireContent: true,
          automatic: automatic,
          clearLocalEdits: clearLocalEdits,
        );
      }
      if (!body.contains('{') && !body.contains('[')) {
        throw AppException('返回内容不是 TVBox 订阅配置（可能是加密、图片或已失效的接口）');
      }
      final outcome = await _importText(
        body,
        url: url,
        baseUrl: res.url,
        name: profile.name,
        replaceProfileId: id,
        activate: activate,
        requireContent: true,
        automatic: automatic,
        clearLocalEdits: clearLocalEdits,
      );
      AppLog.i(
        'import',
        '刷新订阅完成 name=${profile.name} ${sw.elapsedMilliseconds}ms',
      );
      return outcome;
    } catch (e, s) {
      AppLog.e(
        'import',
        '刷新订阅失败 name=${profile.name} url=${redactUrl(url)} ${sw.elapsedMilliseconds}ms',
        e,
        s,
      );
      rethrow;
    }
  }

  ConfigProfile? _profileById(String id) {
    for (final p in profiles) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// 启动后的后台任务：在线订阅每次启动都静默回源一次。
  ///
  /// 源站经常直接替换失效的 API / PY 脚本，等 7 天再刷新会让用户一直用旧源；
  /// 失败时保留本地配置，不打断首屏。
  void startBackgroundTasks() {
    unawaited(_autoRefreshIfDue());
    unawaited(_warmUpJarSites());
  }

  /// 启动后台预热 JAR 源：把 JRE 下载 / dex 转换 / JVM 冷启动 / `init()` 解挑战
  /// 这些几十秒的开销挪到用户点搜索之前。
  ///
  /// 顺序：**当前站点最先、且不等那 3 秒**——首页首屏就要用它，它决定用户看到
  /// 第一屏的快慢；其余源再等一会儿串行预热（同时拉起多只 JVM 会互相抢 CPU 与
  /// 磁盘，反而更慢）。运行时没装时整段跳过（`jarReady == false`），不静默下载运行时。
  Future<void> _warmUpJarSites() async {
    if (!jarReady) return;
    final active = activeSite;
    if (active != null && active.isJarSpider && active.searchable == 1) {
      final ok = await sourceService.jar.warmUpSite(
        active,
        runtimeReady: jarReady,
      );
      AppLog.i('jar', '当前站点预热 ${active.key} → ${ok ? '完成' : '跳过'}');
    }
    // 先等一会儿：启动瞬间有窗口创建、配置解析、封面加载等更急的事要做。
    await Future<void>.delayed(const Duration(seconds: 3));
    final sites = usableSites.where((s) => s.isJarSpider).toList();
    if (sites.isEmpty) return;
    // 最多预热 kWarmUpLimit 个：避免订阅里十几个 JAR 源时把启动后的几分钟
    // 全用来开 JVM。排序用健康度（近期失败的往后）。
    final plan = buildWarmUpPlan(
      sites: sites,
      runtimeReady: jarReady,
      weightOf: (site) =>
          searchService.breaker.failureCount(SearchService.healthKeyOf(site)),
    );
    for (final item in plan) {
      final ok = await sourceService.jar.warmUpSite(
        item.site,
        runtimeReady: jarReady,
      );
      AppLog.i('jar', '启动预热 ${item.site.key} → ${ok ? '完成' : '跳过'}');
    }
  }

  Future<void> _refreshCachedJars(
    SiteConfig value, {
    required bool automatic,
  }) async {
    try {
      // 慢源继续在后台更新，不能让单个 JAR 挂住订阅刷新。
      await sourceService.jar
          .refreshCachedJars(value, force: !automatic)
          .timeout(const Duration(seconds: 3), onTimeout: () {});
      sourceService.clearDetailCache();
    } catch (_) {
      AppLog.w('jar', '订阅更新成功，JAR 暂时使用已有缓存');
    }
  }

  Future<void> _autoRefreshIfDue() async {
    final live = liveConfig;
    if (live != null && activeLiveProfileId != activeProfileId) {
      unawaited(_refreshCachedJars(live, automatic: true));
    }
    final profile = activeProfile;
    if (profile == null) return;
    if (!RegExp(
      r'^https?://',
      caseSensitive: false,
    ).hasMatch(profile.url.trim())) {
      if (config != null) await _refreshCachedJars(config!, automatic: true);
      return;
    }
    try {
      await refreshProfile(profile.id, automatic: true);
    } catch (e) {
      // 静默失败：继续使用本地已有配置。
      AppLog.w('import', '后台刷新订阅失败（继续使用本地配置）', e);
      if (config != null) await _refreshCachedJars(config!, automatic: true);
    }
  }

  void _rememberProfileSnapshot(ConfigProfile profile) {
    if (profile.rawJson.trim().isEmpty) return;
    final snapshot = ConfigSnapshot(
      profileId: profile.id,
      name: profile.name,
      rawJson: profile.rawJson,
      savedAt: DateTime.now(),
      siteCount: profile.siteCount,
      liveCount: profile.liveCount,
      url: profile.url,
      baseUrl: profile.resolveBaseUrl,
    );
    final list = [
      snapshot,
      ...profileHistory.where(
        (item) =>
            item.profileId != profile.id || item.rawJson != profile.rawJson,
      ),
    ];
    final perProfile = <String, int>{};
    final trimmed = <ConfigSnapshot>[];
    for (final item in list) {
      final count = perProfile[item.profileId] ?? 0;
      if (count >= 3) continue;
      perProfile[item.profileId] = count + 1;
      trimmed.add(item);
      if (trimmed.length >= 12) break;
    }
    profileHistory = trimmed;
    unawaited(store.saveProfileHistory(profileHistory));
  }

  /// 回滚到某个订阅快照；回滚前会先把当前版本记入历史，可再次撤回。
  ///
  /// 快照里带地址时连地址一起还原：快照的 rawJson 含相对路径，按档案当前
  /// （可能已改过）的地址解析会指到错误的源。
  Future<ImportOutcome> restoreProfileSnapshot(ConfigSnapshot snapshot) async {
    final profile = _profileById(snapshot.profileId);
    if (profile == null) throw AppException('原订阅已不存在，无法回滚');
    final url = snapshot.url.trim().isNotEmpty
        ? snapshot.url.trim()
        : profile.url;
    final baseUrl = snapshot.baseUrl.trim().isNotEmpty
        ? snapshot.baseUrl.trim()
        : profile.resolveBaseUrl;
    return _importText(
      snapshot.rawJson,
      url: url,
      baseUrl: baseUrl,
      name: profile.name,
      replaceProfileId: profile.id,
    );
  }

  Future<void> clearProfileHistory() async {
    profileHistory = [];
    await store.saveProfileHistory(profileHistory);
    notifyListeners();
  }

  Future<ImportOutcome> _importText(
    String text, {
    required String url,
    String? baseUrl,
    String? name,
    String? replaceProfileId,
    bool activate = true,
    bool requireContent = false,
    bool automatic = false,
    bool nameIsCustom = false,
    bool clearLocalEdits = false,
  }) async {
    text = ConfigParser.decodePayload(text);
    var parsed = ConfigParser.parse(
      text,
      baseUrl: baseUrl ?? url,
      jarReady: jarReady,
    );
    var warnings = <String>[...parsed.warnings];
    var mergedCount = 0;
    var rawJson = text;

    if (parsed.multiUrls.isNotEmpty) {
      if (replaceProfileId != null) {
        throw AppException('该地址返回多仓列表，不能按单仓刷新；请从多仓入口导入');
      }
      return _importDepot(
        parsed.multiUrls,
        url: url,
        baseUrl: baseUrl,
        name: name,
        activate: activate,
      );
    }

    if (requireContent &&
        parsed.config.sites.isEmpty &&
        parsed.config.lives.isEmpty) {
      throw AppException('订阅刷新结果为空，已保留原配置');
    }

    // 同一个订阅地址（或指定档案）就地替换；用户删过的源按墓碑过滤，刷新后不复活。
    ConfigProfile? existing;
    if (replaceProfileId != null) {
      existing = _profileById(replaceProfileId);
    } else if (url.isNotEmpty) {
      for (final p in profiles) {
        if (p.url == url) {
          existing = p;
          break;
        }
      }
    }
    final deletedKeys = clearLocalEdits
        ? const <String>[]
        : existing?.deletedSiteKeys ?? const <String>[];
    final deletedLiveKeys = clearLocalEdits
        ? const <String>[]
        : existing?.deletedLiveKeys ?? const <String>[];
    final addedKeys = clearLocalEdits
        ? const <String>[]
        : existing?.addedSiteKeys ?? const <String>[];
    final addedLiveKeys = clearLocalEdits
        ? const <String>[]
        : [
            for (final key in existing?.addedLiveKeys ?? const <String>[])
              if (!deletedLiveKeys.contains(key)) key,
          ];
    final merged = clearLocalEdits
        ? rawJson
        : mergeAddedSites(rawJson, existing, addedKeys);
    if (merged != rawJson) {
      rawJson = merged;
      parsed = ConfigParser.parse(
        rawJson,
        baseUrl: baseUrl ?? url,
        jarReady: jarReady,
      );
    }
    // 本地并入的直播线路同样要保活：否则刷新一次就被远端内容冲掉。
    final mergedLives = clearLocalEdits
        ? rawJson
        : mergeAddedLives(rawJson, existing, addedLiveKeys);
    if (mergedLives != rawJson) {
      rawJson = mergedLives;
      parsed = ConfigParser.parse(
        rawJson,
        baseUrl: baseUrl ?? url,
        jarReady: jarReady,
      );
    }
    var prunedAll = _pruneDeletedSites(rawJson, deletedKeys);
    prunedAll = _pruneDeletedLives(prunedAll, deletedLiveKeys);
    if (prunedAll != rawJson) {
      rawJson = prunedAll;
      parsed = ConfigParser.parse(
        rawJson,
        baseUrl: baseUrl ?? url,
        jarReady: jarReady,
      );
    }
    final effective = _withoutDeletedLives(
      _withoutDeletedSites(parsed.config, deletedKeys),
      deletedLiveKeys,
    );

    final now = DateTime.now();
    final profileName = (name ?? '').trim().isNotEmpty
        ? name!.trim()
        : existing?.name ?? _nameFromUrl(url, profiles.length + 1);
    // 只有用户手填且与原名不同（或新建）才记时间戳；刷新 / 回滚 / 自动生成
    // 一律沿用原值，避免一次无意义重导入把对端更新的名字压掉。
    final nameChanged = existing == null || existing.name != profileName;
    final profile = ConfigProfile(
      id: existing?.id ?? 'p${now.millisecondsSinceEpoch}',
      name: profileName,
      url: url,
      baseUrl: (baseUrl ?? url).trim(),
      rawJson: rawJson,
      importedAt: existing?.importedAt ?? now,
      report: parsed.report,
      siteCount: effective.sites.length,
      liveCount: effective.lives.length,
      lastRefreshAt: url.isEmpty ? null : now,
      deletedSiteKeys: deletedKeys,
      deletedLiveKeys: deletedLiveKeys,
      addedSiteKeys: addedKeys,
      addedLiveKeys: addedLiveKeys,
      depotId: existing?.depotId ?? '',
      depotName: existing?.depotName ?? '',
      depotOrder: existing?.depotOrder ?? 0,
      nameUpdatedAt: (nameIsCustom && nameChanged)
          ? now.millisecondsSinceEpoch
          : existing?.nameUpdatedAt,
    );

    if (existing != null) {
      // 内容没变的刷新不记快照，避免订阅历史被同一条重复版本占满。
      if (existing.rawJson != rawJson) _rememberProfileSnapshot(existing);
      profiles = [
        for (final p in profiles)
          if (p.id == existing.id) profile else p,
      ];
    } else {
      profiles = [
        profile,
        ...profiles.where((p) => p.url.isEmpty || p.url != url),
      ];
    }

    final liveOnly = effective.sites.isEmpty && effective.lives.isNotEmpty;
    final wasActiveLive =
        activeLiveProfileId == profile.id ||
        (existing != null && activeLiveProfileId == existing.id);

    // 点播：纯直播订阅（M3U / TXT / 只有 lives 的 JSON）不碰点播档案。
    if (!liveOnly && (activate || activeProfileId == profile.id)) {
      activeProfileId = profile.id;
      _favoriteCheckGen++;
      favoriteChecking = false;
      _setConfig(effective);
      _syncGlobalJar();
      if (!(config?.sites.any((s) => s.key == activeSiteKey) ?? false)) {
        activeSiteKey = fallbackSite?.key;
      }
      await store.setActiveProfileId(activeProfileId);
      await store.setActiveSiteKey(activeSiteKey);
    }

    // 直播：独立选择。导入普通 JSON 时，若用户已有直播订阅则保持不动；
    // 只有纯直播订阅导入、或该档案本来就是当前直播订阅（刷新）时才更新。
    final takeLive = liveOnly
        ? (activate || wasActiveLive || activeLiveProfileId == null)
        : (wasActiveLive ||
              (activeLiveProfileId == null && parsed.config.lives.isNotEmpty));
    if (takeLive) {
      activeLiveProfileId = profile.id;
      liveConfig = effective;
      final availableLives = lives;
      if (availableLives.isEmpty) {
        activeLiveKey = null;
      } else if (!availableLives.any((b) => liveKeyOf(b) == activeLiveKey)) {
        activeLiveKey = liveKeyOf(availableLives.first);
      }
      await store.setActiveLiveProfileId(activeLiveProfileId);
      await store.setActiveLiveKey(activeLiveKey);
    }
    await _persistProfiles();
    if (!liveOnly) {
      searchService.clearCache();
    }
    if (activate && !liveOnly && config != null) await _purgeUnusedJars();
    if (requireContent || (existing != null && url.isNotEmpty)) {
      await _refreshCachedJars(effective, automatic: automatic);
    }
    notifyListeners();
    AppLog.i(
      'import',
      '导入订阅 name=${profile.name} url=${redactUrl(url)} '
          'total=${parsed.report.total} ok=${parsed.report.ok} '
          'skip=${parsed.report.skipped} degrade=${parsed.report.degraded} '
          'merged=$mergedCount warnings=${warnings.length} '
          'liveOnly=$liveOnly liveProfile=$activeLiveProfileId',
    );

    return ImportOutcome(
      profile: profile,
      report: parsed.report,
      warnings: warnings,
      mergedCount: mergedCount,
    );
  }

  /// 多仓导入：只保存子仓元数据，默认仅拉取一个子仓。
  ///
  /// 对齐 FongMi/TV 的 depot 语义：`urls` 是可选子仓列表，不是站点合并清单。
  /// 其余子仓保持 [ConfigProfile.isLazy]，切换时才拉取，避免一次性创建
  /// 成千上万个适配器 / 运行时进程导致 ANR。
  Future<ImportOutcome> _importDepot(
    List<MultiConfigEntry> entries, {
    required String url,
    String? baseUrl,
    String? name,
    bool activate = true,
    String? preferredChildUrl,
    String? existingDepotId,
  }) async {
    final now = DateTime.now();
    final depotId =
        existingDepotId ??
        (url.trim().isNotEmpty
            ? url.trim()
            : 'local-${now.millisecondsSinceEpoch}');
    final existingGroup = profiles.where((p) => p.depotId == depotId).toList();
    final depotName = (name ?? '').trim().isNotEmpty
        ? name!.trim()
        : existingGroup.isNotEmpty &&
              existingGroup.first.depotName.trim().isNotEmpty
        ? existingGroup.first.depotName.trim()
        : (url.isEmpty ? '本地多仓' : _nameFromUrl(url, profiles.length + 1));

    final children = <ConfigProfile>[];
    final listedUrls = <String>{};
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final childUrl = _resolveDepotChildUrl(entry.url, baseUrl ?? url);
      if (childUrl.isEmpty) continue;
      listedUrls.add(childUrl);
      ConfigProfile? existing;
      for (final p in profiles) {
        if (p.url.trim() == childUrl &&
            (p.depotId.isEmpty || p.depotId == depotId)) {
          existing = p;
          break;
        }
      }
      // 用户改名 / 同步采纳的名字优先：否则下一次仓库刷新会用条目名把它覆盖。
      final childName = existing?.nameUpdatedAt != null
          ? existing!.name
          : entry.name.trim().isNotEmpty
          ? entry.name.trim()
          : existing?.name ?? _nameFromUrl(childUrl, i + 1);
      if (existing != null && !existing.isLazy) {
        children.add(
          existing.copyWith(
            depotId: depotId,
            depotName: depotName,
            depotOrder: i,
          ),
        );
      } else {
        children.add(
          ConfigProfile(
            id: existing?.id ?? 'p${now.millisecondsSinceEpoch}-$i',
            name: childName,
            url: childUrl,
            baseUrl: existing?.baseUrl ?? '',
            rawJson: '',
            importedAt: existing?.importedAt ?? now,
            siteCount: 0,
            liveCount: 0,
            lastRefreshAt: existing?.lastRefreshAt,
            deletedSiteKeys: existing?.deletedSiteKeys ?? const [],
            deletedLiveKeys: existing?.deletedLiveKeys ?? const [],
            addedSiteKeys: existing?.addedSiteKeys ?? const [],
            addedLiveKeys: existing?.addedLiveKeys ?? const [],
            depotId: depotId,
            depotName: depotName,
            depotOrder: i,
            nameUpdatedAt: existing?.nameUpdatedAt,
          ),
        );
      }
    }
    if (children.isEmpty) throw AppException('多仓列表为空');
    // 仓库列表里消失但已加载的子仓保留，避免误删用户本地编辑 / 墓碑。
    for (final p in existingGroup) {
      if (!listedUrls.contains(p.url.trim()) && !p.isLazy) children.add(p);
    }

    final adoptedIds = {for (final child in children) child.id};
    profiles = [
      ...children,
      for (final p in profiles)
        if (p.depotId != depotId && !adoptedIds.contains(p.id)) p,
    ];
    if (activeProfileId != null &&
        !profiles.any((p) => p.id == activeProfileId)) {
      activeProfileId = vodProfiles.isNotEmpty ? vodProfiles.first.id : null;
      _loadActiveConfig();
    }
    await _persistProfiles();

    var selected = children.first;
    if (preferredChildUrl != null) {
      for (final child in children) {
        if (child.url.trim() == preferredChildUrl.trim()) {
          selected = child;
          break;
        }
      }
    }
    final warnings = <String>[];
    final loaded = !selected.isLazy;
    if (loaded && activate) {
      // 已加载过的子仓：先同步切 active（不再等网络），随后后台刷新内容。
      await activateProfile(selected.id);
    }
    if (!loaded && activate) {
      // ★ 不在导入链路里等第一个子仓：它的拉取阶梯最长 60 秒，源站失联时
      //   用户看到的就是「转圈很久既没成功也没失败」。先落盘并返回成功，
      //   再把首个子仓放到后台加载；失败时保留懒加载状态，用户可以在
      //   订阅列表里切换 / 重试，不需要重启软件。
      warnings.add('正在后台加载「${selected.name}」；失败时可在订阅列表切换或重试');
    } else {
      warnings.add('多仓共 ${children.length} 个子仓；其余子仓切换时才拉取，不会合并全部站点');
    }
    // 已加载的子仓也要刷一次（refreshDepot / 同地址重导入依赖它更新内容）；
    // 统一放到后台，失败不影响本次导入结果。
    unawaited(_loadDepotChildInBackground(selected.id, activate: activate));
    notifyListeners();
    AppLog.i(
      'import',
      '导入多仓 name=$depotName children=${children.length} '
          'selected=${selected.name} loaded=$loaded activate=$activate',
    );
    return ImportOutcome(
      profile: selected,
      report: selected.report,
      warnings: warnings,
      mergedCount: loaded ? 1 : 0,
      depotChildCount: children.length,
    );
  }

  /// 后台加载 / 刷新多仓的子仓。
  ///
  /// 导入与「刷新多仓」都不能阻塞在这里（见 [_importDepot]）。加载期间如果
  /// 用户手动切到了别的档案，就不再抢 active，避免「刚点 B，几秒后又被 A
  /// 顶回去」。
  Future<void> _loadDepotChildInBackground(
    String id, {
    required bool activate,
  }) async {
    final before = _profileById(id);
    if (before == null) return;
    final previousActive = activeProfileId;
    AppLog.i('import', '多仓子仓后台加载开始 name=${before.name} activate=$activate');
    try {
      // activate=false：只刷新 rawJson，不改变当前配置；成功后由这里决定
      // 是否切换 active（用户没动过才切）。
      await refreshProfile(id, activate: false);
      if (_profileById(id) == null) return;
      if (!activate) {
        notifyListeners();
        return;
      }
      if (activeProfileId != previousActive && activeProfileId != id) {
        AppLog.i('import', '多仓子仓加载完成，但用户已切换档案，保持当前选择');
        return;
      }
      activeProfileId = id;
      _favoriteCheckGen++;
      favoriteChecking = false;
      _loadActiveConfig();
      _syncGlobalJar();
      await store.setActiveProfileId(activeProfileId);
      await store.setActiveSiteKey(activeSiteKey);
      notifyListeners();
      AppLog.i('import', '多仓子仓后台加载完成 name=${before.name}');
    } catch (e, s) {
      // 失败保留 isLazy：下次切换 / 刷新会重试，不影响已保存的其他子仓。
      AppLog.w('import', '多仓子仓后台加载失败 name=${before.name}', e, s);
      notifyListeners();
    }
  }

  String _resolveDepotChildUrl(String raw, String baseUrl) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (RegExp(r'^https?://', caseSensitive: false).hasMatch(trimmed)) {
      return trimmed;
    }
    final base = baseUrl.trim();
    if (base.isEmpty) return trimmed;
    final baseUri = Uri.tryParse(base);
    if (baseUri == null) return trimmed;
    return baseUri.resolve(trimmed).toString();
  }

  /// 刷新多仓：重新拉取仓库列表，同步子仓元数据，并只刷新当前选中子仓。
  Future<ImportOutcome> refreshDepot(String depotId) async {
    ConfigDepotGroup? group;
    for (final g in depotGroups) {
      if (g.id == depotId) {
        group = g;
        break;
      }
    }
    if (group == null) throw AppException('多仓不存在');
    final url = group.url;
    if (url.isEmpty) throw AppException('本地多仓没有可刷新的仓库地址');
    final res = await _fetchSubscription(url);
    _ensureTextResponse(res.body, res.contentType);
    final entries = ConfigParser.parseCollection(
      ConfigParser.decodePayload(res.body),
    );
    if (entries == null || entries.isEmpty) {
      throw AppException('仓库地址没有返回多仓列表');
    }
    final active = activeProfile;
    final preferActive = active != null && active.depotId == depotId;
    return _importDepot(
      entries,
      url: url,
      baseUrl: res.url,
      name: group.name,
      activate: preferActive,
      preferredChildUrl: preferActive ? active.url : null,
      existingDepotId: depotId,
    );
  }

  /// 删除整个多仓分组（含所有子仓档案）。
  Future<void> removeDepot(String depotId) async {
    final ids = {
      for (final p in profiles)
        if (p.depotId == depotId) p.id,
    };
    if (ids.isEmpty) return;
    final wasActive = ids.contains(activeProfileId);
    final wasLive = ids.contains(activeLiveProfileId);
    profiles = profiles.where((p) => !ids.contains(p.id)).toList();
    if (wasActive) {
      final vod = vodProfiles;
      activeProfileId = vod.isNotEmpty ? vod.first.id : null;
      _loadActiveConfig();
      await store.setActiveProfileId(activeProfileId);
      await store.setActiveSiteKey(activeSiteKey);
    }
    if (wasLive) {
      activeLiveProfileId = liveProfiles.isNotEmpty
          ? liveProfiles.first.id
          : null;
      _loadActiveLiveConfig();
      await store.setActiveLiveProfileId(activeLiveProfileId);
      await store.setActiveLiveKey(activeLiveKey);
    }
    await _persistProfiles();
    await _purgeUnusedJars();
    notifyListeners();
  }

  /// 把用户手动导入 / 移动到该订阅的源在刷新时补回。
  ///
  /// 目标订阅是线上 JSON 时，刷新会用远端内容覆盖本地 rawJson；这里按
  /// [addedSiteKeys] 从旧配置里取回对应条目，避免本地 PY 源 / 移动源被冲掉。
  @visibleForTesting
  static String mergeAddedSites(
    String rawJson,
    ConfigProfile? existing,
    List<String> addedKeys,
  ) {
    if (existing == null || addedKeys.isEmpty) return rawJson;
    try {
      final decoded = parseJsonLenient(rawJson);
      if (decoded is! Map) return rawJson;
      final root = Map<String, dynamic>.from(decoded);
      final current = root['sites'];
      if (current is! List && current != null) return rawJson;
      final sites = current is List ? current : <dynamic>[];
      final old = parseJsonLenient(existing.rawJson);
      if (old is! Map) return rawJson;
      final oldSites = old['sites'];
      if (oldSites is! List) return rawJson;

      final localByKey = <String, Map<String, dynamic>>{};
      for (final item in oldSites) {
        if (item is! Map) continue;
        final key = (item['key'] ?? '').toString().trim();
        if (key.isEmpty || !addedKeys.contains(key)) continue;
        localByKey[key] = Map<String, dynamic>.from(item);
      }
      if (localByKey.isEmpty) return rawJson;

      var changed = false;
      for (final entry in localByKey.entries) {
        final index = sites.indexWhere(
          (item) =>
              item is Map && (item['key'] ?? '').toString().trim() == entry.key,
        );
        if (index >= 0) {
          if (jsonEncode(sites[index]) != jsonEncode(entry.value)) {
            sites[index] = entry.value;
            changed = true;
          }
        } else {
          sites.add(entry.value);
          changed = true;
        }
      }
      if (!changed) return rawJson;
      root['sites'] = sites;
      return const JsonEncoder.withIndent('  ').convert(root);
    } catch (_) {
      return rawJson;
    }
  }

  /// 刷新时把用户手动并入的直播线路补回订阅 JSON。
  ///
  /// 与 [mergeAddedSites] 同一个用途，作用于 `lives`：本地 TXT / M3U 并入某个
  /// 线上订阅后，刷新会用远端内容覆盖 rawJson，不带这层保活就会被冲掉。
  @visibleForTesting
  static String mergeAddedLives(
    String rawJson,
    ConfigProfile? existing,
    List<String> addedKeys,
  ) {
    if (existing == null || addedKeys.isEmpty) return rawJson;
    try {
      final decoded = parseJsonLenient(rawJson);
      if (decoded is! Map) return rawJson;
      final root = Map<String, dynamic>.from(decoded);
      final field = root['lives'] is List
          ? 'lives'
          : (root['live'] is List ? 'live' : 'lives');
      final current = root[field];
      if (current is! List && current != null) return rawJson;
      final lives = current is List ? current : <dynamic>[];

      final old = parseJsonLenient(existing.rawJson);
      if (old is! Map) return rawJson;
      final oldLives = old['lives'] ?? old['live'];
      if (oldLives is! List) return rawJson;

      // 线路没有 key 字段，用 `name|url` 定位（与 liveKeyOf 一致）。
      final localByKey = <String, Map<String, dynamic>>{};
      for (var i = 0; i < oldLives.length; i++) {
        final item = oldLives[i];
        final key = rawLiveKeyOf(item, i);
        if (key == '|' || !addedKeys.contains(key)) continue;
        localByKey[key] = Map<String, dynamic>.from(item as Map);
      }
      if (localByKey.isEmpty) return rawJson;

      var changed = false;
      for (final entry in localByKey.entries) {
        var index = -1;
        for (var i = 0; i < lives.length; i++) {
          if (rawLiveKeyOf(lives[i], i) == entry.key) {
            index = i;
            break;
          }
        }
        if (index >= 0) {
          if (jsonEncode(lives[index]) != jsonEncode(entry.value)) {
            lives[index] = entry.value;
            changed = true;
          }
        } else {
          lives.add(entry.value);
          changed = true;
        }
      }
      if (!changed) return rawJson;
      root[field] = lives;
      return const JsonEncoder.withIndent('  ').convert(root);
    } catch (_) {
      return rawJson;
    }
  }

  /// 按「已删除源」墓碑过滤订阅 JSON 里的 `sites`。
  static String _pruneDeletedSites(String rawJson, List<String> deletedKeys) {
    if (deletedKeys.isEmpty) return rawJson;
    try {
      final decoded = parseJsonLenient(rawJson);
      if (decoded is! Map) return rawJson;
      final root = Map<String, dynamic>.from(decoded);
      final sites = root['sites'];
      if (sites is! List) return rawJson;
      final keep = <dynamic>[];
      for (final item in sites) {
        final key = item is Map ? (item['key'] ?? '').toString().trim() : '';
        if (key.isNotEmpty && deletedKeys.contains(key)) continue;
        keep.add(item);
      }
      root['sites'] = keep;
      return const JsonEncoder.withIndent('  ').convert(root);
    } catch (_) {
      return rawJson;
    }
  }

  /// 按「已删除直播线路」墓碑过滤订阅 JSON 里的 `lives` / `live`。
  static String _pruneDeletedLives(String rawJson, List<String> deletedKeys) {
    if (deletedKeys.isEmpty) return rawJson;
    try {
      final decoded = parseJsonLenient(rawJson);
      if (decoded is! Map) return rawJson;
      final root = Map<String, dynamic>.from(decoded);
      final field = root['lives'] is List
          ? 'lives'
          : (root['live'] is List ? 'live' : null);
      if (field == null) return rawJson;
      final lives = root[field] as List;
      final deleted = deletedKeys.toSet();
      final keep = <dynamic>[];
      var changed = false;
      for (var i = 0; i < lives.length; i++) {
        final item = lives[i];
        final key = rawLiveKeyOf(item, i);
        if (key.isNotEmpty && deleted.contains(key)) {
          changed = true;
          continue;
        }
        keep.add(item);
      }
      if (!changed) return rawJson;
      root[field] = keep;
      return const JsonEncoder.withIndent('  ').convert(root);
    } catch (_) {
      return rawJson;
    }
  }

  String _nameFromUrl(String url, int index) {
    if (url.isEmpty) return '本地配置 $index';
    try {
      final host = Uri.parse(url).host;
      return host.isEmpty ? '配置 $index' : host;
    } catch (_) {
      return '配置 $index';
    }
  }

  /// 切换点播订阅：只换 sites / parses / 全局 jar，**不动直播订阅**。
  Future<void> activateProfile(String id) async {
    final profile = _profileById(id);
    if (profile == null) return;
    if (profile.isLiveOnly) {
      await setActiveLiveProfile(id);
      return;
    }
    if (profile.isLazy) {
      await refreshProfile(id, activate: true);
      return;
    }
    activeProfileId = id;
    _favoriteCheckGen++;
    favoriteChecking = false;
    await store.setActiveProfileId(id);
    _loadActiveConfig();
    await store.setActiveSiteKey(activeSiteKey);
    notifyListeners();
    AppLog.i(
      'profile',
      '切换点播 id=$id name=${profile.name} sites=${profile.siteCount}',
    );
  }

  /// 切换直播订阅：只换 lives，不动点播档案。
  Future<void> setActiveLiveProfile(String id) async {
    final profile = _profileById(id);
    if (profile == null || profile.liveCount <= 0) return;
    activeLiveProfileId = id;
    await store.setActiveLiveProfileId(id);
    _loadActiveLiveConfig();
    await store.setActiveLiveKey(activeLiveKey);
    notifyListeners();
    AppLog.i(
      'live',
      '切换直播订阅 id=$id name=${profile.name} lines=${lives.length}',
    );
  }

  Future<void> removeProfile(String id) async {
    final wasLive = activeLiveProfileId == id;
    profiles = profiles.where((p) => p.id != id).toList();
    final current = activeProfile;
    if (activeProfileId == id || (current != null && current.isLiveOnly)) {
      final vod = vodProfiles;
      activeProfileId = vod.isNotEmpty ? vod.first.id : null;
      _loadActiveConfig();
      await store.setActiveProfileId(activeProfileId);
      await store.setActiveSiteKey(activeSiteKey);
    }
    if (wasLive) {
      activeLiveProfileId = liveProfiles.isNotEmpty
          ? liveProfiles.first.id
          : null;
      _loadActiveLiveConfig();
      await store.setActiveLiveProfileId(activeLiveProfileId);
      await store.setActiveLiveKey(activeLiveKey);
    }
    await _persistProfiles();
    await _purgeUnusedJars();
    notifyListeners();
  }

  Future<void> renameProfile(String id, String name) async {
    final next = name.trim();
    if (next.isEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var changed = false;
    profiles = profiles.map((p) {
      if (p.id != id || p.name == next) return p;
      changed = true;
      return p.copyWith(name: next, nameUpdatedAt: nowMs);
    }).toList();
    if (!changed) return;
    await _persistProfiles();
    notifyListeners();
  }

  /// 改名 / 改订阅地址。
  ///
  /// 地址有变化时立即按新地址刷新；刷新失败时名称已保存，地址与内容保持原样
  /// （不会把可用订阅改成不可用）。只改名时返回 `null`，不发起任何请求。
  Future<ImportOutcome?> updateProfile(
    String id, {
    String? name,
    String? url,
    bool activate = true,
  }) async {
    final profile = _profileById(id);
    if (profile == null) throw AppException('配置不存在');

    final nextName = (name ?? '').trim();
    if (nextName.isNotEmpty && nextName != profile.name) {
      await renameProfile(id, nextName);
    }

    final nextUrl = (url ?? '').trim();
    if (nextUrl.isEmpty || nextUrl == profile.url.trim()) return null;

    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(nextUrl)) {
      throw AppException('订阅地址必须以 http:// 或 https:// 开头');
    }
    if (profile.isDepotChild) {
      throw AppException('多仓子仓的地址由仓库列表决定，不能单独修改');
    }
    final key = normalizeProfileUrlKey(nextUrl);
    for (final other in profiles) {
      if (other.id == id) continue;
      final otherUrl = other.url.trim();
      if (otherUrl.isEmpty) continue;
      if (normalizeProfileUrlKey(otherUrl) == key) {
        throw AppException('该地址已存在于订阅「${other.name}」');
      }
    }

    final wasActiveVod = activeProfileId == id;
    final outcome = await refreshProfile(
      id,
      activate: activate,
      overrideUrl: nextUrl,
      clearLocalEdits: true,
    );

    // 新地址可能返回纯直播订阅：它不能再当点播档案用，重选一个点播档案。
    final updated = _profileById(id);
    if (wasActiveVod && updated != null && updated.isLiveOnly) {
      activeProfileId = vodProfiles.isNotEmpty ? vodProfiles.first.id : null;
      _loadActiveConfig();
      await store.setActiveProfileId(activeProfileId);
      await store.setActiveSiteKey(activeSiteKey);
    }
    // activate=false 时 _importText 不会回收旧订阅的 jar，这里补一次。
    if (!activate) await _purgeUnusedJars();
    notifyListeners();
    return outcome;
  }

  /// 编辑一条站点：名称 / 地址 / 类型 / 可搜索 / ext / jar / timeout。
  ///
  /// 站点按 `key` 定位：解析会跳过 type=2 等无效项，`config.sites` 的下标
  /// 不保证与 rawJson 的 `sites` 一一对应，不能按下标改写。
  Future<bool> updateSite(String key, SourceBean bean) async {
    final ok = await _editRawSites((rawSites) {
      final index = _rawSiteIndex(rawSites, key);
      if (index < 0) return;
      final old = rawSites[index];
      final entry = old is Map
          ? Map<String, dynamic>.from(old)
          : <String, dynamic>{};
      entry['name'] = bean.name;
      entry['api'] = bean.api;
      entry['type'] = bean.type;
      entry['searchable'] = bean.searchable;
      final ext = bean.ext.trim();
      if (ext.isEmpty) {
        entry.remove('ext');
      } else {
        entry['ext'] = ext;
      }
      final jar = bean.jar.trim();
      if (jar.isEmpty) {
        entry.remove('jar');
      } else {
        entry['jar'] = jar;
      }
      _writeOrRemove(entry, 'playUrl', bean.playUrl);
      _writeOrRemove(entry, 'click', bean.click);
      _writeOrRemove(entry, 'style', bean.style);
      entry['timeout'] = bean.timeout.clamp(5, 60);
      rawSites[index] = entry;
    }, markAdded: {key});
    // 站点地址被改成本地/远程的新脚本时，下次调用必须重新读取或回源。
    if (ok) {
      sourceService.py.clearScriptCache();
      // 接口内容变了：清掉该源的熔断记录，让它重新参与搜索。
      searchService.breaker.reset(SearchService.healthKeyOf(bean));
    }
    return ok;
  }

  /// 只切换「参与搜索」这一个字段：站点列表里直接点一下即可，不动名称 / 地址 /
  /// ext 等其它内容，也不会把整条站点重写成默认值。
  Future<bool> setSiteSearchable(String key, bool searchable) {
    return _editRawSites((rawSites) {
      final index = _rawSiteIndex(rawSites, key);
      if (index < 0) return;
      final old = rawSites[index];
      final entry = old is Map
          ? Map<String, dynamic>.from(old)
          : <String, dynamic>{};
      entry['searchable'] = searchable ? 1 : 0;
      rawSites[index] = entry;
    });
  }

  static void _writeOrRemove(
    Map<String, dynamic> entry,
    String key,
    String value,
  ) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      entry.remove(key);
    } else {
      entry[key] = trimmed;
    }
  }

  /// 把本地导入的站点（如批量 .py）并入当前订阅；同 key 条目就地更新。
  ///
  /// 返回 false 表示当前没有可编辑的 JSON 订阅（例如还没导入订阅）。
  Future<bool> addLocalSites(List<Map<String, dynamic>> entries) {
    final id = activeProfile?.id;
    if (id == null) return Future.value(false);
    return addSitesToProfile(id, entries);
  }

  /// 把本地导入的直播线路并入指定直播订阅；同 name+url 就地合并。
  ///
  /// 与 [addSitesToProfile] 对应：本地 TXT / M3U 以前只能进 `localLives`
  /// （一条独立线路），现在也可以并入某个已有的直播订阅里当新线路。
  /// 目标订阅必须能宽松解析成 JSON（纯 M3U / TXT 订阅无法插入）。
  Future<bool> addLivesToProfile(
    String profileId,
    List<Map<String, dynamic>> entries,
  ) async {
    if (entries.isEmpty) return false;
    final profile = _profileById(profileId);
    if (profile == null) return false;
    final Map<String, dynamic> root;
    try {
      final decoded = parseJsonLenient(profile.rawJson);
      if (decoded is! Map) return false;
      root = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return false;
    }
    // 有的订阅只写 `live` 不写 `lives`，与解析器保持同一套字段名。
    final field = root['lives'] is List
        ? 'lives'
        : (root['live'] is List ? 'live' : 'lives');
    final rawLives = root[field];
    if (rawLives is! List && rawLives != null) return false;
    final lives = rawLives is List ? rawLives : <dynamic>[];

    final keys = <String>{};
    for (final entry in entries) {
      final url = (entry['url'] ?? '').toString();
      final target = url.trim().isNotEmpty
          ? url
          : (entry['api'] ?? '').toString();
      if (target.trim().isEmpty) continue;
      final key = rawLiveKeyOf(entry);
      keys.add(key);
      final index = _rawLiveIndex(lives, key);
      if (index >= 0) {
        final old = lives[index];
        final merged = old is Map
            ? Map<String, dynamic>.from(old)
            : <String, dynamic>{};
        merged.addAll(entry);
        lives[index] = merged;
      } else {
        lives.add(Map<String, dynamic>.from(entry));
      }
    }
    if (keys.isEmpty) return false;
    root[field] = lives;

    final rawJson = const JsonEncoder.withIndent('  ').convert(root);
    final parsed = ConfigParser.parse(
      rawJson,
      baseUrl: profile.resolveBaseUrl,
      jarReady: jarReady,
    );
    return _commitLiveConfig(
      profile,
      rawJson: rawJson,
      config: parsed.config,
      markRestored: keys,
      markAdded: keys,
    );
  }

  /// 把站点并入指定订阅；同 key 条目就地合并。
  ///
  /// 目标订阅可以是当前正在使用的，也可以是另一个点播订阅。只要求它的原文
  /// 能被（宽松）JSON 解析；纯 M3U / TXT 直播订阅无法插入点播站点。
  Future<bool> addSitesToProfile(
    String profileId,
    List<Map<String, dynamic>> entries,
  ) async {
    if (entries.isEmpty) return false;
    final profile = _profileById(profileId);
    if (profile == null) return false;
    final Map<String, dynamic> root;
    try {
      final decoded = parseJsonLenient(profile.rawJson);
      if (decoded is! Map) return false;
      root = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return false;
    }
    final rawSites = root['sites'];
    if (rawSites is! List && rawSites != null) return false;
    final sites = rawSites is List ? rawSites : <dynamic>[];

    final keys = <String>{};
    for (final entry in entries) {
      final key = (entry['key'] ?? '').toString().trim();
      if (key.isEmpty) continue;
      keys.add(key);
      final index = _rawSiteIndex(sites, key);
      if (index >= 0) {
        final old = sites[index];
        final merged = old is Map
            ? Map<String, dynamic>.from(old)
            : <String, dynamic>{};
        merged.addAll(entry);
        sites[index] = merged;
      } else {
        sites.add(Map<String, dynamic>.from(entry));
      }
    }
    if (keys.isEmpty) return false;
    root['sites'] = sites;

    final rawJson = const JsonEncoder.withIndent('  ').convert(root);
    final parsed = ConfigParser.parse(
      rawJson,
      baseUrl: profile.resolveBaseUrl,
      jarReady: jarReady,
    );
    final tombstones = [
      for (final key in profile.deletedSiteKeys)
        if (!keys.contains(key)) key,
    ];
    final effective = _withoutDeletedSites(parsed.config, tombstones);
    final addedKeys = <String>{...profile.addedSiteKeys, ...keys}.toList();
    profiles = [
      for (final p in profiles)
        if (p.id == profile.id)
          p.copyWith(
            baseUrl: profile.baseUrl,
            rawJson: rawJson,
            report: parsed.report,
            siteCount: effective.sites.length,
            liveCount: effective.lives.length,
            deletedSiteKeys: tombstones,
            addedSiteKeys: addedKeys,
          )
        else
          p,
    ];
    if (profile.id == activeProfileId) {
      _setConfig(effective);
      if (!(config?.sites.any((s) => s.key == activeSiteKey) ?? false)) {
        activeSiteKey = fallbackSite?.key;
        await store.setActiveSiteKey(activeSiteKey);
      }
      searchService.clearCache();
    }
    await _persistProfiles();
    notifyListeners();
    return true;
  }

  /// 把当前订阅里选中的站点移动到另一个点播订阅。
  Future<int> moveSitesToProfile(
    Iterable<String> keys,
    String targetProfileId,
  ) async {
    final source = activeProfile;
    if (source == null || source.id == targetProfileId) return 0;
    final targets = keys
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    if (targets.isEmpty || _profileById(targetProfileId) == null) return 0;

    final Map<String, dynamic> root;
    try {
      final decoded = parseJsonLenient(source.rawJson);
      if (decoded is! Map) return 0;
      root = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return 0;
    }
    final rawSites = root['sites'];
    if (rawSites is! List) return 0;
    final entries = <Map<String, dynamic>>[];
    for (final item in rawSites) {
      if (item is! Map) continue;
      final key = (item['key'] ?? '').toString().trim();
      if (key.isEmpty || !targets.contains(key)) continue;
      entries.add(Map<String, dynamic>.from(item));
    }
    if (entries.isEmpty) return 0;

    // 先写入目标订阅，再从当前订阅删除；任一步失败都不会丢原站点。
    if (!await addSitesToProfile(targetProfileId, entries)) return 0;
    return removeSites(targets);
  }

  /// 删除一条站点；删掉的正好是当前站点时回落到第一个可用站点。
  Future<bool> removeSite(String key) async {
    final count = await removeSites([key]);
    return count > 0;
  }

  /// 批量删除站点（同时把 key 记入当前档案的墓碑，订阅刷新后不会复活）。
  Future<int> removeSites(Iterable<String> keys) async {
    final profile = activeProfile;
    if (profile == null) return 0;
    final targets = keys
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    if (targets.isEmpty) return 0;

    final Map<String, dynamic> root;
    try {
      final decoded = parseJsonLenient(profile.rawJson);
      if (decoded is! Map) {
        return await _removeSitesByTombstone(profile, targets);
      }
      root = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return await _removeSitesByTombstone(profile, targets);
    }
    final rawSites = root['sites'];
    if (rawSites is! List) {
      return await _removeSitesByTombstone(profile, targets);
    }

    var removed = 0;
    final keep = <dynamic>[];
    for (final item in rawSites) {
      final key = item is Map ? (item['key'] ?? '').toString().trim() : '';
      if (key.isNotEmpty && targets.contains(key)) {
        removed++;
        continue;
      }
      keep.add(item);
    }
    if (removed == 0) return 0;
    root['sites'] = keep;

    final rawJson = const JsonEncoder.withIndent('  ').convert(root);
    final parsed = ConfigParser.parse(
      rawJson,
      baseUrl: profile.resolveBaseUrl,
      jarReady: jarReady,
    );
    final tombstones = <String>{
      ...profile.deletedSiteKeys,
      ...targets,
    }.toList();
    final addedKeys = [
      for (final key in profile.addedSiteKeys)
        if (!targets.contains(key)) key,
    ];
    profiles = [
      for (final p in profiles)
        if (p.id == profile.id)
          p.copyWith(
            baseUrl: profile.baseUrl,
            rawJson: rawJson,
            report: parsed.report,
            siteCount: parsed.config.sites.length,
            liveCount: parsed.config.lives.length,
            deletedSiteKeys: tombstones,
            addedSiteKeys: addedKeys,
          )
        else
          p,
    ];
    _setConfig(parsed.config);
    if (!(config?.sites.any((s) => s.key == activeSiteKey) ?? false)) {
      activeSiteKey = fallbackSite?.key;
      await store.setActiveSiteKey(activeSiteKey);
    }
    await _persistProfiles();
    await _purgeUnusedJars();
    notifyListeners();
    return removed;
  }

  /// 非标准订阅（无法改写原文）也能删源：只记墓碑并从可见配置里过滤。
  Future<int> _removeSitesByTombstone(
    ConfigProfile profile,
    Set<String> targets,
  ) async {
    final SiteConfig parsed;
    try {
      parsed = ConfigParser.parse(
        profile.rawJson,
        baseUrl: profile.resolveBaseUrl,
        jarReady: jarReady,
      ).config;
    } catch (_) {
      return 0;
    }
    final tombstones = <String>{
      ...profile.deletedSiteKeys,
      ...targets,
    }.toList();
    final effective = _withoutDeletedSites(parsed, tombstones);
    final removed = parsed.sites.length - effective.sites.length;
    if (removed <= 0) return 0;
    final addedKeys = [
      for (final key in profile.addedSiteKeys)
        if (!targets.contains(key)) key,
    ];
    profiles = [
      for (final p in profiles)
        if (p.id == profile.id)
          p.copyWith(
            siteCount: effective.sites.length,
            deletedSiteKeys: tombstones,
            addedSiteKeys: addedKeys,
          )
        else
          p,
    ];
    if (profile.id == activeProfileId) {
      _setConfig(effective);
      if (!(config?.sites.any((s) => s.key == activeSiteKey) ?? false)) {
        activeSiteKey = fallbackSite?.key;
        await store.setActiveSiteKey(activeSiteKey);
      }
    }
    await _persistProfiles();
    await _purgeUnusedJars();
    notifyListeners();
    return removed;
  }

  int _rawSiteIndex(List<dynamic> rawSites, String key) {
    final target = key.trim();
    for (var i = 0; i < rawSites.length; i++) {
      final entry = rawSites[i];
      if (entry is Map && (entry['key'] ?? '').toString().trim() == target) {
        return i;
      }
    }
    return -1;
  }

  /// 在当前配置的 rawJson 里改 `sites`，重新解析后落盘。
  Future<bool> _editRawSites(
    void Function(List<dynamic> rawSites) mutate, {
    Set<String> markAdded = const {},
  }) async {
    final profile = activeProfile;
    if (profile == null) return false;
    final Map<String, dynamic> root;
    try {
      final decoded = parseJsonLenient(profile.rawJson);
      if (decoded is! Map) return false;
      root = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return false;
    }
    final rawSites = root['sites'];
    if (rawSites is! List) return false;

    mutate(rawSites);
    final rawJson = const JsonEncoder.withIndent('  ').convert(root);
    final parsed = ConfigParser.parse(
      rawJson,
      baseUrl: profile.resolveBaseUrl,
      jarReady: jarReady,
    );
    final addedKeys = <String>{
      ...profile.addedSiteKeys,
      for (final key in markAdded)
        if (key.trim().isNotEmpty) key.trim(),
    }.toList();
    profiles = [
      for (final p in profiles)
        if (p.id == profile.id)
          p.copyWith(
            baseUrl: profile.baseUrl,
            rawJson: rawJson,
            report: parsed.report,
            siteCount: parsed.config.sites.length,
            liveCount: parsed.config.lives.length,
            addedSiteKeys: addedKeys,
          )
        else
          p,
    ];
    _setConfig(parsed.config);
    if (!(config?.sites.any((s) => s.key == activeSiteKey) ?? false)) {
      activeSiteKey = fallbackSite?.key;
      await store.setActiveSiteKey(activeSiteKey);
    }
    await _persistProfiles();
    searchService.clearCache();
    notifyListeners();
    return true;
  }

  /// 云播线路返回 HTML 播放页时的直链提取（按页面地址缓存）。
  late final PlayPageUnwrap playPageUnwrap = PlayPageUnwrap(http);

  /// 把云播 `/play/<id>`、`/share/<hash>` 页面解成真正的 m3u8 直链。
  Future<PlayResult> unwrapPlayPage(PlayResult play) =>
      playPageUnwrap.unwrap(play);

  /// 蜘蛛调试的执行器：按 method 调 SourceService，并把结果序列化成文本。
  ///
  /// 只暴露公开入口，不碰内部方法；[onRequest] 交给 AppHttp 的观察者记录，
  /// 覆盖 Dart 侧的 CMS / JS / PY 请求。jar 蜘蛛走的是 JVM 内的 OkHttp，
  /// 这里看不到 —— 调试面板会明确标注这一点，不假装能看全。
  SpiderDebugRunner get spiderDebugRunner =>
      ({
        required String method,
        required Map<String, dynamic> args,
        required void Function(String) onRequest,
      }) async {
        final siteKey = (args['site'] ?? '').toString();
        final site = usableSites.firstWhere(
          (s) => s.key == siteKey,
          orElse: () => throw SpiderDebugException('找不到站点：$siteKey（先检查订阅）'),
        );
        final previous = AppHttp.observer;
        AppHttp.observer = (verb, url) => onRequest('$verb $url');
        try {
          switch (method) {
            case 'home':
              final result = await sourceService.home(site);
              return jsonEncode({
                'items': result.items.map((e) => e.toJson()).toList(),
                'classes': result.classes
                    .map((c) => {'id': c.id, 'name': c.name})
                    .toList(),
                'page': result.page,
                'pagecount': result.pagecount,
                'total': result.total,
              });
            case 'category':
              final result = await sourceService.category(
                site,
                (args['tid'] ?? '').toString(),
                (args['pg'] ?? '1').toString(),
                const {},
              );
              return jsonEncode({
                'items': result.items.map((e) => e.toJson()).toList(),
                'page': result.page,
                'pagecount': result.pagecount,
              });
            case 'detail':
              final detail = await sourceService.detail(
                site,
                (args['id'] ?? '').toString(),
              );
              return detail == null ? 'null' : jsonEncode(detail.toJson());
            case 'search':
              final items = await sourceService.search(
                site,
                (args['wd'] ?? '').toString(),
              );
              return jsonEncode({
                'items': items.map((e) => e.toJson()).toList(),
              });
            case 'live':
              final text = await sourceService.liveContent(
                site,
                (args['url'] ?? '').toString(),
              );
              return text;
            case 'play':
              final config = this.config;
              if (config == null) {
                throw const SpiderDebugException('当前没有生效的订阅配置');
              }
              final result = await sourceService.resolvePlay(
                site: site,
                config: config,
                flag: (args['flag'] ?? '').toString(),
                rawUrl: (args['url'] ?? '').toString(),
                jarReady: jarReady,
              );
              return jsonEncode(result.toJson());
            default:
              throw SpiderDebugException('不支持的 method：$method');
          }
        } on SourceException catch (e) {
          throw SpiderDebugException(e.message);
        } finally {
          AppHttp.observer = previous;
        }
      };

  /// 播放地址是否需要经本地中继：带 header / HLS / 网盘直链（需要注入 Cookie）
  /// 或开启了 m3u8 去广告时必须走中继。蜘蛛自己的 `127.0.0.1` 取流代理已带
  /// Cookie，不能再套一层中继。
  static bool needsRelayForPlay(
    PlayResult play,
    String provider, {
    bool purify = false,
  }) {
    final url = play.url.trim();
    if (url.isEmpty) return false;
    final lower = url.toLowerCase();
    final host = Uri.tryParse(url)?.host.toLowerCase();
    final localProxy =
        host == '127.0.0.1' || host == 'localhost' || host == '::1';
    // 本机取流地址（加固壳 JVM 的 `/chunk`、宿主的 `/proxy`）由壳自己带
    // Cookie/UA，通常不需要再套中继；而且壳的取流服务会同时发两个
    // `Content-Length`（Java `HttpExchange` 的常见写法），dart:io 的 HTTP 解析器
    // 会直接抛 `HttpException: The Content-Length header occurred more than once`，
    // 中继这边回 502，播放器只能报 invalid or unsupported media。
    //
    // ★ 唯一例外：壳的 `/proxy?…&type=mpd`（DASH）。它返回的清单里
    // `<BaseURL>` 指向 bilivideo CDN 且**要求 Referer**；直连时播放器只拿到
    // MPD 原文，去取分片不带 Referer → 403，用户侧就是「一点开就报错」。
    // 这类地址必须经中继，由中继改写 BaseURL 并注入 Referer（见 _rewriteMpd）。
    final shellDash =
        localProxy && lower.contains('/proxy') && lower.contains('type=mpd');
    if (localProxy && !shellDash) {
      // 宿主 /chunk 和 /proxy 的普通防盗链头保持直连。媒体服务器的
      // Authorization 需要通过中继发送，避免把口令传给外部进程。
      return play.headers.keys.any(
        (key) => key.toLowerCase() == 'authorization',
      );
    }
    if (shellDash) return true;
    // DASH 清单（`.mpd`）同样要经中继：它内部的 <BaseURL> 指向 CDN，
    // 少了中继注入的 Referer/UA 会 403。B 站课堂类源（wex 的 BiliGuard）
    // 返回的就是 `/proxy?do=bili&...&type=mpd` + `application/dash+xml`。
    return play.headers.isNotEmpty ||
        lower.contains('.m3u8') ||
        lower.contains('m3u8') ||
        lower.contains('.mpd') ||
        provider.isNotEmpty ||
        purify;
  }

  /// 交给播放器前的最后一步：带 header / 防盗链 / m3u8 的地址改走本地中继。
  ///
  /// - 有 header（UA / Referer / Cookie）或 HLS 清单 → 经 `/play` 注入与改写；
  /// - 网盘直链即使没有 header，也经 `/play` 注入本机登录 Cookie；
  /// - 普通视频直链仅在播放启用磁盘缓存或代理时走中继；
  /// - 中继未启动（Web 版）时原样返回。
  PlayResult preparePlay(PlayResult play, {bool forceRelay = false}) {
    if (!play.playable || play.externalLink.isNotEmpty) return play;
    final relay = LocalRelay.instance;
    if (!relay.running) return play;
    final url = play.url.trim();
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(url)) return play;
    // 蜘蛛返回的本机 `/proxy` / `/play` 地址会带着上游站点的 Origin。
    // 播放器只是原样转发，中继却会把它当成浏览器请求拦成 403；本机中继
    // 不使用这个头，交给播放器前去掉，避免「取链成功但播放 403」。
    if (relay.isRelayUrl(url)) {
      final stripped = RelayAccessPolicy.withoutBrowserHeaders(play.headers);
      if (stripped.length != play.headers.length) {
        AppLog.i(
          'play',
          '本机中继地址移除浏览器请求头，避免 relay 误判：${play.headers.keys.join(',')}',
        );
        return PlayResult(
          url: play.url,
          parse: play.parse,
          playUrl: play.playUrl,
          flag: play.flag,
          headers: stripped,
          message: play.message,
          externalLink: play.externalLink,
        );
      }
    }
    // 网盘直链可能不带 header，但依赖本机登录的 Cookie；同样必须经中继注入。
    // ★ 免登录（游客）直链是另一套口径：必须经中继补 UA，但**绝不能带账号
    //   Cookie**（夸克连 Referer 都不能带），所以走 `guest` 标记、不写 provider。
    if (play.guest) {
      final wrapped = relay.playUrl(
        url,
        headers: play.headers,
        guest: true,
        hls: play.webMediaKind == WebMediaKind.hls,
      );
      if (wrapped == url) return play;
      return PlayResult(
        url: wrapped,
        parse: play.parse,
        playUrl: play.playUrl,
        flag: play.flag,
        headers: const {},
        message: play.message,
        externalLink: play.externalLink,
        guest: true,
      );
    }
    final provider = _providerForPlay(url, play.flag);
    final host = Uri.tryParse(url)?.host.toLowerCase();
    final localProxy =
        host == '127.0.0.1' || host == 'localhost' || host == '::1';
    final cacheVideo =
        playerSettings.streamCache &&
        relay.caching &&
        RegExp(
          r'\.(mp4|mkv|m4v|webm|mov|avi|flv)$',
          caseSensitive: false,
        ).hasMatch(Uri.tryParse(url)?.path ?? '');
    final needsRelay =
        (forceRelay &&
            (ProxyRuntime.instance.enabled || cacheVideo) &&
            !localProxy) ||
        needsRelayForPlay(play, provider, purify: playerSettings.m3u8Purify);
    if (!needsRelay) return play;
    final wrapped = relay.playUrl(
      url,
      headers: play.headers,
      provider: provider,
      hls: play.webMediaKind == WebMediaKind.hls,
    );
    if (wrapped == url) return play;
    return PlayResult(
      url: wrapped,
      parse: play.parse,
      playUrl: play.playUrl,
      flag: play.flag,
      headers: const {},
      message: play.message,
      externalLink: play.externalLink,
    );
  }

  /// 播放地址对应的网盘 provider（下载记录持久化后重新包中继用）。
  String providerForPlay(PlayResult play) =>
      _providerForPlay(play.url, play.flag);

  String _providerForPlay(String url, String flag) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.contains('quark.cn')) return 'quark';
    if (host.contains('uc.cn') || host.contains('ucweb.com')) return 'uc';
    if (host.contains('baidu.com') ||
        host.contains('baidupcs.com') ||
        host.contains('bcebos.com')) {
      return 'baidu';
    }
    // 哔哩 CDN（bilivideo / hdslb）按 Referer 防盗链，必须经中继补头；
    // 未登录只有 360P / 480P 时同样如此。
    if (host.endsWith('bilibili.com') ||
        host.endsWith('bilivideo.com') ||
        host.endsWith('bilivideo.cn') ||
        host.endsWith('hdslb.com')) {
      return 'bili';
    }
    final hint = driveHintFromFlag(flag);
    return hint != null && hint.supported ? hint.provider : '';
  }

  /// 多档案合并导出：按 key 去重，保留可独立运行的 jar 与直播/解析配置。
  String exportMergedConfig(Iterable<String> profileIds) {
    final ids = profileIds.toSet();
    final configs = <SiteConfig>[];
    for (final profile in profiles) {
      if (ids.isNotEmpty && !ids.contains(profile.id)) continue;
      if (profile.rawJson.trim().isEmpty) continue;
      try {
        configs.add(
          ConfigParser.parse(
            profile.rawJson,
            baseUrl: profile.resolveBaseUrl,
            jarReady: jarReady,
          ).config,
        );
      } catch (_) {
        // 单份坏档案不影响其余档案导出
      }
    }
    if (configs.isEmpty) throw AppException('没有可导出的配置');
    final merged = ConfigParser.mergeForExport(configs);
    return const JsonEncoder.withIndent('  ').convert(merged.toJson());
  }

  /// 导出当前应用的全部设置与本地数据（备份文件里的网盘 Cookie 为明文，界面需提示）。
  Map<String, dynamic> buildBackupData() => {
    'kind': BackupData.kind,
    'version': BackupData.version,
    'exportedAt': DateTime.now().toIso8601String(),
    'appVersion': kAppVersion,
    'profiles': profiles.map((p) => p.toJson()).toList(),
    'activeProfileId': activeProfileId ?? '',
    'activeSiteKey': activeSiteKey ?? '',
    'activeLiveProfileId': activeLiveProfileId ?? '',
    'activeLiveKey': activeLiveKey ?? '',
    'favorites': favorites.map((e) => e.toJson()).toList(),
    'history': history.map((e) => e.toJson()).toList(),
    // 墓碑要跟历史一起备份：只恢复正文的话，用户在另一台机器上删掉的条目
    // 会随着旧备份一起回来。
    'historyTombstones': historyTombstones.toJson(),
    'searchHistory': searchHistory,
    // 追剧状态随当前成员备份；旧版应用忽略该字段。
    'followBooks': store.readFollowBooksDocRaw() ?? '',
    'viewingEvents': store.readViewingEventsRaw() ?? '',
    'playerSettings': playerSettings.toJson(),
    'proxy': proxy.toJson(),
    'driveAccounts': driveAccounts.values.map((e) => e.toJson()).toList(),
    'localLives': localLives.map((e) => e.toJson()).toList(),
    'kazumiRules': [for (final rule in kazumiRules) rule.raw],
    'assrtToken': assrtToken,
    'customSubtitleApis': customSubtitleApis,
    'liveUaPolicy': liveUaPolicy.toJson(),
    'danmakuSettings': danmakuSettings.toJson(),
    'contentFilter': contentFilter.toJson(),
    'themeMode': switch (themeMode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      _ => 'system',
    },
    'accentIndex': accentIndex,
    'navBarSize': navBarSize,
    'navBarPosition': navBarPosition.name,
    'navBarAutoHide': navBarAutoHide,
    'homeColumns': homeColumns,
    'homeBrowseMode': homeBrowseMode,
    'liveLayoutMode': liveLayoutMode,
    'showMovieQuotes': showMovieQuotes,
  };

  /// 还原备份（原生备份或旧版 Win-Box 备份，由 [BackupData.parse] 归一）。
  ///
  /// 写入按事务处理：任一偏好写入返回 false 或抛错时回滚已经写入的键与
  /// 内存状态，并抛出异常让调用方（普通/沉浸导入流程）明确提示失败，
  /// 不把部分写入当作成功。未提供的字段保持原值。
  Future<void> restoreBackupData(Map<String, dynamic> data) async {
    final rollback = _BackupRollbackState.capture(this);
    final rollbackKeys = _backupRestoreStorageKeys(store);
    final rollbackRaw = store.snapshotKeys(rollbackKeys);
    final incomingProfiles = <ConfigProfile>[];
    if (data['profiles'] is List) {
      for (final item in data['profiles'] as List) {
        if (item is! Map) continue;
        try {
          final profile = ConfigProfile.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (profile.id.trim().isEmpty || profile.rawJson.trim().isEmpty) {
            continue;
          }
          final previous = _profileById(profile.id);
          if (previous != null && previous.deletedLiveKeys.isNotEmpty) {
            final tombstones = <String>{
              ...previous.deletedLiveKeys,
              ...profile.deletedLiveKeys,
            }.toList();
            incomingProfiles.add(
              ConfigProfile.fromJson({
                ...profile.toJson(),
                'deletedLiveKeys': tombstones,
              }),
            );
          } else {
            incomingProfiles.add(profile);
          }
        } catch (_) {
          // 单份坏档案跳过
        }
      }
    }
    if (incomingProfiles.isNotEmpty) {
      profiles = incomingProfiles;
      final wanted = (data['activeProfileId'] ?? '').toString();
      final vod = vodProfiles;
      activeProfileId = vod.any((p) => p.id == wanted)
          ? wanted
          : (vod.isNotEmpty ? vod.first.id : null);
    } else if (activeProfileId == null && profiles.isNotEmpty) {
      final vod = vodProfiles;
      activeProfileId = vod.isNotEmpty ? vod.first.id : null;
    }
    activeSiteKey = (data['activeSiteKey'] ?? '').toString();
    final wantedLive = (data['activeLiveProfileId'] ?? '').toString();
    activeLiveProfileId =
        profiles.any((p) => p.id == wantedLive && p.liveCount > 0)
        ? wantedLive
        : null;
    if (activeLiveProfileId == null) {
      final preferred = activeProfile;
      activeLiveProfileId = preferred != null && preferred.liveCount > 0
          ? preferred.id
          : (liveProfiles.isNotEmpty ? liveProfiles.first.id : null);
    }
    activeLiveKey = (data['activeLiveKey'] ?? '').toString();

    if (data['favorites'] is List) {
      favorites =
          (data['favorites'] as List)
              .whereType<Map>()
              .map((e) => FavoriteItem.fromJson(Map<String, dynamic>.from(e)))
              .toList()
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    }
    if (data['history'] is List) {
      history =
          (data['history'] as List)
              .whereType<Map>()
              .map((e) => HistoryItem.fromJson(Map<String, dynamic>.from(e)))
              .toList()
            ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    }
    // 备份里的墓碑与本地墓碑取并集（同一个 key 取更新的一方），
    // 再据此过滤掉「已删除却还在备份正文里」的条目。
    var restoredTombstones = historyTombstones;
    if (data['historyTombstones'] is Map) {
      final incoming = HistoryTombstones(
        deletedVersions: HistorySyncSnapshot.stringMapOf(
          (data['historyTombstones'] as Map)['deleted'],
        ),
        clearVersion:
            ((data['historyTombstones'] as Map)['clear'] ?? '')
                .toString()
                .trim()
                .isEmpty
            ? null
            : (data['historyTombstones'] as Map)['clear'].toString(),
      );
      restoredTombstones = _mergeTombstones(historyTombstones, incoming);
    }
    if (!restoredTombstones.isEmpty) {
      historyTombstones = restoredTombstones;
      history = [
        for (final item in history)
          if (_survivesTombstones(item, restoredTombstones)) item,
      ];
    }
    if (data['searchHistory'] is List) {
      searchHistory = (data['searchHistory'] as List)
          .map((e) => e.toString())
          .toList();
    }
    if (data['playerSettings'] is Map) {
      playerSettings = PlayerSettings.fromJson(
        Map<String, dynamic>.from(data['playerSettings'] as Map),
      );
      sourceService.js.setWorkerCount(playerSettings.jsWorkerPool ? 3 : 1);
      sourceService.jar.setKeepHostsWarm(playerSettings.keepSpiderHosts);
      sourceService.jar.setServePoolSize(playerSettings.spiderPoolSize);
    }
    if (data['proxy'] is Map) {
      proxy = ProxyConfig.fromJson(
        Map<String, dynamic>.from(data['proxy'] as Map),
      );
    }
    if (data['driveAccounts'] is List) {
      final accounts = <String, DriveAccount>{};
      for (final item in data['driveAccounts'] as List) {
        if (item is! Map) continue;
        final account = DriveAccount.fromJson(Map<String, dynamic>.from(item));
        if (account.provider.isNotEmpty) accounts[account.provider] = account;
      }
      driveAccounts = accounts;
    }
    if (data['localLives'] is List) {
      localLives = (data['localLives'] as List)
          .whereType<Map>()
          .map((e) => LiveBean.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    }
    if (data.containsKey('assrtToken')) {
      assrtToken = (data['assrtToken'] ?? '').toString();
    }
    if (data.containsKey('customSubtitleApis')) {
      customSubtitleApis = (data['customSubtitleApis'] ?? '').toString();
    }
    if (data['liveUaPolicy'] is Map) {
      liveUaPolicy = LiveUaPolicy.fromJson(
        Map<String, dynamic>.from(data['liveUaPolicy'] as Map),
      );
    }
    if (data['danmakuSettings'] is Map) {
      danmakuSettings = DanmakuSettings.fromJson(
        Map<String, dynamic>.from(data['danmakuSettings'] as Map),
      );
    }
    if (data['contentFilter'] is Map) {
      contentFilter = ContentFilterSettings.fromJson(
        Map<String, dynamic>.from(data['contentFilter'] as Map),
      );
    }
    final mode = (data['themeMode'] ?? '').toString();
    themeMode = switch (mode) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    accentIndex = ((data['accentIndex'] as num?)?.toInt() ?? accentIndex).clamp(
      0,
      accentPalette.length - 1,
    );
    navBarSize = ((data['navBarSize'] as num?)?.toInt() ?? navBarSize).clamp(
      0,
      3,
    );
    navBarAutoHide = data['navBarAutoHide'] as bool? ?? navBarAutoHide;
    if (data.containsKey('navBarPosition')) {
      navBarPosition = NavBarPosition.parse(data['navBarPosition']);
    }
    homeColumns = (data['homeColumns'] as num?)?.toInt() ?? homeColumns;
    homeColumns = homeColumns <= 0 ? 0 : homeColumns.clamp(4, 8);
    homeBrowseMode =
        ((data['homeBrowseMode'] as num?)?.toInt() ?? homeBrowseMode) == 1
        ? 1
        : 0;
    liveLayoutMode =
        ((data['liveLayoutMode'] as num?)?.toInt() ?? liveLayoutMode) == 1
        ? 1
        : 0;
    showMovieQuotes = data['showMovieQuotes'] as bool? ?? showMovieQuotes;

    if (data['kazumiRules'] is List) {
      final rules = <KazumiRule>[];
      for (final item in data['kazumiRules'] as List) {
        if (item is! Map) continue;
        final rule = KazumiRule.fromJson(Map<String, dynamic>.from(item));
        if (rule.valid) rules.add(rule);
      }
      kazumiRules = rules;
      _kazumiRev++;
    }

    _loadActiveConfig();
    if (activeSiteKey == null || activeSiteKey!.isEmpty) {
      activeSiteKey = fallbackSite?.key;
    }
    _loadActiveLiveConfig();

    _syncGlobalJar();
    _syncDriveTokens();
    final rawFollowBooks = (data['followBooks'] ?? '').toString();
    final rawViewingEvents = (data['viewingEvents'] ?? '').toString();
    final writes = <String, Future<bool> Function()>{
      'profiles': () => store.saveProfiles(profiles),
      'activeProfile': () => store.setActiveProfileId(activeProfileId),
      'activeSite': () => store.setActiveSiteKey(activeSiteKey),
      'activeLiveProfile': () =>
          store.setActiveLiveProfileId(activeLiveProfileId),
      'activeLiveKey': () => store.setActiveLiveKey(activeLiveKey),
      'favorites': () => store.saveFavorites(favorites),
      'history': () => store.saveHistory(history),
      'historyTombstones': () => store.saveHistoryTombstones(historyTombstones),
      'searchHistory': () => store.saveSearchHistory(searchHistory),
      if (rawFollowBooks.isNotEmpty)
        'followBooks': () => store.writeFollowBooksDocRaw(rawFollowBooks),
      if (rawViewingEvents.isNotEmpty)
        'viewingEvents': () => store.writeViewingEventsRaw(rawViewingEvents),
      'playerSettings': () => store.savePlayerSettings(playerSettings),
      'proxy': () => store.setProxyJson(proxy.toJsonString()),
      'driveAccounts': () => store.saveDriveAccounts(driveAccounts),
      'localLives': () => store.saveLocalLives(localLives),
      'assrtToken': () => store.setAssrtToken(assrtToken),
      'customSubtitleApis': () =>
          store.setCustomSubtitleApis(customSubtitleApis),
      'liveUaPolicy': () =>
          store.saveLiveUaPolicyJson(liveUaPolicy.toJsonString()),
      'danmakuSettings': () =>
          store.saveDanmakuSettingsJson(danmakuSettings.toJsonString()),
      'contentFilter': () =>
          store.saveContentFilterJson(contentFilter.toJsonString()),
      'kazumiRules': () =>
          store.saveKazumiRules([for (final rule in kazumiRules) rule.raw]),
      'themeMode': () => store.setThemeMode(switch (themeMode) {
        ThemeMode.light => 'light',
        ThemeMode.dark => 'dark',
        _ => 'system',
      }),
      'accentIndex': () => store.setAccentIndex(accentIndex),
      'navBarSize': () => store.setNavBarSize(navBarSize),
      'navBarPosition': () => store.setNavBarPosition(navBarPosition),
      'navBarAutoHide': () => store.setNavBarAutoHide(navBarAutoHide),
      'homeColumns': () => store.setHomeColumns(homeColumns),
      'homeBrowseMode': () => store.setHomeBrowseMode(homeBrowseMode),
      'liveLayoutMode': () => store.setLiveLayoutMode(liveLayoutMode),
      'showMovieQuotes': () => store.setShowMovieQuotes(showMovieQuotes),
    };
    String? failedStep;
    try {
      for (final entry in writes.entries) {
        final ok = await entry.value();
        if (!ok) {
          failedStep = entry.key;
          break;
        }
      }
      if (failedStep == null) {
        await ProxyRuntime.instance.apply(proxy);
        await sourceService.jar.resetForNetworkChange();
        LiveUaPolicy.current = liveUaPolicy;
      }
    } catch (e) {
      failedStep = e.toString();
    }
    if (failedStep != null) {
      final rolledBack = await store.restoreSnapshot(rollbackRaw, rollbackKeys);
      rollback.restore(this);
      try {
        await ProxyRuntime.instance.apply(proxy);
      } catch (_) {}
      LiveUaPolicy.current = liveUaPolicy;
      sourceService.js.setWorkerCount(playerSettings.jsWorkerPool ? 3 : 1);
      sourceService.jar.setKeepHostsWarm(playerSettings.keepSpiderHosts);
      sourceService.jar.setServePoolSize(playerSettings.spiderPoolSize);
      _loadActiveConfig();
      _loadActiveLiveConfig();
      _syncDriveTokens();
      notifyListeners();
      throw StateError(
        rolledBack
            ? '写入偏好失败（$failedStep），已恢复导入前状态'
            : '写入偏好失败（$failedStep），且回滚未完全成功',
      );
    }
    await _purgeUnusedJars();
    notifyListeners();
  }

  Future<void> _persistProfiles() => store.saveProfiles(profiles);

  Future<void> acceptEula() async {
    if (eulaAccepted) return;
    eulaAccepted = true;
    await store.setEulaAccepted(true);
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    await store.setThemeMode(switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      ThemeMode.system => 'system',
    });
    notifyListeners();
  }

  Future<void> setAccentIndex(int index) async {
    accentIndex = index.clamp(0, accentPalette.length - 1);
    await store.setAccentIndex(accentIndex);
    notifyListeners();
  }

  Future<void> setNavBarPosition(NavBarPosition value) async {
    if (value == navBarPosition) return;
    navBarPosition = value;
    await store.setNavBarPosition(value);
    notifyListeners();
  }

  /// 调整导航栏尺寸（0 紧凑 / 1 标准 / 2 较大 / 3 超大）。
  Future<void> setNavBarSize(int value) async {
    final next = value.clamp(0, 3);
    if (next == navBarSize) return;
    navBarSize = next;
    await store.setNavBarSize(next);
    notifyListeners();
  }

  /// 常驻 / 自动隐藏导航栏。
  Future<void> setNavBarAutoHide(bool value) async {
    if (value == navBarAutoHide) return;
    navBarAutoHide = value;
    await store.setNavBarAutoHide(value);
    notifyListeners();
  }

  /// 调整首页每行封面数（0 = 自动，4-8 = 固定列数）。
  Future<void> setHomeColumns(int value) async {
    final next = value <= 0 ? 0 : value.clamp(4, 8);
    if (next == homeColumns) return;
    homeColumns = next;
    await store.setHomeColumns(next);
    notifyListeners();
  }

  /// 切换首页分类浏览方式：0 = 换页，1 = 瀑布。
  Future<void> setHomeBrowseMode(int value) async {
    final next = value == 1 ? 1 : 0;
    if (next == homeBrowseMode) return;
    homeBrowseMode = next;
    await store.setHomeBrowseMode(next);
    notifyListeners();
  }

  /// 切换直播页频道布局：0 = 网格，1 = 平铺（一行一个频道）。
  Future<void> setLiveLayoutMode(int value) async {
    final next = value == 1 ? 1 : 0;
    if (next == liveLayoutMode) return;
    liveLayoutMode = next;
    await store.setLiveLayoutMode(next);
    notifyListeners();
  }

  /// 直播频道的收藏键：源名 + 分组 + 频道名，订阅地址变动后仍能命中。
  String liveChannelKey(LiveBean bean, String group, LiveChannel channel) =>
      '${bean.name}|$group|${channel.name}';

  bool isLiveFavorite(String key) => liveFavorites.contains(key);

  Future<void> toggleLiveFavorite(String key) async {
    if (!liveFavorites.remove(key)) liveFavorites.add(key);
    await store.saveLiveFavorites(liveFavorites.toList()..sort());
    notifyListeners();
  }

  /// 切换首页顶部影视台词轮换的显示。
  Future<void> setShowMovieQuotes(bool value) async {
    if (value == showMovieQuotes) return;
    showMovieQuotes = value;
    await store.setShowMovieQuotes(value);
    notifyListeners();
  }

  /// 记住当前窗口尺寸，下次启动按它创建；传 null 恢复自动计算。
  Future<void> setRememberedWindowSize(Size? size) async {
    rememberedWindowSize = size;
    await store.saveWindowSize(size);
    notifyListeners();
  }

  bool isFavorite(String sourceKey, String vodId) =>
      favorites.any((f) => f.sourceKey == sourceKey && f.vodId == vodId);

  Future<bool> toggleFavorite(VodDetail detail, SourceBean? site) async {
    final sourceKey = detail.sourceKey;
    final key = '$sourceKey|${detail.id}';
    final exists = favorites.any((f) => f.key == key);
    if (exists) {
      favorites = favorites.where((f) => f.key != key).toList();
      await store.saveFavorites(favorites);
      notifyListeners();
      return false;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    favorites = [
      FavoriteItem(
        key: key,
        name: detail.name,
        createdAt: now,
        updatedAt: now,
        sourceKey: sourceKey,
        sourceName: site?.displayName ?? '',
        vodId: detail.id,
        pic: detail.cleanPic,
        remarks: detail.remarks,
        year: detail.year,
        type: detail.type,
      ),
      ...favorites,
    ];
    await store.saveFavorites(favorites);
    notifyListeners();
    return true;
  }

  Future<void> updateFavorite(String key, {String? title, String? note}) async {
    favorites = favorites
        .map((f) => f.key == key ? f.copyWith(title: title, note: note) : f)
        .toList();
    await store.saveFavorites(favorites);
    notifyListeners();
  }

  Future<void> removeFavorite(String key) async {
    favorites = favorites.where((f) => f.key != key).toList();
    await store.saveFavorites(favorites);
    notifyListeners();
  }

  /// 收藏更新检测进行中（收藏页据此显示进度）。
  bool favoriteChecking = false;
  int _lastFavoriteCheckAt = 0;
  String _lastFavoriteCheckScope = '';

  /// 收藏检查代次：切档案/订阅或重新发起检查时递增，旧请求的结果直接丢弃。
  int _favoriteCheckGen = 0;

  /// 当前收藏检查绑定的存储作用域（成员 + 订阅）。
  String get _favoriteScopeKey =>
      '${store.viewerScope ?? ''}|${activeProfileId ?? ''}';

  int get favoriteUpdateCount => favorites.where((f) => f.hasUpdate).length;

  /// 收藏更新指纹：备注 + 每条线路的集数与末集名。
  static String favoriteSignature(VodDetail detail) {
    final parts = <String>[detail.remarks.trim()];
    final flags = detail.flags.isNotEmpty
        ? detail.flags
        : detail.episodes.keys.toList();
    for (final flag in flags) {
      final episodes = detail.episodes[flag] ?? const <Episode>[];
      final last = episodes.isEmpty ? '' : episodes.last.name;
      parts.add('$flag:${episodes.length}:$last');
    }
    return parts.join('|');
  }

  /// 检查收藏是否有更新：按源拉取详情，比对「备注 + 集数/末集名」指纹。
  ///
  /// 首次检查只记录基线；之后指纹变化才标记 [FavoriteItem.hasUpdate]。
  /// 默认 30 分钟内不重复检查，[force] 用于页面上的手动刷新。
  Future<int> checkFavoriteUpdates({bool force = false}) async {
    final scope = _favoriteScopeKey;
    if (favoriteChecking) {
      // 旧检查还在跑但作用域已变：让旧结果失效，允许新档案立即检查。
      if (_lastFavoriteCheckScope == scope) return 0;
      _favoriteCheckGen++;
    }
    if (favorites.isEmpty) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force &&
        _lastFavoriteCheckScope == scope &&
        now - _lastFavoriteCheckAt <
            const Duration(minutes: 30).inMilliseconds) {
      return 0;
    }
    final gen = ++_favoriteCheckGen;
    _lastFavoriteCheckScope = scope;
    favoriteChecking = true;
    notifyListeners();
    // 任务开始时绑定归属：之后每次 await 都按这份归属校验，切档/切订阅即失效。
    final ownerViewer = activeViewerId;
    final ownerSubscription = activeProfileId ?? '';
    // 04B：更新判断改用 B 的剧集基线；旧签名继续落库做兼容展示。
    var followBook = _loadFollowBookFor(ownerViewer, ownerSubscription);
    var followBookDirty = false;
    final sw = Stopwatch()..start();
    final list = List<FavoriteItem>.of(favorites);
    final sites = <String, SourceBean>{
      for (final site in config?.sites ?? const <SourceBean>[]) site.key: site,
    };
    bool stale() =>
        gen != _favoriteCheckGen ||
        _favoriteScopeKey != scope ||
        activeViewerId.value != ownerViewer.value ||
        (activeProfileId ?? '') != ownerSubscription;
    var cursor = 0;
    var found = 0;
    Future<void> worker() async {
      while (cursor < list.length) {
        if (stale()) return;
        final index = cursor++;
        final fav = list[index];
        final site = sites[fav.sourceKey];
        if (site == null || !isSiteUsable(site) || fav.vodId.trim().isEmpty) {
          continue;
        }
        // 后台自动检查只碰 CMS / JS 源：PY / JAR 运行时未安装时，调用会顺带触发
        // 20 MB / 85 MB 的按需下载，不该由一次静默检查发起。手动检查才覆盖全部。
        if (!force && (site.isPySpider || site.isJarSpider)) continue;
        try {
          final detail = await sourceService
              .detail(site, fav.vodId)
              .timeout(const Duration(seconds: 20));
          if (stale() || detail == null) continue;
          final signature = favoriteSignature(detail);
          if (signature.isEmpty) continue;
          // B 的基线只看可信、可看、正片；首次只建基线不算新增。
          var added = false;
          if (!followBookCorrupt) {
            final workId = playbackWorkKey(
              subscriptionKey: ownerSubscription,
              sourceKey: fav.sourceKey,
              vodId: fav.vodId,
            );
            final followWork = _followWorkForDetail(workId, fav, detail);
            final scan = scanFollowUpdates(
              book: followBook,
              work: followWork,
              now: DateTime.now(),
            );
            followBook = scan.book;
            followBookDirty = true;
            added = scan.added.isNotEmpty;
            // 成功详情才更新目录缓存；超时/空详情不会抹掉已知剧集。
            _rememberFollowCatalog(ownerViewer, workId, followWork);
          }
          // FollowBook 不可用时退回旧签名比较，至少保持原有更新提醒。
          final changed =
              !followBookCorrupt && added ||
              (followBookCorrupt &&
                  fav.updateSignature.isNotEmpty &&
                  signature != fav.updateSignature);
          if (changed) found++;
          list[index] = fav.withUpdateCheck(
            signature: signature,
            hasUpdate: changed || fav.hasUpdate,
            updateNote: changed
                ? (detail.remarks.trim().isEmpty
                      ? '剧集有更新'
                      : detail.remarks.trim())
                : fav.updateNote,
          );
        } catch (_) {
          // 源暂时不可用：保留原状态，下次再查。
        }
      }
    }

    final workers = list.length < 3 ? list.length : 3;
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    if (stale()) {
      // 检查期间切了成员/订阅：旧结果不得写入新作用域，也不得占用新档案的节流时间。
      if (gen == _favoriteCheckGen) favoriteChecking = false;
      notifyListeners();
      AppLog.i('favorite', '更新检查丢弃：作用域已变化 gen=$gen');
      return 0;
    }
    // 只回填仍在收藏里的条目的“更新字段”：检查期间的改名、备注、分组与删除
    // 都保留当前值，旧快照不能整条覆盖。
    if (followBookDirty && !followBookCorrupt) {
      // 提交前按原归属重读最新 book，做有范围合并；期间的分组/退订/改名不被覆盖。
      final latest = _loadFollowBookFor(ownerViewer, ownerSubscription);
      if (!followBookCorrupt) {
        final merged = latest.merge(followBook);
        final wrote = await store.writeFollowBookRawForViewer(
          ownerViewer,
          ownerSubscription,
          jsonEncode(merged.toJson()),
        );
        if (!wrote) {
          AppLog.i(
            'favorite',
            'FollowBook 提交失败，保留旧数据 owner=${ownerViewer.value}|$ownerSubscription',
          );
        }
      }
    }
    if (stale()) {
      if (gen == _favoriteCheckGen) favoriteChecking = false;
      notifyListeners();
      AppLog.i('favorite', '更新检查在写入前失效，结果丢弃 gen=$gen');
      return 0;
    }
    final checked = {for (final f in list) f.key: f};
    favorites = favorites.map((f) {
      final hit = checked[f.key];
      if (hit == null) return f;
      return f.withUpdateCheck(
        signature: hit.updateSignature,
        hasUpdate: hit.hasUpdate,
        updateNote: hit.updateNote,
      );
    }).toList();
    _lastFavoriteCheckAt = now;
    favoriteChecking = false;
    await store.saveFavorites(favorites);
    notifyListeners();
    AppLog.i(
      'favorite',
      '更新检查完成 共=${list.length} 新增更新=$found ${sw.elapsedMilliseconds}ms force=$force',
    );
    return found;
  }

  // ---------------------------------------------------------------------------
  // 04B 追剧中心宿主适配：FollowBook 持久化、作品快照与观看状态共用
  // ---------------------------------------------------------------------------

  /// 追剧作用域 = 成员 + 当前订阅；FollowBook 与作品快照都按它隔离。
  String get followScope => '${activeViewerId.value}|${activeProfileId ?? ''}';

  /// 当前订阅的 FollowBook 损坏：加载失败时保留原文并拒绝覆盖。
  bool followBookCorrupt = false;

  /// 读取当前成员+订阅的 FollowBook；损坏时返回空书但标记并保留原文。
  FollowBook loadFollowBook() =>
      _loadFollowBookFor(activeViewerId, activeProfileId ?? '');

  /// 显式绑定成员+订阅读取：异步检查任务在切档后仍读原归属。
  FollowBook _loadFollowBookFor(
    ViewerId viewer,
    String subscriptionId, {
    bool markCorrupt = true,
  }) {
    if (markCorrupt) followBookCorrupt = false;
    final docRaw = store.readFollowBooksDocRawForViewer(viewer);
    if (docRaw == null || docRaw.isEmpty) return FollowBook.empty();
    try {
      final decoded = jsonDecode(docRaw);
      if (decoded is! Map) throw const FormatException('not an object');
      final raw = decoded[subscriptionId];
      if (raw is! String || raw.isEmpty) return FollowBook.empty();
      final payload = jsonDecode(raw);
      if (payload is! Map) throw const FormatException('bad payload');
      return FollowBook.fromJson(Map<String, dynamic>.from(payload));
    } catch (_) {
      if (markCorrupt) followBookCorrupt = true;
      AppLog.i(
        'follow',
        'FollowBook 损坏，保留原文并拒绝覆盖 scope=${viewer.value}|$subscriptionId',
      );
      return FollowBook.empty();
    }
  }

  /// 播放器按会话绑定读取偏好（自动标已看等），不扰动页面级损坏标记。
  FollowBook followBookForSession(ViewerId viewer, String subscriptionId) =>
      _loadFollowBookFor(viewer, subscriptionId, markCorrupt: false);

  /// 年度统计：按成员读取/追加去重后的观看事件。
  List<ViewingEvent> loadViewingEventsForViewer(ViewerId viewer) =>
      ViewingEventStore(store, viewerId: viewer).load();

  Future<bool> recordViewingEvents(
    ViewerId viewer,
    Iterable<ViewingEvent> events, {
    bool notify = true,
  }) async {
    final ok = await ViewingEventStore(store, viewerId: viewer).append(events);
    if (ok && notify) notifyListeners();
    return ok;
  }

  /// 保存当前成员+订阅的 FollowBook；损坏原文不会被静默覆盖。
  Future<bool> persistFollowBook(FollowBook book) async {
    if (followBookCorrupt) return false;
    final ok = await store.writeFollowBookRaw(
      activeProfileId ?? '',
      jsonEncode(book.toJson()),
    );
    if (ok) notifyListeners();
    return ok;
  }

  /// 把当前收藏 + 观看状态 + 历史归一成 B 需要的不可变作品快照。
  ///
  /// 先过滤档案权限；剧集身份只来自本订阅+来源+作品的观看状态键，
  /// 不在刷新时对所有收藏强行拉详情。历史只补一条同集进度，不冒充可信集数。
  List<FollowWork> buildFollowWorks() {
    final subscriptionId = activeProfileId ?? '';
    final watch = EpisodeWatchStateStore(
      store,
      viewerId: activeViewerId,
    ).load();
    final historyByWork = <String, HistoryItem>{};
    for (final item in history) {
      if (item.vodId.isEmpty) continue;
      final workId = playbackWorkKey(
        subscriptionKey: subscriptionId,
        sourceKey: item.sourceKey,
        vodId: item.vodId,
      );
      final prev = historyByWork[workId];
      if (prev == null || item.updatedAt > prev.updatedAt) {
        historyByWork[workId] = item;
      }
    }
    final works = <FollowWork>[];
    for (final fav in favorites) {
      if (!familyAllowsFavorite(fav)) continue;
      final workId = playbackWorkKey(
        subscriptionKey: subscriptionId,
        sourceKey: fav.sourceKey,
        vodId: fav.vodId,
      );
      final episodes = <FollowEpisode>[];
      final seen = <String>{};
      final tokenSeen = <String>{};
      final catalog = _followCatalogFor(activeViewerId, workId);
      final catalogByToken = <String, Map<String, dynamic>>{
        for (final entry in catalog) entry['id'].toString(): entry,
      };
      final watchByToken = <String, EpisodeWatchRecord>{};
      for (final record in watch.values) {
        final token = _followEpisodeTokenOfKey(workId, record.key);
        if (token != null) watchByToken[token] = record;
      }
      for (final record in watch.values) {
        if (!record.key.startsWith('$workId|')) continue;
        final token = _followEpisodeTokenOfKey(workId, record.key);
        final episode = _followEpisodeFromWatchRecord(
          workId,
          record,
          catalogLabel: token == null
              ? null
              : catalogByToken[token]?['label']?.toString(),
        );
        if (episode == null || !seen.add(episode.id)) continue;
        if (token != null) tokenSeen.add(token);
        episodes.add(episode);
      }
      final last = historyByWork[workId];
      if (last != null && last.episodeName.trim().isNotEmpty) {
        final key = episodeStateKeyFor(
          workKey: workId,
          episodeName: last.episodeName,
          episodeIndex: last.episodeIndex,
          versionId: 'unknown',
        );
        if (seen.add(key)) {
          final info = normalizeEpisodeInfo(last.episodeName);
          final token = _followEpisodeTokenOfKey(workId, key);
          if (token != null) tokenSeen.add(token);
          episodes.add((
            id: key,
            label: last.episodeName.trim(),
            order: info.episode,
            regular: !info.isSpecial && info.dateOrdinal == null,
            trusted:
                info.episode != null ||
                info.isSpecial ||
                info.dateOrdinal != null,
            available: true,
            watched: null,
            positionMs: last.positionMs,
            durationMs: last.durationMs,
            lastPlayedAt: DateTime.fromMillisecondsSinceEpoch(last.updatedAt),
            scheduledAt: null,
            estimated: false,
          ));
        }
      }
      // 更新检查成功时缓存的目录：补齐未看的新集（第 17 集），不存播放地址。
      for (final entry in catalog) {
        final token = (entry['id'] ?? '').toString();
        final label = (entry['label'] ?? '').toString().trim();
        if (token.isEmpty || label.isEmpty || !tokenSeen.add(token)) continue;
        final order = (entry['order'] as num?)?.toInt();
        final record = watchByToken[token];
        final watched = record == null
            ? null
            : switch (record.status) {
                EpisodeWatchStatus.watched => true,
                EpisodeWatchStatus.unknown => null,
                _ => false,
              };
        final key = episodeStateKeyFor(
          workKey: workId,
          episodeName: label,
          episodeIndex: order != null ? order - 1 : 0,
          versionId: 'unknown',
        );
        final scheduledAt = (entry['scheduledAt'] as num?)?.toInt();
        episodes.add((
          id: key,
          label: label,
          order: order,
          regular: entry['regular'] != false,
          trusted: entry['trusted'] != false,
          available: true,
          watched: watched,
          positionMs: record?.positionMs ?? 0,
          durationMs: record?.durationMs ?? 0,
          lastPlayedAt: record == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(record.updatedAtMs),
          scheduledAt: scheduledAt == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(scheduledAt),
          estimated: entry['estimated'] == true,
        ));
      }
      episodes.sort(_followEpisodeOrder);
      final remarks = fav.remarks.trim();
      works.add((
        id: workId,
        title: fav.displayTitle,
        subtitle: remarks.isEmpty ? null : remarks,
        ended: _followEndedFromRemarks(remarks),
        episodes: List<FollowEpisode>.unmodifiable(episodes),
      ));
    }
    return List<FollowWork>.unmodifiable(works);
  }

  static int _followEpisodeOrder(FollowEpisode a, FollowEpisode b) {
    final oa = a.order;
    final ob = b.order;
    if (oa != null && ob != null) return oa.compareTo(ob);
    if (oa != null) return -1;
    if (ob != null) return 1;
    return a.label.compareTo(b.label);
  }

  static bool? _followEndedFromRemarks(String remarks) {
    final text = remarks.trim();
    if (text.isEmpty) return null;
    if (text.contains('完结') || text.contains('已完')) return true;
    if (text.contains('全') && text.contains('集')) return true;
    return null;
  }

  /// 从观看状态键还原 B 的剧集：id 用完整状态键，保证与播放器共用同一真值。
  FollowEpisode? _followEpisodeFromWatchRecord(
    String workId,
    EpisodeWatchRecord record, {
    String? catalogLabel,
  }) {
    final rest = record.key.substring(workId.length + 1);
    final separator = rest.lastIndexOf('|v');
    if (separator <= 0) return null;
    final token = rest.substring(0, separator);
    String label;
    int? order;
    var regular = true;
    var trusted = true;
    if (token.startsWith('SP')) {
      final number = RegExp(r'^SP(\d+)').firstMatch(token)?.group(1);
      label = number == null ? '特别篇' : '特别篇 $number';
      regular = false;
    } else if (token.startsWith('D')) {
      label = '第 ${token.substring(1)} 天';
      regular = false;
    } else {
      final match = RegExp(r'^S(\d+|-)?E(\d+)$').firstMatch(token);
      if (match == null) {
        if (!token.startsWith('IDX')) return null;
        final index = int.tryParse(token.substring(3)) ?? 0;
        label = '第${index + 1}集';
        order = index + 1;
        trusted = false;
      } else {
        final season = int.tryParse(match.group(1) ?? '');
        final number = int.tryParse(match.group(2) ?? '') ?? 0;
        label = season != null && season > 1
            ? '第$season季 第$number集'
            : '第$number集';
        order = number;
      }
    }
    final watched = switch (record.status) {
      EpisodeWatchStatus.watched => true,
      EpisodeWatchStatus.unknown => null,
      _ => false,
    };
    final overrideLabel = (catalogLabel ?? '').trim();
    if (overrideLabel.isNotEmpty) label = overrideLabel;
    return (
      id: record.key,
      label: label,
      order: order,
      regular: regular,
      trusted: trusted,
      available: true,
      watched: watched,
      positionMs: record.positionMs,
      durationMs: record.durationMs,
      lastPlayedAt: DateTime.fromMillisecondsSinceEpoch(record.updatedAtMs),
      scheduledAt: null,
      estimated: false,
    );
  }

  /// 观看状态键里的剧集 token（`S1E17` / `SP1` / `D20240510` / `IDX3`）。
  String? _followEpisodeTokenOfKey(String workId, String key) {
    if (!key.startsWith('$workId|')) return null;
    final rest = key.substring(workId.length + 1);
    final separator = rest.lastIndexOf('|v');
    if (separator <= 0) return null;
    return rest.substring(0, separator);
  }

  /// 读取某个作品的轻量目录（只含稳定集标识与标签）。
  List<Map<String, dynamic>> _followCatalogFor(ViewerId viewer, String workId) {
    final raw = store.readFollowCatalogsRawForViewer(viewer);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const [];
      final entry = decoded[workId];
      if (entry is! Map) return const [];
      final episodes = entry['episodes'];
      if (episodes is! List) return const [];
      return [
        for (final item in episodes)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 成功详情刷新后缓存目录；空详情/超时不写，绝不保存播放地址或请求头。
  void _rememberFollowCatalog(ViewerId owner, String workId, FollowWork work) {
    if (work.episodes.isEmpty) return;
    final raw = store.readFollowCatalogsRawForViewer(owner);
    var doc = <String, dynamic>{};
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) doc = Map<String, dynamic>.from(decoded);
      } catch (_) {
        // 损坏目录不阻塞更新检查：整份重建，但只影响目录缓存。
        doc = <String, dynamic>{};
      }
    }
    doc[workId] = {
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
      'episodes': [
        for (final episode in work.episodes)
          {
            'id': episode.id,
            'label': episode.label,
            'order': episode.order,
            'regular': episode.regular,
            'trusted': episode.trusted,
            'scheduledAt': episode.scheduledAt?.millisecondsSinceEpoch,
            'estimated': episode.estimated,
          },
      ],
    };
    if (doc.length > 300) {
      final keys = doc.keys.toList()
        ..sort((a, b) {
          final ua = (doc[a] is Map)
              ? ((doc[a] as Map)['updatedAt'] as num?)?.toInt() ?? 0
              : 0;
          final ub = (doc[b] is Map)
              ? ((doc[b] as Map)['updatedAt'] as num?)?.toInt() ?? 0
              : 0;
          return ua.compareTo(ub);
        });
      for (final key in keys.take(doc.length - 300)) {
        doc.remove(key);
      }
    }
    unawaited(store.writeFollowCatalogsRawForViewer(owner, jsonEncode(doc)));
  }

  /// 追剧中心批量标记：直接写播放器共用的观看状态（不新增第二套真值）。
  ///
  /// 事务语义：任一集写入失败或中途切档，恢复批量前的原始文档并返回 false，
  /// 不留下“写了一半却整批失败”的中间状态。
  Future<bool> applyFollowWatchedChanges(
    String workId,
    Map<String, bool?> changes,
  ) async {
    final owner = activeViewerId;
    final watch = EpisodeWatchStateStore(store, viewerId: owner);
    final existing = watch.load();
    final before = watch.snapshotRaw();
    var ok = true;
    var changed = false;
    for (final entry in changes.entries) {
      final key = entry.key;
      if (!key.startsWith('$workId|')) continue;
      changed = true;
      final duration = existing[key]?.durationMs ?? 0;
      final applied = switch (entry.value) {
        true => await watch.markWatchedManual(key: key, durationMs: duration),
        false => await watch.markUnwatched(key: key, durationMs: duration),
        null => await watch.markUnknown(key: key),
      };
      if (!applied) {
        ok = false;
        break;
      }
    }
    if (changed && (!ok || activeViewerId.value != owner.value)) {
      await watch.restoreRaw(before ?? '');
      return false;
    }
    if (ok) notifyListeners();
    return ok;
  }

  /// 更新检查专用：把详情归一成 B 的作品快照（id 为跨线路稳定的集数标识）。
  FollowWork _followWorkForDetail(
    String workId,
    FavoriteItem fav,
    VodDetail detail,
  ) {
    final episodes = <FollowEpisode>[];
    final seen = <String>{};
    final flags = detail.flags.isNotEmpty
        ? detail.flags
        : detail.episodes.keys.toList();
    for (final flag in flags) {
      final list = detail.episodes[flag] ?? const <Episode>[];
      for (var index = 0; index < list.length; index++) {
        final episode = list[index];
        final info = normalizeEpisodeInfo(episode.name);
        String token;
        int? order;
        var regular = true;
        if (info.isSpecial) {
          token = 'SP${info.episode ?? 0}:${info.season ?? '-'}';
          regular = false;
        } else if (info.dateOrdinal != null) {
          token = 'D${info.dateOrdinal}';
          regular = false;
        } else if (info.episode != null) {
          token = 'S${info.season ?? '-'}E${info.episode}';
          order = info.episode;
        } else {
          token = 'IDX$index';
        }
        final trusted =
            info.episode != null || info.isSpecial || info.dateOrdinal != null;
        if (!seen.add(token)) continue;
        episodes.add((
          id: token,
          label: episode.name.trim().isEmpty
              ? '第${index + 1}集'
              : episode.name.trim(),
          order: order,
          regular: regular,
          trusted: trusted,
          available: true,
          watched: null,
          positionMs: 0,
          durationMs: 0,
          lastPlayedAt: null,
          scheduledAt: null,
          estimated: false,
        ));
      }
    }
    episodes.sort(_followEpisodeOrder);
    final remarks = fav.remarks.trim();
    return (
      id: workId,
      title: fav.displayTitle,
      subtitle: remarks.isEmpty ? null : remarks,
      ended: _followEndedFromRemarks(remarks),
      episodes: List<FollowEpisode>.unmodifiable(episodes),
    );
  }

  /// 打开收藏详情后清除「有更新」标记（指纹已在新值上，不会重复提醒）。
  Future<void> markFavoriteSeen(String key) async {
    final index = favorites.indexWhere((f) => f.key == key && f.hasUpdate);
    if (index < 0) return;
    final fav = favorites[index];
    favorites = List<FavoriteItem>.of(favorites)
      ..[index] = fav.withUpdateCheck(
        signature: fav.updateSignature,
        hasUpdate: false,
        updateNote: fav.updateNote,
      );
    await store.saveFavorites(favorites);
    notifyListeners();
  }

  HistoryItem? historyFor(String sourceKey, String vodId) {
    final key = '$sourceKey|$vodId';
    for (final h in history) {
      if (h.key == key) return h;
    }
    return null;
  }

  Future<void> recordHistory({
    required VodDetail detail,
    required SourceBean? site,
    required String flag,
    required String episodeName,
    required int episodeIndex,
    required String url,
    String rawUrl = '',
    Map<String, String> headers = const {},
    int positionMs = 0,
    int durationMs = 0,
    int totalEpisodes = 0,
    ViewerId? viewerId,
    String? viewerSessionId,
  }) async {
    final key = '${detail.sourceKey}|${detail.id}';
    final episodeToken = '$flag|$episodeName|$episodeIndex';
    if (detail.sourceKey.startsWith('media:')) {
      // 播放会话与令牌只用于本次请求。历史保留能重新获取 PlaybackInfo 的条目路径。
      final entry = Uri.tryParse(rawUrl.isNotEmpty ? rawUrl : url);
      rawUrl =
          entry != null &&
              (entry.scheme == 'http' || entry.scheme == 'https') &&
              entry.host.isNotEmpty &&
              entry.userInfo.isEmpty
          ? '${entry.origin}${entry.path}'
          : '';
      url = rawUrl;
      headers = const {};
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    // 历史是明文落盘的，只记防盗链需要的头；Cookie / Authorization 属于
    // 账号凭据，不能跟着历史一起写出去（网盘线路也不复用历史地址）。
    const safeHeaderKeys = {'referer', 'user-agent', 'origin'};
    final savedHeaders = <String, String>{
      for (final entry in headers.entries)
        if (safeHeaderKeys.contains(entry.key.toLowerCase()))
          entry.key: entry.value,
    };
    final item = HistoryItem(
      key: key,
      name: detail.name,
      updatedAt: now,
      sourceKey: detail.sourceKey,
      sourceName: site?.displayName ?? '',
      vodId: detail.id,
      detailRequestId: detail.detailRequestId,
      pic: detail.cleanPic,
      remarks: detail.remarks,
      flag: flag,
      episodeName: episodeName,
      episodeIndex: episodeIndex,
      url: url,
      rawUrl: rawUrl,
      headers: savedHeaders,
      positionMs: positionMs,
      durationMs: durationMs,
    );
    final runtime = viewerRuntime;
    if (runtime == null) {
      await _writeHistoryItemDirect(item, viewerId ?? activeViewerId);
      return;
    }
    final owner = viewerId ?? runtime.activeViewerId;
    final meta = _historyTargetMeta(
      detail: detail,
      site: site,
      flag: flag,
      episodeIndex: episodeIndex,
      episodeName: episodeName,
    );
    final target = buildPlaybackTarget(
      detail: detail,
      site: site,
      flag: flag,
      episodeIndex: episodeIndex,
      episodeName: episodeName,
      profileId: activeProfileId,
      totalEpisodes: totalEpisodes,
    );
    if (runtime.secondaryWindow) {
      // 子窗口绝不把整份历史（含媒体地址/请求头）写进共享偏好或队列：
      // 只提交该目标的增量进度事件，历史条目由主窗口按映射落盘。
      final sid = viewerSessionId ?? 'child-$now-${++_playbackSessionSeq}';
      final session = await runtime.childSessionFor(
        sessionId: sid,
        viewerId: owner,
        target: target,
        explicitReplay: true,
        authorizationRef: 'ui',
      );
      final binding = _AppPlaybackBinding(
        session: session,
        target: session.target,
        seq: 1,
        viewerId: session.viewerId,
        historyKey: key,
        episodeToken: episodeToken,
      );
      _playbackBindings[key] = binding;
      final decision = await runtime.enqueueChildProgress(
        session: session,
        seq: 1,
        positionMs: positionMs,
        durationMs: durationMs,
        historyKey: key,
        meta: meta,
      );
      if (!decision.accepted) {
        AppLog.w(
          'viewer',
          '子窗口历史进度入队失败：${decision.reason.name} ${decision.message ?? ''}',
        );
      }
      return;
    }
    final ok = await _recordPlaybackOpenViaRuntime(
      runtime: runtime,
      owner: owner,
      target: target,
      item: item,
      historyKey: key,
      meta: meta,
      episodeToken: episodeToken,
      sessionId: viewerSessionId,
    );
    if (!ok) {
      // 运行时校验/落盘不可用时保留只读提示，不用旧快照覆盖历史。
      AppLog.w('viewer', '主窗口历史写入失败（未覆盖现有历史）');
    }
  }

  Future<void> _writeHistoryItemDirect(
    HistoryItem item,
    ViewerId viewer,
  ) async {
    final ok = await applyProgressToHistory(
      store: store,
      viewerId: viewer,
      targetKey: '',
      positionMs: item.positionMs,
      durationMs: item.durationMs,
      updatedAtMs: item.updatedAt,
      eventId: 'local:${item.key}:${item.updatedAt}',
      fullItem: item,
      keepLimit: _historyKeepLimit,
    );
    if (ok) _reloadActiveHistoryFromStore(viewer);
  }

  Future<void> _updateHistoryProgressDirect(
    ViewerId viewer,
    String key,
    int positionMs,
    int durationMs,
    int now, {
    String? episodeToken,
    required bool notify,
  }) async {
    final ok = await updateHistoryProgressInStore(
      store: store,
      viewerId: viewer,
      historyKey: key,
      positionMs: positionMs,
      durationMs: durationMs,
      updatedAtMs: now,
      eventId: 'local-progress:$key:$now',
      keepLimit: _historyKeepLimit,
      expectedEpisodeToken: episodeToken,
    );
    if (ok) _reloadActiveHistoryFromStore(viewer, notify: notify);
  }

  Future<void> updateHistoryProgress(
    String key,
    int positionMs,
    int durationMs, {
    ViewerId? viewerId,
    String? episodeToken,
    bool notify = true,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final requestedViewer = viewerId ?? activeViewerId;
    final runtime = viewerRuntime;
    if (runtime == null) {
      await _updateHistoryProgressDirect(
        requestedViewer,
        key,
        positionMs,
        durationMs,
        now,
        episodeToken: episodeToken,
        notify: notify,
      );
      return;
    }
    final binding = _playbackBindings[key];
    final bindingMatches =
        binding != null &&
        // 显式传入成员时必须与绑定一致；未传成员（旧调用/子窗晚回调）沿用绑定归属。
        (viewerId == null || binding.viewerId == viewerId) &&
        (episodeToken == null || binding.episodeToken == episodeToken);
    if (runtime.secondaryWindow) {
      if (!bindingMatches) {
        // 不再用整表快照兜底：缺少匹配会话绑定时宁可不写，也不覆盖主窗口新数据。
        AppLog.w('viewer', '子窗口缺少匹配的播放会话绑定，跳过历史进度写入');
        return;
      }
      binding.seq++;
      final decision = await runtime.enqueueChildProgress(
        session: binding.session,
        seq: binding.seq,
        positionMs: positionMs,
        durationMs: durationMs,
        historyKey: key,
      );
      if (!decision.accepted && decision.message != 'alreadyQueued') {
        AppLog.w(
          'viewer',
          '子窗口进度入队失败：${decision.reason.name} ${decision.message ?? ''}',
        );
      }
      return;
    }
    if (bindingMatches) {
      binding.seq++;
      final decision = await runtime.submitMainProgress(
        session: binding.session,
        seq: binding.seq,
        positionMs: positionMs,
        durationMs: durationMs,
      );
      if (decision.accepted ||
          decision.reason == MergeReason.duplicateIgnored) {
        _reloadActiveHistoryFromStore(binding.viewerId, notify: notify);
      } else if (decision.message == 'historyPersistFailed') {
        AppLog.w('viewer', '主窗口历史进度写入失败');
      }
      return;
    }
    await _updateHistoryProgressDirect(
      requestedViewer,
      key,
      positionMs,
      durationMs,
      now,
      episodeToken: episodeToken,
      notify: notify,
    );
  }

  /// 合并两份墓碑：同一个 key 保留版本更新的一个；清空版本取更新的一方。
  static HistoryTombstones _mergeTombstones(
    HistoryTombstones a,
    HistoryTombstones b,
  ) {
    final deleted = Map<String, String>.from(a.deletedVersions);
    for (final entry in b.deletedVersions.entries) {
      final existing = deleted[entry.key];
      if (existing == null ||
          HistorySyncVersion.compare(entry.value, existing) > 0) {
        deleted[entry.key] = entry.value;
      }
    }
    final clearA = a.clearVersion;
    final clearB = b.clearVersion;
    String? clear;
    if (clearA == null) {
      clear = clearB;
    } else if (clearB == null) {
      clear = clearA;
    } else {
      clear = HistorySyncVersion.compare(clearA, clearB) >= 0 ? clearA : clearB;
    }
    return HistoryTombstones(deletedVersions: deleted, clearVersion: clear);
  }

  /// 一条历史是否不该被墓碑挡住（供备份还原过滤用）。
  static bool _survivesTombstones(
    HistoryItem item,
    HistoryTombstones tombstones,
  ) {
    final version = HistorySyncVersion.of(
      updatedAt: item.updatedAt,
      eventId: 'local:${item.key}',
    );
    final tomb = tombstones.deletedVersions[item.key];
    if (tomb != null && HistorySyncVersion.compare(version, tomb) <= 0) {
      return false;
    }
    final clear = tombstones.clearVersion;
    if (clear != null && HistorySyncVersion.compare(version, clear) <= 0) {
      return false;
    }
    return true;
  }

  Future<void> removeHistory(String key) async {
    history = history.where((h) => h.key != key).toList();
    // 留墓碑：否则独立播放器窗口 / 导入的旧备份会把这条记录带回来。
    final now = DateTime.now().millisecondsSinceEpoch;
    historyTombstones = HistoryTombstones(
      deletedVersions: {
        ...historyTombstones.deletedVersions,
        key: HistorySyncVersion.of(updatedAt: now, eventId: 'delete:$key:$now'),
      },
      clearVersion: historyTombstones.clearVersion,
    );
    await store.saveHistory(history);
    await store.saveHistoryTombstones(historyTombstones);
    notifyListeners();
  }

  Future<void> clearHistory() async {
    history = [];
    // 清空是全局墓碑：版本早于它的历史一律不再接受。
    final now = DateTime.now().millisecondsSinceEpoch;
    historyTombstones = HistoryTombstones(
      deletedVersions: historyTombstones.deletedVersions,
      clearVersion: HistorySyncVersion.of(
        updatedAt: now,
        eventId: 'clear:$now',
      ),
    );
    await store.saveHistory(history);
    await store.saveHistoryTombstones(historyTombstones);
    notifyListeners();
  }

  /// 把外部历史（另一台设备 / 独立窗口 / 备份）合并进本地，遵守墓碑规则。
  ///
  /// 返回实际被采纳的事件数；0 表示本地已是最新（不会产生多余写盘）。
  Future<int> mergeExternalHistory(
    Iterable<HistorySyncEvent> events, {
    int keepLimit = 200,
  }) async {
    final result = mergeHistory(
      current: history,
      incoming: events,
      deletedVersions: historyTombstones.deletedVersions,
      clearVersion: historyTombstones.clearVersion,
      keepLimit: keepLimit,
    );
    if (result.accepted == 0) return 0;
    history = result.items;
    historyTombstones = HistoryTombstones(
      deletedVersions: result.deletedVersions,
      clearVersion: result.clearVersion,
    );
    await store.saveHistory(history);
    await store.saveHistoryTombstones(historyTombstones);
    notifyListeners();
    return result.accepted;
  }

  Future<void> addSearchKeyword(String keyword) async {
    final k = keyword.trim();
    if (k.isEmpty) return;
    searchHistory = [
      k,
      ...searchHistory.where((e) => e != k),
    ].take(30).toList();
    await store.saveSearchHistory(searchHistory);
    notifyListeners();
  }

  Future<void> clearSearchHistory() async {
    searchHistory = [];
    await store.saveSearchHistory(searchHistory);
    notifyListeners();
  }

  /// 跳转到搜索页并搜索该片名（详情页相关推荐 / 演职员共用）。
  ///
  /// [siteKey] 非空时搜索页只查这一个站点（点播页「仅搜索当前站点」用）；
  /// 为空时搜全部源，并且不会继承搜索框里手工置顶的源。
  void requestSearch(String keyword, {String? siteKey}) {
    final k = keyword.trim();
    if (k.isEmpty) return;
    pendingSearchKeyword = k;
    pendingSearchSiteKey = siteKey;
    pendingSearchSeq++;
    notifyListeners();
  }

  Future<void> setAssrtToken(String token) async {
    assrtToken = token.trim();
    await store.setAssrtToken(assrtToken);
    notifyListeners();
  }

  Future<void> setCustomSubtitleApis(String text) async {
    customSubtitleApis = text.trim();
    await store.setCustomSubtitleApis(customSubtitleApis);
    notifyListeners();
  }

  /// 保存自定义直播 UA 设置，并立刻登记到静态策略（LiveService 与中继都读它）。
  Future<void> setLiveUaPolicy(LiveUaPolicy policy) async {
    liveUaPolicy = policy;
    LiveUaPolicy.current = policy;
    await store.saveLiveUaPolicyJson(policy.toJsonString());
    notifyListeners();
  }

  /// 设置中手动添加的第三方播放器（按路径去重，id 用于推断起播参数）。
  List<ExternalPlayer> get customExternalPlayers {
    final out = <ExternalPlayer>[];
    final seen = <String>{};
    for (final entry in playerSettings.externalPlayers) {
      final path = entry.path.trim();
      if (path.isEmpty || !seen.add(path.toLowerCase())) continue;
      final name = entry.name.trim();
      out.add(
        ExternalPlayer(
          id: externalPlayerKind(path),
          name: name.isEmpty ? externalPlayerDisplayName(path) : name,
          path: path,
          isCustom: true,
        ),
      );
    }
    return out;
  }

  Future<void> setCustomExternalPlayers(List<ExternalPlayerEntry> entries) =>
      setPlayerSettings(playerSettings.copyWith(externalPlayers: entries));

  Future<void> setDanmakuSettings(DanmakuSettings settings) async {
    danmakuSettings = settings;
    await store.saveDanmakuSettingsJson(settings.toJsonString());
    notifyListeners();
  }

  Future<void> setContentFilter(ContentFilterSettings settings) async {
    contentFilter = settings;
    await store.saveContentFilterJson(settings.toJsonString());
    notifyListeners();
  }

  // 功能页快捷开关、下载页和实际播放统一读取当前成员的设置。旧版设备开关
  // 只作为默认档案首次使用的兼容值，不能替其他成员开启流量消耗。
  DownloadSettings downloadSettingsFor(ViewerId viewer) {
    final raw = store.readRawMeta(DownloadSettingsStore.keyFor(viewer.value));
    if (raw != null && raw.isNotEmpty) {
      try {
        return DownloadSettings.fromJson(
          jsonDecode(raw) as Map<String, dynamic>,
        );
      } catch (_) {
        return const DownloadSettings();
      }
    }
    if (viewer.isDefaultMember && playerSettings.preloadNext) {
      return const DownloadSettings(
        prefetch: PrefetchSettings(mode: PrefetchMode.next, wifiOnly: false),
      );
    }
    return const DownloadSettings();
  }

  bool get preloadEnabled =>
      downloadSettingsFor(activeViewerId).prefetch.enabled;

  Future<void> setPreloadEnabled(bool value) async {
    final member = activeViewerId;
    final settings = downloadSettingsFor(member);
    final existing = store.readRawMeta(
      DownloadSettingsStore.keyFor(member.value),
    );
    final updated = settings.copyWith(
      prefetch: settings.prefetch.copyWith(
        mode: value
            ? (settings.prefetch.enabled
                  ? settings.prefetch.mode
                  : PrefetchMode.next)
            : PrefetchMode.off,
        // 快捷开关沿用旧版的不限网络行为，已有的用户限制不能被覆盖。
        wifiOnly: existing == null ? false : settings.prefetch.wifiOnly,
      ),
    );
    if (!await DownloadSettingsStore().save(member.value, updated)) return;
    if (member.isDefaultMember) {
      await setPlayerSettings(playerSettings.copyWith(preloadNext: value));
    } else {
      notifyListeners();
    }
  }

  Future<void> setPlayerSettings(PlayerSettings settings) async {
    final shrinkCache = settings.streamCacheMb < playerSettings.streamCacheMb;
    final jsPoolChanged = settings.jsWorkerPool != playerSettings.jsWorkerPool;
    final keepHostsChanged =
        settings.keepSpiderHosts != playerSettings.keepSpiderHosts;
    final magnetDirChanged =
        settings.magnetDownloadDir != playerSettings.magnetDownloadDir;
    playerSettings = settings;
    await store.savePlayerSettings(settings);
    if (shrinkCache) {
      unawaited(LocalRelay.instance.trimStreamCache(rescan: true));
    }
    if (jsPoolChanged) {
      sourceService.js.setWorkerCount(settings.jsWorkerPool ? 3 : 1);
    }
    if (keepHostsChanged) {
      sourceService.jar.setKeepHostsWarm(settings.keepSpiderHosts);
      sourceService.jar.setServePoolSize(settings.spiderPoolSize);
    }
    if (magnetDirChanged) {
      torrentPlay?.setDownloadDir(settings.magnetDownloadDir);
    }
    notifyListeners();
  }

  /// 迅雷云盘账号密码登录（只保存令牌，不保存密码）。
  ///
  /// 返回 [XunleiLoginStep]：`success` 表示已拿到令牌；`needSms` 表示触发了
  /// 迅雷安全验证，需要继续走 [sendXunleiSms] / [completeXunleiSmsLogin]。
  Future<XunleiLoginStep> loginXunlei({
    required String username,
    required String password,
  }) => xunleiCloudService.loginWithPassword(
    username: username,
    password: password,
  );

  Future<XunleiLoginStep> sendXunleiSms(String mobile) =>
      xunleiCloudService.sendSms(mobile: mobile);

  Future<XunleiAccount> completeXunleiSmsLogin({
    required String mobile,
    required String code,
    required String creditKey,
    required String smsToken,
  }) => xunleiCloudService.loginWithSms(
    mobile: mobile,
    code: code,
    creditKey: creditKey,
    smsToken: smsToken,
  );

  /// 用已有 refresh_token 登录，不需要密码和短信验证。
  Future<XunleiAccount> loginXunleiWithRefreshToken(String refreshToken) =>
      xunleiCloudService.loginWithRefreshToken(refreshToken);

  Future<void> logoutXunlei() => xunleiCloudService.logout();

  Future<void> setXunleiEnabled(bool enabled) =>
      xunleiCloudService.setEnabled(enabled);

  /// 保存并立即应用内置代理；常驻 JVM 只在启动时读代理属性，需要重开进程池。
  Future<void> setProxy(ProxyConfig next) async {
    if (next == proxy) return;
    proxy = next;
    await store.setProxyJson(next.toJsonString());
    await _applyEffectiveProxy();
    notifyListeners();
  }

  /// 决定「到底走哪个代理」：
  ///
  ///   1. 手动代理（设置里填了地址端口）优先；
  ///   2. 否则用「跟随系统代理 / 直连」的开关（默认直连）。
  Future<void> _applyEffectiveProxy() async {
    final source = proxy.valid
        ? '手动代理'
        : (proxy.followSystem ? '跟随系统代理' : '直连');
    await ProxyRuntime.instance.apply(proxy);
    await sourceService.jar.resetForNetworkChange();
    AppLog.i('proxy', '生效代理：$source → ${ProxyRuntime.instance.summary}');
  }

  /// 本集应使用的跳过设置（本集记录 → 同资源最近一次设置）。
  SkipResolved? skipFor(String resource, String episode) =>
      resolveSkip(skipSegments, resource, episode);

  /// 保存 / 清除整个资源的跳过设置（两项都为 0 即清除该资源全部记录）。
  Future<void> saveSkipSegment({
    required String resource,
    required String episode,
    required int intro,
    required int outro,
    String label = '',
  }) async {
    skipSegments = putResourceSkipRecord(
      skipSegments,
      resource,
      episode,
      SkipSegment(intro: intro, outro: outro),
      label: label,
    );
    await store.saveSkipSegments(skipSegments);
    notifyListeners();
  }

  /// 导出全部跳过记录（JSON，可跨设备分享）。
  String skipSegmentsJson() => jsonEncode({
    for (final entry in skipSegments.entries) entry.key: entry.value.toJson(),
  });

  /// 导入跳过记录；同键以导入文件为准，其余保留。
  Future<int> importSkipSegmentsJson(String text) async {
    final decoded = jsonDecode(text);
    if (decoded is! Map) throw AppException('片头片尾文件格式不正确');
    final incoming = <String, SkipRecord>{};
    for (final entry in decoded.entries) {
      final record = normalizeSkipRecord(entry.value);
      if (record == null) continue;
      incoming[entry.key.toString()] = record;
    }
    if (incoming.isEmpty) return 0;
    skipSegments = {...skipSegments, ...incoming};
    await store.saveSkipSegments(skipSegments);
    notifyListeners();
    return incoming.length;
  }

  Future<void> clearSkipSegments() async {
    skipSegments = {};
    await store.saveSkipSegments(skipSegments);
    notifyListeners();
  }

  void _syncDriveTokens() {
    driveTokens
      ..clear()
      ..addEntries(
        driveAccounts.entries
            .where((e) => e.value.cookie.trim().isNotEmpty)
            // 确认访客态的凭据不能注入：只会让蜘蛛返回 404 / 空数据，应该走
            // 登录 / 重新粘贴重来。哔哩不在此列 —— 它的 Cookie 是画质增强，
            // 过期 Cookie 只会降画质，filter 掉反而连 360P 的登录态也没有了。
            .where((e) => !_isGuestCredential(e.key, e.value.extra['guest']))
            .map((e) => MapEntry(e.key, e.value.cookie.trim())),
      );
    if (xunleiCloudService.account.loggedIn) {
      final xl = xunleiCloudService.account;
      driveTokens['thunder'] = jsonEncode({
        'accessToken': xl.accessToken.trim(),
        'refreshToken': xl.refreshToken.trim(),
        'tokenType': xl.tokenType.trim().isEmpty
            ? 'Bearer'
            : xl.tokenType.trim(),
        'userId': xl.userId.trim(),
        'deviceId': xl.deviceId.trim(),
        'expireTime': xl.expiresAt,
        'peerId': xl.peerId.trim(),
      });
    }
    // 只记 provider 名，绝不把 Cookie 写进日志；下一份日志可直接判断
    // 「没登录」到底是凭据层没注入，还是壳层没读到。
    AppLog.i('drive', '凭据已注入蜘蛛 provider=${driveTokens.keys.toList()}');
  }

  /// 该凭据是否已被在线探测判为访客态（不能注入蜘蛛）。
  ///
  /// 115 同样是硬门槛（UID / CID / SEID 缺一或过期都取不到流），一并过滤；
  /// 哔哩是可选增强，**永远不丢**，否则用户配好的 Cookie 会被一次风控探测误清。
  static bool _isGuestCredential(String provider, String? guest) {
    if (guest != 'true') return false;
    return provider == 'quark' ||
        provider == 'uc' ||
        provider == 'baidu' ||
        provider == '115';
  }

  bool hasDriveAccount(String provider) {
    final account = driveAccounts[provider];
    if (account == null) return false;
    if (_isGuestCredential(provider, account.extra['guest'])) return false;
    return account.cookie.trim().isNotEmpty;
  }

  /// 该 Cookie 是否属于「可选增强」：没有也能播，只是画质 / 可用性受限。
  ///
  /// 哔哩哔哩就是这种：不登录照样能取到 360P / 480P 的 `durl`，配上 Cookie
  /// 才有高清与大会员画质。所以缺它时**不能**弹登录窗、也不能阻断播放。
  static bool isOptionalDriveProvider(String provider) => provider == 'bili';

  /// 供 JS 蜘蛛 `local` 读取的种子键（wex 系 jar 的 SharedPreferences 同义位置）。
  Map<String, String> get driveLocalSeed {
    final seed = <String, String>{};
    final ucTv = driveAccounts['uc']?.extra;
    if (ucTv != null) {
      final token = (ucTv['uctvToken'] ?? '').trim();
      final device = (ucTv['uctvDeviceId'] ?? '').trim();
      if (token.isNotEmpty) seed['Wex_ucpan_token'] = token;
      if (device.isNotEmpty) seed['Wex_ucpan_device_id'] = device;
    }
    final baiduUid = (driveAccounts['baidu']?.extra['baiduUid'] ?? '').trim();
    if (baiduUid.isNotEmpty) seed['baidu_user_id'] = baiduUid;
    return seed;
  }

  /// 播放 / 取流时网盘凭据疑似失效（如夸克 download 404）：按需刷新会话再重试。
  /// 对齐 winbox：蜘蛛只在 init 读一次 cookie，旧 `__puus` 必须由 `/member` 补发。
  Future<void> refreshDriveSession(String provider) async {
    if (!_refreshableProviders.contains(provider)) return;
    AppLog.i('drive', '刷新网盘会话 provider=$provider');
    await _refreshDriveSession(provider);
  }

  /// 支持在线探测登录态的 provider（其余只有 Cookie 文本，没有校验接口）。
  static const _refreshableProviders = <String>{
    'quark',
    'uc',
    'baidu',
    '115',
    'bili',
  };

  /// 探测夸克 / UC / 百度 / 115 / 哔哩登录态：吸收响应下发的新 Cookie；若确认是
  /// 访客态则标记 `extra.guest=true`，让 `hasDriveAccount` / `_syncDriveTokens`
  /// 把这条凭据当成「未登录」——否则蜘蛛会拿着访客 Cookie 去取流，只回空数据。
  Future<void> _refreshDriveSession(String provider) async {
    if (_refreshingDriveSessions.contains(provider)) return;
    final account = driveAccounts[provider];
    final cookie = account?.cookie.trim() ?? '';
    if (account == null || cookie.isEmpty) return;
    final label = switch (provider) {
      'quark' => '夸克',
      'uc' => 'UC',
      '115' => '115',
      'bili' => '哔哩哔哩',
      _ => '百度',
    };
    _refreshingDriveSessions.add(provider);
    try {
      final result = switch (provider) {
        'quark' => await refreshQuarkSession(cookie),
        'uc' => await refreshUcSession(cookie),
        '115' => await refreshPan115Session(cookie),
        'bili' => await refreshBiliSession(cookie),
        _ => await refreshBaiduSession(cookie),
      };
      final wasGuest = account.extra['guest'] == 'true';
      if (result.valid == false) {
        AppLog.w('drive', '$label会话判定为访客态（这条凭据不会再注入蜘蛛）');
        if (!wasGuest) {
          final next = account.copyWith(
            extra: {...account.extra, 'guest': 'true'},
          );
          driveAccounts = {...driveAccounts, provider: next};
          _syncDriveTokens();
          LocalRelay.instance.clearPlaySession(provider);
          await store.saveDriveAccounts(driveAccounts);
          notifyListeners();
          unawaited(sourceService.jar.resetDriveState());
        }
        return;
      }
      // 网络异常（valid=null）时保持现状，避免把访客态误清成已登录。
      if (result.valid != true) return;
      // 确认登录成功：合并新 Cookie、清掉访客标记。
      final extra = {...account.extra}..remove('guest');
      final uidChanged =
          provider == 'baidu' &&
          result.userId.isNotEmpty &&
          account.extra['baiduUid'] != result.userId;
      if (provider == 'baidu' && result.userId.isNotEmpty) {
        extra['baiduUid'] = result.userId;
      }
      if (result.changed || wasGuest || uidChanged) {
        final next = account.copyWith(
          cookie: result.changed ? result.cookie : account.cookie,
          extra: extra,
          updatedAt: result.changed
              ? DateTime.now().millisecondsSinceEpoch
              : null,
        );
        driveAccounts = {...driveAccounts, provider: next};
        _syncDriveTokens();
        LocalRelay.instance.clearPlaySession(provider);
        await store.saveDriveAccounts(driveAccounts);
        notifyListeners();
        unawaited(sourceService.jar.resetDriveState());
        AppLog.i(
          'drive',
          '$label会话已更新${result.changed ? '（吸收新 __puus）' : '（清访客标记）'}',
        );
      }
    } finally {
      _refreshingDriveSessions.remove(provider);
    }
  }

  Future<void> saveDriveAccount(
    String provider,
    String cookie, {
    String? username,
    Map<String, String>? extra,
  }) async {
    final previous = driveAccounts[provider];
    // 重新扫码 / 重新粘贴的是一条全新凭据，不能继承上一条的「访客态」标记：
    // 否则 _syncDriveTokens 会继续把它过滤掉，刚登录完蜘蛛仍提示未配置 Cookie。
    // 登录态由后面的 _refreshDriveSession 重新判定（判定为访客会再次打标记）。
    final merged = <String, String>{
      ...(extra ?? previous?.extra ?? const <String, String>{}),
    }..remove('guest');
    final account = DriveAccount(
      provider: provider,
      cookie: cookie.trim(),
      username: (username ?? previous?.username ?? '').trim(),
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      extra: merged,
    );
    if (account.cookie.isEmpty && (account.extra.isEmpty)) {
      throw AppException('登录凭据为空');
    }
    driveAccounts = {...driveAccounts, provider: account};
    _syncDriveTokens();
    LocalRelay.instance.clearPlaySession(provider);
    await store.saveDriveAccounts(driveAccounts);
    notifyListeners();
    unawaited(_exportToCatSources());
    AppLog.i(
      'drive',
      '保存网盘账号 provider=$provider user=${shorten(account.username, 40)}',
    );
    if (_refreshableProviders.contains(provider)) {
      unawaited(_refreshDriveSession(provider));
    }
    if (provider == 'thunder' &&
        cookie.trim().isNotEmpty &&
        xunleiCloudService.account.refreshToken.trim() != cookie.trim()) {
      unawaited(
        xunleiCloudService
            .loginWithRefreshToken(cookie.trim())
            .catchError((_) => xunleiCloudService.account),
      );
    }
  }

  Future<void> removeDriveAccount(String provider) async {
    driveAccounts = {...driveAccounts}..remove(provider);
    _syncDriveTokens();
    LocalRelay.instance.clearPlaySession(provider);
    await store.saveDriveAccounts(driveAccounts);
    notifyListeners();
    unawaited(_exportToCatSources());
    AppLog.i('drive', '移除网盘账号 provider=$provider');
    if (provider == 'thunder' && xunleiCloudService.account.loggedIn) {
      unawaited(xunleiCloudService.logout().catchError((_) {}));
    }
  }

  /// 把 App 的网盘凭据写进所有猫源的 `default.db.json`。
  ///
  /// 猫源 `/website` 配置页与猫源播放链路都读这份文件；不写的话「软件面板里登录了，
  /// 猫源配置中心仍显示未登录 / 猫源播放也不生效」。
  Future<void> _exportToCatSources() async {
    for (final site in config?.sites ?? const <SourceBean>[]) {
      final id = _catSourceId(site);
      if (id == null) continue;
      await CatConfigBridge.writeCookies(id, driveTokens);
    }
  }

  /// 猫源站点 → 猫源 id（`nodecat://<id>/spider/...`）；不是猫源返回 null。
  static String? _catSourceId(SourceBean site) {
    final uri = Uri.tryParse(site.api);
    if (uri == null || uri.scheme != 'nodecat') return null;
    final id = uri.host.trim();
    return id.isEmpty ? null : id;
  }

  /// 从猫源 `default.db.json` 导入网盘凭据（猫源 `/website` 里刚登录的）。
  ///
  /// 导入后经 `_syncDriveTokens` → `SpiderEnv.sync` 落到 jar 系蜘蛛的文件通道，
  /// 于是「猫源配置中心配的」也能被 jar 源（wex / 玩偶等）读到。
  /// 只在 cookie 与当前不同才写，避免无谓的会话校验与写盘。
  Future<void> importCatCookies(String catId) async {
    final cookies = await CatConfigBridge.readCookies(catId);
    for (final entry in cookies.entries) {
      final current = (driveAccounts[entry.key]?.cookie ?? '').trim();
      if (current == entry.value) continue;
      try {
        await saveDriveAccount(entry.key, entry.value);
      } catch (e) {
        AppLog.w('drive', '导入猫源凭据失败 provider=${entry.key}：$e');
      }
    }
  }

  /// 启动时对齐一次：猫源有而 App 没有的凭据补进来（把猫源配置接到 jar 源）。
  ///
  /// App 已有的凭据不动（它会在下次保存时导出到猫源），避免启动就用猫源的旧会话
  /// 覆盖用户在面板里刚登录的那一份。
  Future<void> syncCatCookiesOnStart() async {
    for (final site in config?.sites ?? const <SourceBean>[]) {
      final id = _catSourceId(site);
      if (id == null) continue;
      final cookies = await CatConfigBridge.readCookies(id);
      for (final entry in cookies.entries) {
        if ((driveAccounts[entry.key]?.cookie ?? '').trim().isNotEmpty) {
          continue;
        }
        try {
          await saveDriveAccount(entry.key, entry.value);
        } catch (e) {
          AppLog.w('drive', '启动导入猫源凭据失败 provider=${entry.key}：$e');
        }
      }
    }
  }

  /// 新增 / 编辑 WebDAV 服务器（保存后刷新设置页与列表）。
  Future<DavServer> saveDavServer(DavServer server) async {
    final saved = await davService.save(server);
    notifyListeners();
    return saved;
  }

  Future<void> removeDavServer(String id) async {
    await davService.remove(id);
    notifyListeners();
  }

  // ---- 多端同步 ----

  /// 打包当前的历史 / 收藏 / 片头片尾 / 订阅自定义名称（WebDAV 与局域网共用）。
  SyncBundle buildSyncBundle() => SyncBundle(
    exportedAt: DateTime.now().millisecondsSinceEpoch,
    deviceName: syncDeviceName,
    history: HistorySyncSnapshot.fromItems(
      history,
      deletedVersions: historyTombstones.deletedVersions,
      clearVersion: historyTombstones.clearVersion,
    ),
    favorites: favorites,
    skips: skipSegments,
    profileNames: profileNameRecordsOf(profiles),
  );

  /// 合并另一台设备的数据包。
  Future<SyncMergeReport> applySyncBundle(SyncBundle bundle) async {
    final historyAccepted = await mergeExternalHistory(
      historyEventsOf(bundle.history),
    );
    final mergedFavorites = mergeSyncFavorites(favorites, bundle.favorites);
    final mergedSkips = mergeSyncSkips(skipSegments, bundle.skips);
    // 只改订阅名称，不重新拉取 / 解析订阅内容；对端独有的订阅不会在这里导入。
    final mergedNames = applyProfileNames(profiles, bundle.profileNames);
    var wrote = false;
    if (mergedFavorites.changed > 0) {
      favorites = mergedFavorites.items;
      await store.saveFavorites(favorites);
      wrote = true;
    }
    if (mergedSkips.changed > 0) {
      skipSegments = mergedSkips.items;
      await store.saveSkipSegments(skipSegments);
      wrote = true;
    }
    if (mergedNames.touched > 0) {
      profiles = mergedNames.items;
      await _persistProfiles();
      wrote = true;
    }
    if (wrote) notifyListeners();
    AppLog.i(
      'sync',
      '合并同步包「${bundle.deviceName}」：历史 $historyAccepted · '
          '收藏 ${mergedFavorites.changed} · 片头片尾 ${mergedSkips.changed} · '
          '订阅名称 ${mergedNames.renamed}',
    );
    return SyncMergeReport(
      historyAccepted: historyAccepted,
      favoritesChanged: mergedFavorites.changed,
      skipsChanged: mergedSkips.changed,
      profileNamesChanged: mergedNames.renamed,
      remoteDevice: bundle.deviceName,
    );
  }

  Future<void> saveSyncSettings(SyncSettings next) async {
    final token = next.lanToken.trim();
    syncSettings = next.copyWith(
      remotePath: SyncSettings.normalizeRemotePath(next.remotePath),
      lanToken: token.isEmpty ? newSyncPairingToken() : token,
    );
    await store.saveSyncSettings(syncSettings);
    notifyListeners();
  }

  /// WebDAV 双向同步：拉取远端 → 合并到本地 → 把合并结果写回远端。
  Future<SyncMergeReport> syncViaWebDav({
    required String serverId,
    String? remotePath,
  }) async {
    final server = davService.byId(serverId);
    if (server == null) {
      throw AppException('请选择 WebDAV 服务器');
    }
    final path = SyncSettings.normalizeRemotePath(
      remotePath ?? syncSettings.remotePath,
    );
    // 记下实际请求的服务器与路径，用户反馈「同步失败」时日志能直接定位。
    AppLog.i('sync', 'WebDAV 同步开始：${server.url} → $path');
    try {
      var report = const SyncMergeReport();
      final remoteText = await davService.getText(serverId, path);
      if (remoteText != null && remoteText.trim().isNotEmpty) {
        Map<String, dynamic>? decoded;
        try {
          final raw = jsonDecode(remoteText);
          if (raw is Map) decoded = Map<String, dynamic>.from(raw);
        } catch (_) {
          decoded = null;
        }
        if (decoded == null) {
          throw AppException('远端同步文件不是合法 JSON（$path）');
        }
        report = await applySyncBundle(SyncBundle.fromJson(decoded));
      }
      final merged = buildSyncBundle();
      await davService.putText(serverId, path, jsonEncode(merged.toJson()));
      final now = DateTime.now().millisecondsSinceEpoch;
      syncSettings = syncSettings.copyWith(
        davServerId: serverId,
        remotePath: path,
        lastSyncAt: now,
      );
      await store.saveSyncSettings(syncSettings);
      notifyListeners();
      AppLog.i('sync', 'WebDAV 同步完成：$path');
      return report.copyWith(pushed: true);
    } catch (e) {
      AppLog.w('sync', 'WebDAV 同步失败（${server.url} → $path）：$e');
      rethrow;
    }
  }

  /// 局域网双向同步：拉取对端 → 合并 → 把合并结果推回对端。
  Future<SyncMergeReport> syncViaLan({
    required String baseUrl,
    required String token,
  }) async {
    final base = normalizeLanBase(baseUrl);
    if (base.isEmpty) throw AppException('请填写对方设备地址');
    final code = token.trim();
    if (code.isEmpty) throw AppException('请填写配对码');
    final query = 'token=${Uri.encodeQueryComponent(code)}';
    final remote = await LanClient.getJson(
      '$base/sync?$query',
      timeout: const Duration(seconds: 15),
    );
    final bundle = SyncBundle.fromJson(remote);
    final report = await applySyncBundle(bundle);
    final merged = buildSyncBundle();
    final reply = await LanClient.postJson(
      '$base/sync?$query',
      merged.toJson(),
      timeout: const Duration(seconds: 25),
    );
    // 对端在收到我们的数据后可能又合并出新结果，再应用一次即可两端一致。
    final replyBundle = reply['bundle'];
    if (replyBundle is Map) {
      await applySyncBundle(
        SyncBundle.fromJson(Map<String, dynamic>.from(replyBundle)),
      );
    }
    syncSettings = syncSettings.copyWith(
      lastSyncAt: DateTime.now().millisecondsSinceEpoch,
    );
    await store.saveSyncSettings(syncSettings);
    notifyListeners();
    AppLog.i('sync', '局域网同步完成：$base');
    return report.copyWith(remoteDevice: bundle.deviceName);
  }

  Future<int> startLanSyncServer() async {
    final port = await lanServer.start();
    _lanServerRunning = true;
    // 端口可用后立刻进入「被动就绪」：只应答别人的流转探测，不广播。
    // 这样即使本机从没点过流转，别的设备也能在列表里看到本机。
    lanDiscovery
      ..localPort = port
      ..platform = flowDevicePlatform;
    // 必须等绑定结果：bind 失败时 UI 仍显示「已开启」，别的设备却永远找不到，
    // 这是之前最难排查的一种状态。
    final discoveryReady = await lanDiscovery.listenOnly();
    if (!discoveryReady) {
      AppLog.w('lan', 'UDP ${LanDiscovery.discoveryPort} 绑定失败：本机无法被自动发现');
    }
    notifyListeners();
    return port;
  }

  Future<void> stopLanSyncServer() async {
    if (watchParty.hosting) watchParty.leave();
    await lanServer.stop();
    _lanServerRunning = false;
    // HTTP 端点已经关了，UDP 侧必须一起停：否则本机仍会应答别人的 probe
    // 并报出一个已关闭的端口，推送方连上来只会超时。
    //
    // 注意顺序：这里**不能**只调 lanDiscovery.stop()（那个是「收起主动寻找」，
    // 故意保留 socket 以便继续被动应答）。端口没了就要彻底关闭。
    await lanDiscovery.close();
    notifyListeners();
  }

  Future<List<String>> lanSyncAddresses() => lanServer.lanAddresses();

  // ---- 设备流转 ----

  /// 设备流转是否已就绪（发现服务在跑）。
  bool get flowReady => lanDiscovery.running;

  /// 本机是否正在**接收**别的设备推来的流转。
  ///
  /// 接收与「推送」是两件事：推送必须打开播放器（要有正在播的那一集），
  /// 而接收只是一个 HTTP 端点 + UDP 被动应答，不需要播放器。
  /// 以前这个端点随启动常驻、界面上完全看不到，用户想确认「我这台能不能被推」
  /// 只能靠猜；现在它由功能页显式开关，状态一眼可见。
  bool get flowReceiveEnabled => _lanServerRunning;

  bool _lanServerRunning = false;

  /// 用户上次保存的「允许被找到」偏好。启动时 main 据此决定是否拉起接收端。
  bool _flowReceiveWanted = false;
  bool get flowReceiveWanted => _flowReceiveWanted;

  /// 打开 / 关闭接收端。
  ///
  /// 关掉后本机不再应答别人的 probe，也不会再收到流转推送（推送方会超时）。
  Future<void> setFlowReceiveEnabled(bool enabled) async {
    if (enabled == _flowReceiveWanted && enabled == flowReceiveEnabled) return;
    if (enabled) {
      try {
        final port = await startLanSyncServer();
        if (!lanDiscovery.running) {
          throw AppException(
            'UDP ${LanDiscovery.discoveryPort} 绑定失败，本机暂时无法被自动发现；'
            '请在推送端手动填写本机地址，或检查端口占用/防火墙',
          );
        }
        _flowReceiveWanted = true;
        await store.setFlowReceiveEnabled(true);
        AppLog.i('lan', '设备流转接收已开启：端口 $port');
      } catch (e) {
        await stopLanSyncServer();
        _flowReceiveWanted = false;
        await store.setFlowReceiveEnabled(false);
        rethrow;
      }
    } else {
      await stopLanSyncServer();
      _flowReceiveWanted = false;
      await store.setFlowReceiveEnabled(false);
      AppLog.i('lan', '设备流转接收已关闭');
    }
    notifyListeners();
  }

  /// 临时开启设备流转：启动局域网服务 + UDP 发现。
  ///
  /// 流转是**一次性**的（像投屏），不持久化开关。每次打开流转面板时调用，
  /// 面板关闭或流转完成后由 [stopFlow] 收起，不留后台广播。
  ///
  /// 复用局域网同步服务的 HTTP 端口（`/flow` 与 `/sync` 同一个服务），
  /// 所以这里只需要保证服务起来，并把端口告诉发现模块用于公告。
  Future<void> startFlow() async {
    try {
      // 先让 HTTP 端口可用（否则对端 probe 过来时本机应答里没有端口，
      // 或者对端连不上），再启动 UDP 侧去广播「谁在？」。
      final port = await startLanSyncServer();
      lanDiscovery
        ..localPort = port
        ..platform = flowDevicePlatform;
      await lanDiscovery.start();
      AppLog.i('lan', '设备流转已临时开启：端口 $port');
      notifyListeners();
    } catch (e) {
      AppLog.w('lan', '设备流转启动失败', e);
      rethrow;
    }
  }

  /// 收起「主动寻找」（面板关闭 / 流转完成 / 用户取消）。
  ///
  /// 只停 UDP 广播与设备列表：HTTP 接收端点是常驻的，不受这里影响。
  Future<void> stopFlow() async {
    if (!lanDiscovery.running) return;
    // 只停 UDP（不再广播 / 不再刷新设备列表）。
    //
    // **不停 HTTP 服务**：那是接收端点，别的设备要能随时推过来。
    // 只监听本机端口、不产生任何广播，开销可以忽略；停了会导致本机
    // 既发现不了别人、也收不到推送。
    await lanDiscovery.stop();
    // 用户关掉了「允许被找到」：推送面板用完顺带把临时拉起的接收端也收掉，
    // 保持功能页开关与实际监听状态一致。
    if (!_flowReceiveWanted && _lanServerRunning) {
      await stopLanSyncServer();
    }
    AppLog.i('lan', '设备流转已收起');
    notifyListeners();
  }

  /// 被推送的设备播完 / 退出播放后触发一次同步。
  ///
  /// 只在用户已配置 WebDAV 同步时执行：否则没有远端可写，调了也是白跑，
  /// 而且会在没配同步的设备上刷出失败日志。
  Future<bool> syncHistoryAfterFlow() async {
    if (syncSettings.davServerId.trim().isEmpty) {
      AppLog.i('lan', '未配置 WebDAV 同步，跳过流转后的历史同步');
      return false;
    }
    try {
      await syncViaWebDav(serverId: syncSettings.davServerId);
      AppLog.i('lan', '流转结束，历史已同步一次');
      return true;
    } catch (e) {
      // 同步失败不能影响播放结束流程。
      AppLog.w('lan', '流转后的历史同步失败（不影响本地记录）', e);
      return false;
    }
  }

  // ---- 媒体库 ----

  Future<MediaServer> saveMediaServer(MediaServer server) async {
    final saved = await mediaServers.save(server);
    notifyListeners();
    return saved;
  }

  Future<void> removeMediaServer(String id) async {
    await mediaServers.remove(id);
    notifyListeners();
  }

  Future<void> addLocalMediaDir(String dir) async {
    await localMedia.addDir(dir);
    notifyListeners();
  }

  Future<void> removeLocalMediaDir(String dir) async {
    await localMedia.removeDir(dir);
    notifyListeners();
  }
}

List<String> _backupRestoreStorageKeys(LocalStore store) => [
  store.scopedKey(LocalStore.kFavorites),
  store.scopedKey(LocalStore.kHistory),
  store.scopedKey(LocalStore.kHistoryTombstones),
  store.scopedKey(LocalStore.kSearchHistory),
  store.scopedKey(LocalStore.kFollowBooks),
  store.scopedKey(LocalStore.kViewingEvents),
  LocalStore.kProfiles,
  LocalStore.kActiveProfile,
  LocalStore.kActiveSite,
  LocalStore.kActiveLiveProfile,
  LocalStore.kActiveLive,
  LocalStore.kPlayerSettings,
  LocalStore.kProxy,
  LocalStore.kDriveAccounts,
  LocalStore.kLocalLives,
  LocalStore.kAssrtToken,
  LocalStore.kCustomSubtitleApis,
  LocalStore.kLiveUaPolicy,
  LocalStore.kDanmakuSettings,
  LocalStore.kContentFilter,
  LocalStore.kKazumiRules,
  LocalStore.kThemeMode,
  LocalStore.kAccentIndex,
  LocalStore.kNavBarSize,
  LocalStore.kNavBarPosition,
  LocalStore.kNavBarAutoHide,
  LocalStore.kHomeColumns,
  LocalStore.kHomeBrowseMode,
  LocalStore.kLiveLayoutMode,
  LocalStore.kShowMovieQuotes,
];

/// 备份导入前内存字段快照；写入中途失败时与偏好快照一起回滚。
class _BackupRollbackState {
  _BackupRollbackState._(
    this.profiles,
    this.activeProfileId,
    this.activeSiteKey,
    this.activeLiveProfileId,
    this.activeLiveKey,
    this.favorites,
    this.history,
    this.historyTombstones,
    this.searchHistory,
    this.playerSettings,
    this.proxy,
    this.driveAccounts,
    this.localLives,
    this.assrtToken,
    this.customSubtitleApis,
    this.liveUaPolicy,
    this.danmakuSettings,
    this.contentFilter,
    this.themeMode,
    this.accentIndex,
    this.navBarSize,
    this.navBarPosition,
    this.navBarAutoHide,
    this.homeColumns,
    this.homeBrowseMode,
    this.liveLayoutMode,
    this.showMovieQuotes,
    this.kazumiRules,
    this.kazumiRev,
  );

  factory _BackupRollbackState.capture(AppState s) => _BackupRollbackState._(
    s.profiles,
    s.activeProfileId,
    s.activeSiteKey,
    s.activeLiveProfileId,
    s.activeLiveKey,
    s.favorites,
    s.history,
    s.historyTombstones,
    s.searchHistory,
    s.playerSettings,
    s.proxy,
    Map<String, DriveAccount>.of(s.driveAccounts),
    List<LiveBean>.of(s.localLives),
    s.assrtToken,
    s.customSubtitleApis,
    s.liveUaPolicy,
    s.danmakuSettings,
    s.contentFilter,
    s.themeMode,
    s.accentIndex,
    s.navBarSize,
    s.navBarPosition,
    s.navBarAutoHide,
    s.homeColumns,
    s.homeBrowseMode,
    s.liveLayoutMode,
    s.showMovieQuotes,
    s.kazumiRules,
    s._kazumiRev,
  );

  final List<ConfigProfile> profiles;
  final String? activeProfileId;
  final String? activeSiteKey;
  final String? activeLiveProfileId;
  final String? activeLiveKey;
  final List<FavoriteItem> favorites;
  final List<HistoryItem> history;
  final HistoryTombstones historyTombstones;
  final List<String> searchHistory;
  final PlayerSettings playerSettings;
  final ProxyConfig proxy;
  final Map<String, DriveAccount> driveAccounts;
  final List<LiveBean> localLives;
  final String assrtToken;
  final String customSubtitleApis;
  final LiveUaPolicy liveUaPolicy;
  final DanmakuSettings danmakuSettings;
  final ContentFilterSettings contentFilter;
  final ThemeMode themeMode;
  final int accentIndex;
  final int navBarSize;
  final NavBarPosition navBarPosition;
  final bool navBarAutoHide;
  final int homeColumns;
  final int homeBrowseMode;
  final int liveLayoutMode;
  final bool showMovieQuotes;
  final List<KazumiRule> kazumiRules;
  final int kazumiRev;

  void restore(AppState s) {
    s.profiles = profiles;
    s.activeProfileId = activeProfileId;
    s.activeSiteKey = activeSiteKey;
    s.activeLiveProfileId = activeLiveProfileId;
    s.activeLiveKey = activeLiveKey;
    s.favorites = favorites;
    s.history = history;
    s.historyTombstones = historyTombstones;
    s.searchHistory = searchHistory;
    s.playerSettings = playerSettings;
    s.proxy = proxy;
    s.driveAccounts = driveAccounts;
    s.localLives = localLives;
    s.assrtToken = assrtToken;
    s.customSubtitleApis = customSubtitleApis;
    s.liveUaPolicy = liveUaPolicy;
    s.danmakuSettings = danmakuSettings;
    s.contentFilter = contentFilter;
    s.themeMode = themeMode;
    s.accentIndex = accentIndex;
    s.navBarSize = navBarSize;
    s.navBarPosition = navBarPosition;
    s.navBarAutoHide = navBarAutoHide;
    s.homeColumns = homeColumns;
    s.homeBrowseMode = homeBrowseMode;
    s.liveLayoutMode = liveLayoutMode;
    s.showMovieQuotes = showMovieQuotes;
    s.kazumiRules = kazumiRules;
    s._kazumiRev = kazumiRev;
  }
}
