import 'dart:async';
import 'dart:io';
import 'dart:ui' show FlutterView, FontFeature, FrameTiming;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;
import 'package:fvp/fvp.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:kniephos/ui/widgets/timeline_preview/timeline_preview.dart';
import 'package:video_player/video_player.dart';

import '../../app.dart';
import '../../core/app_variant.dart';
import '../../core/platform/player_engine.dart' show activeWindowsRender;
import '../../services/diagnostics/windows_render_stats.dart';
import '../../core/utils/text_utils.dart' show splitUrlHeadersClean;
import '../../services/player/local_media_open_path.dart';
import '../../services/player/media_server_item_identity.dart';
import '../../services/player/audio_loudness_processor.dart';
import '../../services/player/episode_target.dart';
import '../../services/playback/playback_in_use.dart';
import '../../services/playback/tv_assist_action_router.dart';
import '../../services/tv_assist/tv_assist_danmaku.dart';
import '../../models/tv_assist_contract.dart';
import '../../services/player/next_episode_preload.dart';
import '../../services/player/preload_network_stub.dart'
    if (dart.library.ffi) '../../services/player/preload_network.dart';
import '../../services/download/download_file_ops.dart' show freeDiskBytes;
import '../../core/net/proxy_runtime.dart';
import '../../services/player/trusted_local_media.dart';
import '../../services/viewing_stats/viewing_stats.dart';
import '../parse_play.dart';
import 'player/android_video_release.dart';
import 'player/chrome_auto_hide.dart';
import 'player/player_key_map.dart';
import 'player/chrome_visibility.dart';
import 'player/seek_gesture.dart';
import 'player/danmaku_search_dialog.dart';
import 'player/player_sheet.dart';
import 'player/subtitle_menu.dart';
import '../immersive/immersive_tokens.dart';
import '../immersive/tv_keys.dart';
import '../immersive/tv_vertical_focus.dart';
import '../../core/logging/app_log.dart';
import '../../core/logging/log_redact.dart';
import '../../core/platform/sleep_inhibitor.dart';
import '../../core/platform/window_service.dart';
import '../../models/media_server.dart';
import '../../models/player_fit.dart';
import '../../models/site_config.dart';
import '../../models/user_data.dart';
import '../../models/viewer_identity.dart';
import '../../models/vod.dart';
import '../../models/video_download.dart';
import '../widgets/danmaku_overlay.dart';
import '../widgets/hover_marquee_text.dart';
import '../widgets/mouse_drag_scroll.dart';
import '../widgets/party_chat_overlay.dart';
import '../widgets/player_overlay_settings.dart';
import '../widgets/player_key_help.dart';
import '../widgets/sleep_timer_sheet.dart';
import '../widgets/volume_hud.dart';
import '../widgets/volume_sheet.dart';
import '../../services/drive/drive_line_hint.dart';
import '../../services/download/download_adapters.dart';
import '../../services/download/download_identity.dart';
import '../../services/download/download_settings.dart';
import '../../services/download/video_download_manager.dart';
import '../../services/download/video_download_service.dart';
import '../../services/torrent/magnet.dart';
import '../../services/boss_key/boss_key_service.dart';
import '../../services/artwork/artwork_service.dart';
import '../../services/player/auto_line_switch.dart';
import '../../services/matching/episode_continuation.dart';
import '../../services/matching/association_store.dart';
import '../../services/matching/episode_matcher.dart'
    show AssociationBook, MatchDecision, parseExternalIds;
import '../../services/matching/source_ranking.dart';
import '../../services/search_service.dart';
import '../../services/player/drive_slow_switch.dart';
import '../../services/player/media_info_compat.dart';
import '../../services/follow_center/follow_catalog.dart';
import '../../services/player/player_assistant_prefs.dart';
import '../../services/player/subtitle_offset_files.dart';
import '../../services/media/media_server_service.dart';
import '../../services/timeline_preview/media_server_timeline.dart';
import 'player/timeline_preview_bridge.dart';
import '../../services/player/frame_capture.dart';
import '../../services/player/player_kernel_hooks.dart';
import '../../services/local_store.dart';
import '../../services/player/network_speed_smoother.dart';
import '../../services/player/external_players.dart';
import '../../services/player/skip_segments.dart';
import '../../services/player/sleep_timer.dart';
import '../../services/player/track_language.dart';
import '../../services/party/party_media.dart';
import '../../services/relay/local_relay.dart';
import '../../services/relay/play_response_watch.dart';
import '../../services/player/episode_qualities.dart';
import '../widgets/source_web_fallback.dart';
import '../../services/relay/play_seek_probe.dart';
import '../../services/relay/play_speed_meter.dart';
import '../../services/relay/relay_access.dart';
import '../../services/diagnostics/play_diagnosis.dart';
import '../../services/diagnostics/play_performance.dart';
import '../widgets/play_diagnosis_panel.dart';
import '../../services/mpv_extension.dart';
import '../../services/play_page_unwrap.dart';
import '../../services/danmaku/danmaku_endpoints.dart';
import '../../services/danmaku/danmaku_models.dart';
import '../../services/danmaku/danmaku_query.dart';
import '../../services/danmaku/danmaku_service.dart';
import '../../services/danmaku/danmaku_settings.dart';
import '../../services/subtitle/subtitle_models.dart';
import '../../models/subtitle_sidecar.dart';
import '../../services/subtitle/sidecar.dart';
import '../../services/subtitle/embedded_subtitle.dart';
import '../../services/subtitle/pick_entry.dart' show epOf;
import '../../services/file_dialog_service.dart';
import '../../services/lan/flow_client.dart';
import '../../services/lan/flow_payload.dart';
import '../../services/lan/lan_discovery.dart';
import '../widgets/subtitle_panel.dart';
import '../widgets/video_download_dialog.dart';
import '../../state/app_state.dart';
import '../widgets/drive_login_prompt.dart';

part 'player/cast_part.dart';
part 'player/danmaku_part.dart';
part 'player/download_part.dart';
part 'player/flow_part.dart';
part 'player/party_part.dart';
part 'player/playback_part.dart';
part 'player/performance_part.dart';
part 'player/assistant_part.dart';
part 'player/subtitle_part.dart';

/// 该播放地址是否是 DASH(MPD) 清单。
///
/// 内置内核是 libmdk + 随包 ffmpeg：前者不认 MPD，后者的 `dash` 只编进去了
/// muxer（`dashenc`），没有 `dashdec` 解复用器 —— 所以 MPD 一定播不了。
/// 用来把 fvp 的 "invalid or unsupported media" 翻译成用户能照做的提示。
bool _looksLikeDashUrl(String url) {
  final lower = url.toLowerCase();
  if (lower.isEmpty) return false;
  return lower.contains('.mpd') ||
      lower.contains('type=mpd') ||
      lower.contains('dash%2bxml');
}

/// 播放器对“手机推送”等外部会话的可观察状态；只表达真实播放器结果，
/// 不能用路由返回“已打开页面”代替起播成功。
enum PlayerPlaybackSignal { received, started, failed, cancelled }

typedef PlayerPlaybackSignalCallback = void Function(
  PlayerPlaybackSignal signal,
  String message,
);

/// 文件夹内的影片可属于不同作品或版本，进度不能共用首集身份。
typedef LocalPlaylistItem = ({
  String title,
  String workId,
  String workKey,
  String token,
  String versionId,
  Episode episode,
  bool Function() canPlay,
});

class PlayerSession {
  const PlayerSession({
    required this.detail,
    required this.site,
    required this.flag,
    required this.episodeIndex,
    required this.episodes,
    this.initialPlay,
    this.resolveEpisode,
    this.startPositionMs = 0,
    this.ephemeral = false,
    this.loadFullDetail,
    this.onClosedProgress,
    this.onPlaybackState,
    this.historyEpisodeIndex,
    this.viewerId,
    this.viewerSessionId,
    this.versionId,
    this.progressWorkKey,
    this.progressEpisodeToken,
    this.progressVersionId,
    this.localPlaylist = const [],
  });

  final VodDetail detail;
  final SourceBean site;
  final String flag;
  final int episodeIndex;
  final List<Episode> episodes;

  /// 生产入口明确传入的可信剪辑版本身份（如 'standard' / 'director'）。
  /// null 表示来源未提供可信版本：剧集状态/书签/偏移使用独立未知键，
  /// 绝不默认按 standard 合并，也不把线路名称当作剪辑版本。
  final String? versionId;

  /// 已取到的播放地址；为 null 时播放器页自己取链（详情页因此可以秒开播放器）。
  final PlayResult? initialPlay;

  /// 临时分享按需取链。首次播放、手动切集和自动连播走同一入口。
  final Future<PlayResult> Function(int index)? resolveEpisode;
  final int startPositionMs;

  /// 临时会话（WebDAV 目录 / 磁力流等不属于订阅源的直链）：
  /// 不写观看历史、不记跳过片头片尾 —— 这些记录在收藏页无法恢复。
  final bool ephemeral;

  /// 快速起播时只带当前一集；播放器在后台补全完整选集。
  ///
  /// 历史续播不再先 `await` 一次详情（JAR / 加固壳详情可能几十秒），
  /// 先带着原始集数地址进播放器，由这里异步补全线路与选集。
  final Future<VodDetail?> Function()? loadFullDetail;

  /// 退出播放器时回调最后一次进度（只回调一次）。
  ///
  /// 流转接收端用它把进度回传给推送方：接收端是 [ephemeral]，不写本机历史。
  final void Function(int positionMs, int durationMs)? onClosedProgress;

  /// 手机推送等外部入口：真实起播/失败/取消回调；null = 不观察。
  final PlayerPlaybackSignalCallback? onPlaybackState;

  /// 原线路下标，独立于快速起播单集列表中的下标。
  final int? historyEpisodeIndex;

  /// 独立窗口：主窗口在打开时绑定的成员与会话（后续主窗口切成员不影响归属）。
  final ViewerId? viewerId;
  final String? viewerSessionId;

  /// 稳定续播身份：媒体库/服务器使用库内 workId，订阅使用
  /// `profile|source|vod`；为空时播放器沿用旧的作品键推导。
  final String? progressWorkKey;
  final String? progressEpisodeToken;
  final String? progressVersionId;
  final List<LocalPlaylistItem> localPlaylist;

  bool isHistoryPlaceholder(List<Episode> playlist) =>
      loadFullDetail != null && identical(playlist, episodes);

  /// 服务器历史只有当前条目，不加载订阅详情，也要保留原集序号。
  /// 补齐选集或切换线路后，历史和字幕记忆都使用新列表的下标。
  int persistentEpisodeIndex(List<Episode> playlist, int index) =>
      identical(playlist, episodes) ? historyEpisodeIndex ?? index : index;
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.session,
    this.preResolvedPlay,
    this.onInitialPlayResolved,
    this.onExit,
    this.onSwitchSource,
    this.onVideoAspect,
  });

  final PlayerSession session;

  /// 默认外部播放器预取的结果。不要改写 session.initialPlay，历史快开
  /// 依赖它区分原始剧集地址和旧版只存最终直链的记录。
  final PlayResult? preResolvedPlay;

  /// 首次取链还需登录 / 嗅探时，解析完先尝试移交，再决定是否创建内核。
  final Future<bool> Function(
    PlayResult play,
    bool Function() isCurrent,
    VoidCallback onLaunched,
  )?
  onInitialPlayResolved;

  /// 独立窗口模式下退出播放器（关闭子窗口）；为空 = 普通路由返回。
  final Future<void> Function()? onExit;

  /// 独立窗口模式下「换源」：把片名交给主窗口搜索，然后关闭子窗口。
  final Future<void> Function(String keyword)? onSwitchSource;

  /// 独立窗口模式下的竖版适配：拿到视频分辨率后回调（内嵌播放器传 null）。
  final Future<void> Function(double videoWidth, double videoHeight)?
  onVideoAspect;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver
    implements TvAssistActionTarget, TvAssistMediaTarget {
  VideoPlayerController? _controller;
  late final AnimationController _fsAnim;
  late int _index = widget.session.episodeIndex;

  /// 自动换线 / 换源后，详情、站点、线路和选集都可能变化。
  late VodDetail _detail = widget.session.detail;
  late SourceBean _site = widget.session.site;
  late String _flag = widget.session.flag;
  late List<Episode> _episodes = widget.session.episodes;
  late bool _ephemeral = widget.session.ephemeral;
  final _episodeSheetRevision = ValueNotifier(0);
  bool _closedProgressReported = false;
  bool _opened = false;
  bool _controls = true;
  bool _cursorVisible = true;
  bool _sleepHeld = false;
  bool _buffering = true;

  /// 缓冲超过一小段时间才亮转圈：轻微补帧不会闪一下遮住画面。
  bool _bufferingHint = false;
  Timer? _bufferingHintTimer;
  Timer? _bufferTimeout;
  Duration? _bufferAnchor;
  bool _bufferRetried = false;
  bool _playbackVisible = true;
  bool _playing = false;
  bool _fullscreen = false;
  bool _fsToggling = false;
  bool _resolving = false;
  bool _completedHandled = false;
  bool _mpvReady = false;

  /// 睡眠定时器：到点暂停当前播放。
  ///
  /// 放在播放器页而不是全局 AppState：定时器的生命周期应该跟着这一集走，
  /// 关掉播放器就自然失效，避免退出后还在后台倒计时。
  late final SleepTimer _sleepTimer = SleepTimer(
    onExpire: _onSleepTimerExpired,
    onChanged: (_) {
      if (mounted) setState(() {});
    },
  );

  /// 定时器到点：暂停播放并提示。
  void _onSleepTimerExpired() {
    if (!mounted) return;
    _cancelNextCountdown(suppress: true);
    _controller?.pause();
    setState(() => _playing = false);
    _toast('睡眠定时器已到点，播放已暂停');
  }

  String _error = '';
  Duration _position = Duration.zero;
  // Windows 的纹理由内核独立提交。进度回调只通知实际需要刷新的区域，
  // 不反复构建视频、焦点树和整组控制栏。
  final _timelineTick = ValueNotifier<int>(0);
  List<DurationRange>? _lastBufferedRanges;
  final _danmakuTick = ValueNotifier<int>(0);
  final _detailsTick = ValueNotifier<int>(0);
  Duration _duration = Duration.zero;
  double _rate = 1.0;
  double _volume = 1.0;
  bool _danmakuEnabled = false;
  List<DanmakuLine> _danmaku = const [];

  /// 当前集拉到的全量弹幕；屏蔽词变化时据此重新过滤。
  List<DanmakuLine> _allDanmaku = const [];
  final _danmakuMatch =
      ValueNotifier<({DanmakuCandidate candidate, bool manual})?>(null);
  int _danmakuSeq = 0;
  final _assistDanmaku = TvAssistDanmaku();
  List<SubtitleSidecar> _sidecars = const [];
  bool _subtitleMuted = false;
  String _subtitleStatus = '';
  List<EmbeddedSubtitle> _subtitleTracks = const [];
  int? _activeSubtitle;
  String _subtitleMode = 'auto';
  int _subtitleSeq = 0;
  int _subtitleOffsetMs = 0;
  int _subtitlePreviewSeq = 0;
  int _subtitleShiftSeq = 0;
  String? _subtitleSourceText;
  String? _subtitleSourcePath;
  String _subtitleSourceName = '';
  bool _subtitleOffsetAvailable = false;

  /// 无痕会话写出的临时字幕副本：切轨/切集/退出时删除，不留在应用支持目录。
  final Set<String> _incognitoSubtitleFiles = <String>{};

  /// 手机协助提交的临时字幕副本：只服务当前视频，切轨/切集/退出即删除。
  final Set<String> _assistSubtitleFiles = <String>{};

  /// 上一次下发给内核的“音量标准化”开关值。
  bool _lastAudioNormalize = false;
  bool _assistSettingsBound = false;

  /// 媒体服务器当前集无法确定条目身份：不写进度/已看，避免串到别的条目。
  bool _mediaItemIdentityAmbiguous = false;

  void _trackIncognitoSubtitle(String path) {
    if (!_ephemeral) return;
    _incognitoSubtitleFiles.add(path);
    _pruneIncognitoSubtitleFiles(keep: path);
  }

  void _pruneIncognitoSubtitleFiles({String? keep}) {
    final stale = _incognitoSubtitleFiles
        .where((path) => path != keep)
        .toList(growable: false);
    for (final path in stale) {
      _incognitoSubtitleFiles.remove(path);
      try {
        final file = File(path);
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }

  void _clearIncognitoSubtitleFiles() {
    _pruneIncognitoSubtitleFiles();
    _incognitoSubtitleFiles.clear();
  }

  /// 手机字幕临时文件只保留最新一份；切轨、切集、退出都回收。
  void _pruneAssistSubtitleFiles({String? keep}) {
    final stale = _assistSubtitleFiles
        .where((path) => path != keep)
        .toList(growable: false);
    for (final path in stale) {
      _assistSubtitleFiles.remove(path);
      try {
        final file = File(path);
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }

  void _clearAssistSubtitleFiles() {
    _pruneAssistSubtitleFiles();
    _assistSubtitleFiles.clear();
  }

  bool _capturingFrame = false;
  PlayerFit _fit = PlayerFit.contain;
  int _skipIntro = 0;
  int _skipOutro = 0;
  String _skipInheritedFrom = '';
  bool _outroFired = false;

  /// 已经写进当前内核的缓冲参数：设置页改动后据此判断要不要重新下发。
  double? _lastAppliedBufferMin;
  double? _lastAppliedBufferMax;
  double? _rateBeforeHold;
  bool get _holdingRate => _rateBeforeHold != null;
  double? _holdAppliedRate;
  int _holdGeneration = 0;
  bool _mini = false;

  /// 运行时识别出的直播流：隐藏进度条 / 弹幕 / 片头片尾，底部显示「直播」。
  bool _live = false;

  /// 手机全屏横向滑动进度：拖动起点与拖动中的目标位置（null = 未在拖动）。
  Duration? _seekDragTarget;
  Duration _seekDragBase = Duration.zero;
  double _seekScreens = 0;

  /// 进度条按住拖动的预览目标：与已生效的 [_position] 分离。
  /// 拖动/悬停预览期间不写历史、不发送一起看跳转、不向内核 seek；
  /// 控制器推送真实进度时也不会把滑块拉回；松手才一次性提交定位。
  Duration? _progressDragPreview;

  /// 指针取消拖动时 Slider 内核仍会回调 onChangeEnd；用该标记在帧末跳过提交。
  bool _progressDragCancelled = false;

  /// 拖动代次与打开序号：松手后的帧末提交必须仍属于同一次拖动、同一集/源，
  /// 否则切集或换源后的旧定位会落到新打开的视频上。
  int _progressDragGen = 0;
  int _progressDragOpenSeq = 0;
  Object? _progressDragController;

  /// 03C 时间轴预览宿主状态：A 持有并释放 source，B 的层只做纯显示。
  TimelineSource? _timelineSource;
  String _timelineSourceSession = '';
  String? _timelineSourceLocalPath = '';
  bool _timelineSourceLowMemory = false;

  /// 媒体服务器时间轴（章节/Trickplay/片头片尾）；随集切换释放。
  MediaServerTimelinePlan? _mediaTimelinePlan;
  String _mediaTimelineKey = '';
  int _mediaTimelineSeq = 0;
  TimelineCancelToken? _mediaTimelineCancel;

  bool get _timelineLowMemory =>
      _tvSemantics || TimelinePreviewHooks.forceLowMemory;

  String get _timelineSessionKeyNow {
    final viewer = _sessionViewerId;
    final version = _episodeVersionId ?? 'unknown';
    return '${widget.session.viewerSessionId ?? ''}|${viewer.value}|'
        '${_detail.sourceKey}|${_detail.id}|$_flag|$_index|'
        '${_episodeName.trim()}|$version|$_openSeq';
  }

  String? _localVideoPathForTimelinePreview() {
    final raw =
        (_currentPlay?.url ??
                (_index >= 0 && _index < _episodes.length
                    ? _episodes[_index].url
                    : ''))
            .trim();
    // 只信任真实本地视频与应用当前本地中继；普通网络地址不推断本地路径。
    return trustedLocalVideoPath(raw, relayPort: LocalRelay.instance.port);
  }

  List<TimelineMark> _timelineMarksFor(Duration duration) {
    if (duration <= Duration.zero) return const <TimelineMark>[];
    final maxMs = duration.inMilliseconds;
    final marks = <TimelineMark>[];
    void add(int ms, TimelineMarkKind kind) {
      if (ms < 0 || ms > maxMs) return;
      marks.add(
        TimelineMark(
          at: Duration(milliseconds: ms),
          kind: kind,
        ),
      );
    }

    // 可信书签：仅当前成员、当前集且当前可信版本的记录（跨版本书签不冒充当前时间轴）。
    try {
      final viewer = _sessionViewerId;
      final identity = _currentEpisodeWatchIdentity();
      final bookmarks = VideoBookmarkStore(
        _app.store,
        viewerId: viewer,
      ).forEpisode(_workKeyOf(_detail), identity.key);
      for (final b in bookmarks) {
        if (b.episodeKey == identity.key) {
          add(b.positionMs, TimelineMarkKind.bookmark);
        }
      }
    } catch (_) {
      // 预览标记失败不影响播放。
    }
    if (_skipIntro > 0) add(_skipIntro * 1000, TimelineMarkKind.introEnd);
    if (_skipOutro > 0 && maxMs > _skipOutro * 1000) {
      add(maxMs - _skipOutro * 1000, TimelineMarkKind.outroStart);
    }
    for (final m in TimelinePreviewHooks.chapterMarks()) {
      if (m.kind == TimelineMarkKind.chapter) {
        add(m.at.inMilliseconds, TimelineMarkKind.chapter);
      }
    }
    // 媒体服务器章节：服务端数据优先于测试替身，只在当前条目内展示。
    for (final m in _mediaTimelinePlan?.marks ?? const <TimelineMark>[]) {
      if (m.kind == TimelineMarkKind.chapter) {
        add(m.at.inMilliseconds, TimelineMarkKind.chapter);
      }
    }
    return marks;
  }

  void _disposeTimelinePreviewSource() {
    _timelineSource?.dispose();
    _timelineSource = null;
    _timelineSourceSession = '';
    _timelineSourceLocalPath = '';
  }

  void _syncTimelinePreviewSource({
    required String sessionKey,
    required Duration duration,
    required String? localVideoPath,
    required bool enabled,
    required bool lowMemory,
  }) {
    final keep = enabled && duration > Duration.zero;
    final same =
        _timelineSource != null &&
        _timelineSourceSession == sessionKey &&
        _timelineSourceLocalPath == localVideoPath &&
        _timelineSourceLowMemory == lowMemory;
    if (keep && same) return;
    _disposeTimelinePreviewSource();
    if (!keep) return;
    final plan = _mediaTimelinePlan;
    final serverSource =
        plan != null && plan.source != null && _mediaTimelineKey == sessionKey
        ? plan.source
        : null;
    _timelineSource =
        serverSource ??
        TimelinePreviewHooks.createSourceFor(
          sessionKey: sessionKey,
          duration: duration,
          localVideoPath: localVideoPath,
        );
    _timelineSourceSession = sessionKey;
    _timelineSourceLocalPath = localVideoPath;
    _timelineSourceLowMemory = lowMemory;
  }

  /// 释放服务器时间轴；旧异步结果由 [_mediaTimelineSeq] 作废。
  void _disposeMediaTimeline() {
    _mediaTimelineSeq++;
    _mediaTimelineCancel?.cancel();
    _mediaTimelineCancel = null;
    final plan = _mediaTimelinePlan;
    _mediaTimelinePlan = null;
    _mediaTimelineKey = '';
    if (plan != null) {
      if (identical(_timelineSource, plan.source)) {
        _timelineSource = null;
        _timelineSourceSession = '';
        _timelineSourceLocalPath = '';
      }
      plan.dispose();
    }
  }

  /// 媒体服务器播放：取章节/Trickplay/片头片尾，构建可降级的时间轴计划。
  void _loadMediaServerTimeline(int index) {
    final sourceKey = _detail.sourceKey;
    if (!sourceKey.startsWith('media:')) {
      _disposeMediaTimeline();
      return;
    }
    final serverId = sourceKey.substring('media:'.length);
    MediaServer? server;
    for (final entry in _app.mediaServers.servers) {
      if (entry.id == serverId) {
        server = entry;
        break;
      }
    }
    if (server == null || index < 0 || index >= _episodes.length) {
      _disposeMediaTimeline();
      return;
    }
    final itemId = mediaServerItemIdFromUrl(_episodes[index].url);
    if (itemId.isEmpty) {
      _disposeMediaTimeline();
      return;
    }
    final seq = ++_mediaTimelineSeq;
    final openSeq = _openSeq;
    final cancel = TimelineCancelToken();
    _mediaTimelineCancel?.cancel();
    _mediaTimelineCancel = cancel;
    // 目标集的名称/条目身份必须在发起请求前确定：_index 此时仍是旧集，
    // 不能用 _episodeName，否则旧集迟到的计划会挂到新集键上。
    final targetName = _episodeKey(index);
    final key =
        '${widget.session.viewerSessionId ?? ''}|${_sessionViewerId.value}|'
        '${_detail.sourceKey}|${_detail.id}|$_flag|$index|'
        '$targetName|${_episodeVersionId ?? 'unknown'}|$openSeq|$itemId';
    _mediaTimelineKey = '';
    _mediaTimelinePlan = null;
    unawaited(() async {
      final data = await _app.mediaServers.fetchTimeline(
        server!,
        itemId,
        cancel: cancel,
      );
      if (!mounted ||
          cancel.cancelled ||
          seq != _mediaTimelineSeq ||
          openSeq != _openSeq) {
        return;
      }
      final trickplay = data.trickplay;
      final serverRef = server!;
      final mediaApi = _app.mediaServers;
      final imageHeaders = mediaApi.imageHeaders(serverRef);
      final plan = buildMediaServerTimelinePlan(
        data: data,
        localVideoPath: _localVideoPathForTimelinePreview(),
        maxWidth: 1280,
        maxHeight: 720,
        loadSheet: trickplay == null
            ? null
            : (sheetIndex, sheetCancel) async {
                if (sheetCancel.cancelled || cancel.cancelled) return null;
                final url = mediaApi.trickplaySheetUrl(
                  serverRef,
                  itemId,
                  width: trickplay.tileWidth,
                  index: sheetIndex,
                );
                if (url.isEmpty) return null;
                final client = HttpClient();
                try {
                  final request = await client
                      .getUrl(Uri.parse(url))
                      .timeout(MediaServerService.timelineImageTimeout);
                  imageHeaders.forEach(request.headers.set);
                  final response = await request.close().timeout(
                    MediaServerService.timelineImageTimeout,
                  );
                  if (response.statusCode != 200) return null;
                  if (response.contentLength >
                      MediaServerService.maxTimelineImageBytes) {
                    return null;
                  }
                  final bytes = <int>[];
                  await for (final chunk in response.timeout(
                    MediaServerService.timelineImageTimeout,
                  )) {
                    bytes.addAll(chunk);
                    if (bytes.length >
                        MediaServerService.maxTimelineImageBytes) {
                      return null;
                    }
                    if (sheetCancel.cancelled || cancel.cancelled) return null;
                  }
                  return Uint8List.fromList(bytes);
                } catch (_) {
                  return null;
                } finally {
                  client.close(force: true);
                }
              },
      );
      if (!mounted ||
          cancel.cancelled ||
          seq != _mediaTimelineSeq ||
          openSeq != _openSeq ||
          !plan.matchesItem(itemId)) {
        plan.dispose();
        return;
      }
      _mediaTimelinePlan = plan;
      _mediaTimelineKey = key;
      // 本集先前可能已用本地/占位来源显示时间轴；服务端计划到达后允许
      // 用本集缩略图来源替换占位来源，但旧来源只释放一次。
      if (_timelineSourceSession == key &&
          plan.source != null &&
          !identical(_timelineSource, plan.source)) {
        final old = _timelineSource;
        _timelineSource = plan.source;
        _timelineSourceSession = key;
        old?.dispose();
      }
      // 服务端可靠片头/片尾只补充本地未设置的情况；不自动 seek。
      MediaServerSkipSegment? intro;
      MediaServerSkipSegment? outro;
      for (final segment in plan.skips) {
        if (!segment.reliable) continue;
        if (segment.kind == MediaServerSkipKind.intro) {
          intro ??= segment;
        } else {
          outro ??= segment;
        }
      }
      setState(() {
        if (_skipIntro <= 0 && intro != null) {
          _skipIntro = (intro.endMs / 1000).round();
        }
        if (_skipOutro <= 0 && outro != null && plan.durationMs > 0) {
          _skipOutro = ((plan.durationMs - outro.startMs) / 1000).round();
        }
      });
    }());
  }

  /// 进度条右键单击 / 双击判定：双击清除记录，单击取点。
  /// 单击要等过双击窗口才执行，否则第二次按下时第一次的设置已经落盘，撤不回来。
  Timer? _skipTapTimer;
  DateTime? _lastSecondaryTapAt;
  double _lastSecondaryTapDx = 0;

  /// 沉浸观影下窗口本来就全屏，离开播放器时不能把外层沉浸全屏退掉。
  bool _immersiveMode = false;

  /// 是否按标准 TV 遥控器语义解释按键。
  ///
  /// TV 版与沉浸观影（大屏外壳）下遥控器才是主要输入设备：OK = 播放/暂停并
  /// 唤出控制栏、菜单键 = 聚合面板、方向键在控制栏里移动焦点。普通版保持
  /// 桌面键盘语义（Enter = 全屏），行为完全不变。
  bool get _tvSemantics => kMisaTv || _immersiveMode;

  /// 播放器根焦点：按键唯一入口 [_onKey] 挂在它上面。
  final FocusNode _rootFocus = FocusNode(debugLabel: 'player-root');

  /// 控制栏哨兵：包住顶栏 / 中央按钮 / 底栏，用 `hasFocus` 判断焦点是否在栏内。
  final FocusNode _chromeFocus = FocusNode(debugLabel: 'player-chrome');

  /// 遥控器按 OK 唤出控制栏后，聚焦当前平台的播放键。
  final FocusNode _chromeEntry = FocusNode(debugLabel: 'player-chrome-entry');

  /// 进度条焦点：聚焦时左右键 ±10 秒，长按（按键重复）连续快进 / 快退。
  final FocusNode _progressFocus = FocusNode(debugLabel: 'player-progress');
  bool _progressFocused = false;

  /// 鼠标在进度条上的横向位置（相对轨道左端的像素）；null = 鼠标不在进度条上。
  ///
  /// 只用来画悬停时间提示：桌面端没有遥控器，用户指着某一处要知道那是第几秒。
  double? _progressHoverX;

  /// Slider 轨道两端的内缩量（= SliderTheme.overlayShape 的半径）。
  /// 悬停位置换算成时间、以及把提示摆到指针上方时都要按它对齐。
  static const _progressInset = 12.0;

  void _updateProgressHover(double? dx) {
    final current = _progressHoverX;
    if (dx == null) {
      if (current == null) return;
      setState(() => _progressHoverX = null);
      return;
    }
    // 亚像素抖动不重建：鼠标停在原地时指针事件仍会持续上报。
    if (current != null && (dx - current).abs() < 1) return;
    setState(() => _progressHoverX = dx);
  }

  /// 悬停位置对应的播放时间。
  Duration _progressHoverTime(double dx, double width) {
    final track = width - _progressInset * 2;
    if (track <= 0 || _duration.inMilliseconds <= 0) return Duration.zero;
    final ratio = ((dx - _progressInset) / track).clamp(0.0, 1.0);
    return Duration(milliseconds: (_duration.inMilliseconds * ratio).round());
  }

  /// Slider 自带的键盘微调会占住上下键，把焦点卡在进度条上；遥控器语义下
  /// 只需要外层的 [_progressFocus]，所以让 Slider 的节点不参与焦点遍历
  /// （鼠标点上去仍会聚焦，桌面键盘习惯不变）。
  final FocusNode _sliderFocus = FocusNode(
    debugLabel: 'player-slider',
    skipTraversal: true,
  );

  bool _landscapeUiApplied = false;
  bool _exiting = false;
  // 旧页异步释放播放器时，不能覆盖新播放页的屏幕方向。
  final _androidDisplay = AndroidVideoDisplay();
  bool get _androidImmersive =>
      _isAndroid && (_landscapeUiApplied || _immersiveMode || kMisaTv);
  static const MethodChannel _androidDeviceChannel = MethodChannel(
    'com.kniephos.kniephos/sleep_inhibitor',
  );
  bool _portraitFullscreen = false;
  bool _manualOrientationLocked = false;
  String? _verticalDragMode;
  double? _androidBrightness;
  bool _brightnessOverridden = false;
  bool _brightnessHudVisible = false;
  Timer? _brightnessHudTimer;

  /// 同一集取链进行中的标记：用于忽略重复点击（`_openSeq` 只负责作废旧结果）。
  int? _loadingIndex;

  /// 正在切换外部 MPV：防止连续点击开出多个播放器。
  bool _openingMpv = false;

  /// 已把当前播放地址交给外部播放器：页面 dispose 时不能回收取流 JVM，
  /// 否则外部播放器随后请求本机 `/chunk` 只会拿到 404。
  bool _handedToExternalPlayer = false;

  /// 该集是否已经因「本机取流地址打不开」自动重取过一次，防止死循环。
  int _mediaRetriedEpisode = -1;

  /// 该集是否已经因初始化超时尝试过绕过本机中继直连，防止反复超时。
  int _directRetriedEpisode = -1;

  /// 该集是否已经因「网盘直链读不出索引」改用壳内 serve host 重取过。
  ///
  /// 夸克/UC/百度的直链交给 libmdk 打开大 mkv 时会纯顺序读、拿不到尾部
  /// Cues（实测 25 秒只读到 142MB / 6422MB 后超时）；而同一份数据经壳的
  /// `/chunk` 是秒开。这条重试只在直链超时后走一次，避免死循环。
  int _serveRetriedEpisode = -1;

  /// 直链持续低速的采样计时器与防重入标记。
  Timer? _driveSlowTimer;
  int _driveSlowEpisode = -1;
  int _driveSlowSwitchedEpisode = -1;
  Completer<void>? _driveSwitchDone;

  /// 已经确认「网盘直链读不出尾部索引」的线路（`站点|线路`）。
  ///
  /// 夸克/UC 的部分大 mkv 交给 libmdk 时会纯顺序读、永远摸不到文件尾的
  /// Cues（实测 18:11:53 玩偶「嫁金钗」6.0GB E08：25 秒走到 209MB / 6422MB）。
  /// 这类线路一旦被证实，同一线路的下一集就**直接**走壳内取流，不再让用户
  /// 每集都白等一次 25 秒超时。换线路 / 换站点不受影响（key 含站点与线路名）。
  final Set<String> _driveServePreferred = {};

  /// 本次打开是否已记录过播放内核错误（原生内核闪退前通常只有这一条线索）。
  bool _errorLogged = false;

  /// 自动换线：已尝试过的「站点|详情|线路|集名」，避免回环。
  final Set<String> _autoTriedAttempts = {};

  /// 已经搜索并尝试过的其他源（同一源只换一次）。
  final Set<String> _autoTriedSources = {};

  /// 自动换线的完成信号，用户手动操作会作废旧的一轮。
  Completer<void>? _autoSwitchDone;
  bool get _autoSwitching => _autoSwitchDone != null;

  /// 当前这次打开是否已经触发过自动换线（内核 error 回调会重复）。
  bool _autoErrorHandled = false;

  /// 用户手动切集 / 换线路计数；自动流程发现它变化就中止。
  int _manualSeq = 0;

  /// 自动换源搜索的订阅 / 超时 / 完成信号；离开播放器时主动收掉。
  Completer<void>? _autoSearchDone;
  StreamSubscription<SearchProgress>? _autoSearchSub;
  Timer? _autoSearchTimer;

  /// 跨源人工确认弹窗状态：拒绝关联后不继续自动建议。
  bool _crossSourceChoiceRejected = false;
  _ContinuationOrigin? _activeContinuationOrigin;

  /// 自动换线正在异步释放旧 controller；手动切换前也要等它完成。
  Future<void>? _controllerDisposePending;

  /// 刚被看门狗判死的那个 controller —— 换路重开时**不必等它释放**。
  ///
  /// ★ 为什么要记这个（2026-11-17 20:01:24 实测，玩偶「嫁金钗」[6.0GB]E08）：
  ///
  ///   看门狗 5.3 秒判定「只顺读、读不到尾部索引」后走换路分支，换路取链
  ///   只花 2.6 秒（20:01:30.3 → 20:01:32.9），但下一集真正开始打开要到
  ///   **20:01:40.9** —— 中间白等 8.0 秒，正好是
  ///   `await old.dispose().timeout(const Duration(seconds: 8))` 的满额超时。
  ///
  ///   而那个 dispose 必然超时：`VideoPlayerController.dispose()` 第一件事是
  ///   `await _creatingCompleter!.future`，等的是原生 `prepare()` 返回；
  ///   而 prepare 正卡在「顺序扫 6.4GB 找 Cues」上，永远不返回。
  ///
  ///   既然我们已经**确知**这只内核卡死了，就不该再为它等 8 秒：直接放弃
  ///   释放（线程池里的僵尸 libmdk 实例不影响新建），立刻打开新地址。
  ///   这是 17.4 秒 → 9.4 秒的关键。
  bool _deadControllerPending = false;

  /// 滚轮调音量的落盘防抖：连续滚动时只在停下后写一次播放设置。
  Timer? _volumeWheelTimer;

  /// 快捷键 / 滚轮调音量时短暂显示的音量条。
  bool _volumeHudVisible = false;
  Timer? _volumeHudTimer;

  /// 本次播放会话的窗口置顶状态（不落盘，离开播放器即复位）。
  bool _alwaysOnTop = false;

  /// 进入小窗前的置顶选择，退出小窗时恢复。
  bool _pinnedBeforeMini = false;
  List<_AudioOption> _audioOptions = const [];
  int? _activeAudio;

  /// 当前这一集已解析出的播放地址（投屏时据此解出真实上游地址）。
  PlayResult? _currentPlay;
  EpisodeQualities? _episodeQualities;
  Future<void>? _prefsReady;

  List<PlayResult> get _qualityOptions {
    final current = _currentPlay;
    if (current == null || _currentPlayIndex != _index || _resolving || _live) {
      return const [];
    }
    return _episodeQualities?.options(current) ?? const [];
  }

  String get _qualitySummary {
    final label = _currentPlay?.qualityLabel ?? '';
    if (label.isNotEmpty) return label;
    return _resolutionLabel.isNotEmpty ? _resolutionLabel : '默认';
  }

  /// `_currentPlay` 在线路中的集数下标，换线路或换源时清空。
  int? _currentPlayIndex;

  PlayResult? get _cachedCurrentPlay {
    final play = _currentPlay;
    if (play == null || !play.playable || _currentPlayIndex != _index) {
      return null;
    }
    return play;
  }

  /// 静音前的音量，取消静音时恢复。
  double _lastVolume = 1.0;
  int _openSeq = 0;
  final _prefetch = PrefetchController();
  String _prefetchEpisodeKey = '';
  bool _prefetchTriggered = false;
  int? _prefetchFreeBytes;
  DownloadSettings _downloadSettings = const DownloadSettings();

  // 02A 播放诊断：请求/尝试句柄只用于记录相对耗时与固定枚举。
  int? _diagRequestId;
  _DiagHandle? _diag;
  _PerformanceLog? _performanceLog;
  bool _diagInitialized = false;
  bool _diagBufferingActive = false;
  int _diagLastPositionMs = 0;
  DiagnoseFailure _lastDiagFailure = DiagnoseFailure.unknown;
  bool _diagHadRequest = false;

  // 02C 智能选源：设备级画质偏好、来源/线路屏蔽与质量评分。
  SourceQualityPrefs _qualityPrefs = const SourceQualityPrefs();

  // 03A 可配置操作与手机播放锁。
  bool _gestureLocked = false;
  Orientation? _lastOrientation;
  PlayerShortcuts _shortcuts = PlayerShortcuts.defaults();
  PlayerChromePrefs _chromePrefs = const PlayerChromePrefs();
  bool _assistantPrefsLoaded = false;
  final Map<ChromeActionId, FocusNode> _chromeActionFocus = {};

  /// 宽桌面（非 TV 语义）选集/线路使用右侧抽屉；窄屏/全屏手机/TV 保留原底部面板。
  bool get _wideDesktopDrawer =>
      _isDesktop && !_tvSemantics && MediaQuery.sizeOf(context).width >= 960;

  // 03B 第一批日常工具。
  PlaybackAssistantPrefs _assistantPrefs = const PlaybackAssistantPrefs();
  final NextEpisodeCountdown _nextCountdown = NextEpisodeCountdown();
  bool _sleepEndedEpisode = false;
  bool _switchingFromCountdown = false;
  int _countdownTotalSeconds = 5;
  String _countdownSessionKey = '';
  String _autoAdvanceSuppressedKey = '';
  bool _pauseIntroDismissed = false;
  bool _wasPlaying = false;
  int _bookmarkSeq = 0;

  /// 最近一次有效播放位置/时长：内核报错时错误值会把二者清零，续播链
  /// 必须固定错误发生前的原始目标位置与时长。
  int _lastGoodPositionMs = 0;
  int _lastGoodDurationMs = 0;

  /// 光标自动隐藏的计时器（只负责光标）。
  ///
  /// 与控制栏的倒计时分成两套：控制栏那份可能被「鼠标停在栏上」随时取消，
  /// 光标这份是独立的，共用一个 Timer 会让它们互相打断。
  Timer? _hideTimer;
  Timer? _saveTimer;

  /// 控制栏（顶栏 / 底栏）的自动隐藏策略。
  ///
  /// 原来的 4 秒定时从「单击唤出」那一刻起算，用户还在栏里找按钮就整条消失，
  /// 经常来不及点。现在鼠标停在上下栏上时保持显示，离开后重新计时。
  /// 规则与单测都在 `player/chrome_auto_hide.dart`。
  late final PlayerChromeAutoHide _chromeAutoHide = PlayerChromeAutoHide(
    hideDelay: const Duration(seconds: 4),
    isPlaying: () => _playing,
    onHide: () {
      if (!mounted) return;
      setState(() {
        _controls = false;
        _cursorVisible = false;
      });
      _releaseChromeFocus();
    },
  );

  /// 一起看：是否已绑定房间状态监听，以及上次广播时间（节流）。
  bool _partyBound = false;
  int _lastPartyPushAt = 0;
  bool _partyMismatchNotified = false;

  /// 一起看：本集是网盘源时记下 provider，用于提示「地址有时效」。
  String _partyMediaBlocked = '';

  /// 一起看：地址过长而无法自动分享时只提示一次。
  bool _partyMediaTooLongNotified = false;

  /// 一起看：网盘地址分享的时效提醒只弹一次。
  bool _partyMediaDriveNotified = false;

  /// 一起看：已消费的共享地址序号，避免重复起播。
  int _partyMediaAppliedSeq = 0;

  /// 一起看：已消费的远端状态序号，避免同一条暂停 / 拖动被重复应用。
  int _partyActionAppliedSeq = 0;

  /// 一起看：已应用的手动同步序号（房间内任何人点「同步进度」都会 +1）。
  int _partySyncAppliedSeq = 0;

  /// 一起看：刚做过显式进度对齐（自己拖动 / 跟随对方拖动）时，
  /// 这之前不再被对方的**普通**状态拽回旧位置（对方还没跟上时尤其明显）。
  int _partySeekHoldUntil = 0;

  /// 播放器「详情」悬浮层开关与每秒刷新时钟 / 网速的计时器。
  bool _detailsVisible = false;
  Timer? _detailsTimer;

  /// 「详情」用的媒体信息缓存：只在 1 秒采样时读一次 fvp，避免播放器
  /// 每帧回调都把瞬时码率直接画到屏幕上（会剧烈跳动、出现关键帧尖峰）。
  _MediaStats? _mediaStats;

  /// 顶栏显示的当前视频分辨率（`宽×高`）；未知时为空串。
  ///
  /// 只在播放器尺寸变化时重算：[_onPlayerValue] 回调频繁，
  /// 直接在 build 里读 fvp 的 MediaInfo 太浪费。
  String _resolutionLabel = '';

  /// 平滑后的展示值，避免 libmdk 实时码率的尖峰直接上屏。
  final NetworkSpeedSmoother _netSmoother = NetworkSpeedSmoother();
  late AppState _app;

  /// 打开播放器时绑定的成员：本页面生命周期内所有个人数据写入都归这一成员，
  /// 即使主窗口中途切换成员，旧播放页面也不会把记录写进新成员。
  late ViewerId _sessionViewerId = ViewerId.defaultMember;
  bool _viewerBlocked = false;
  Timer? _permissionWatchTimer;
  bool _permissionPolling = false;
  String? _lastAllowanceRaw;
  String _inUsePath = '';
  // 04C 年度统计：只累计真实播放经过时间，暂停/缓冲/seek/无痕不加时。
  ViewingSessionTracker? _viewingTracker;
  String? _viewingWorkKey;
  final Stopwatch _viewingMono = Stopwatch();
  bool _viewingBuffering = false;

  /// 已落盘的事件数：长播时滚动更新同一条事件快照，进程被关闭也不丢整段。
  int _viewingPersisted = 0;
  int _viewingSegmentStartMonoMs = 0;
  int _viewingSegmentStartWallMs = 0;
  int _viewingProvisionalMonoMs = 0;
  static const int _viewingCheckpointIntervalMs = 5000;
  int _requestedStartMs = 0;
  bool _firstStablePositionLogged = false;
  bool _captureSmokeDone = false;
  bool _playbackSignalStarted = false;
  bool _playbackSignalFailed = false;

  void _emitPlaybackSignal(PlayerPlaybackSignal signal, [String message = '']) {
    if (signal == PlayerPlaybackSignal.started) {
      _playbackSignalStarted = true;
      // 手机推送：真实首帧后把 accepted/opening 推进到 applied/started。
      TvAssistActionRouter.reportPushStarted();
    } else if (signal == PlayerPlaybackSignal.failed) {
      if (_playbackSignalStarted) return;
      _playbackSignalFailed = true;
      TvAssistActionRouter.reportPushFailed(
        code: 'playerFailed',
        message: message,
      );
    } else if (signal == PlayerPlaybackSignal.cancelled) {
      if (_playbackSignalStarted || _playbackSignalFailed) return;
      TvAssistActionRouter.reportPushFailed(
        code: 'cancelled',
        message: message,
      );
    }
    final callback = widget.session.onPlaybackState;
    if (callback == null) return;
    callback(signal, message);
  }

  /// 打开播放器时绑定的订阅：本页面内作品键、进度与书签都跟这一订阅归属，
  /// 主窗口中途切换订阅也不会把记录写到另一套作品键下。
  late String _sessionProfileId = '';

  String get _sessionMemberKey =>
      _sessionViewerId.isDefaultMember ? 'default' : _sessionViewerId.value;

  /// 正在刷新取流（防止连点重复起播放器）。
  bool _refreshing = false;

  /// fvp（libmdk）在桌面端始终接管 video_player；移动端默认不接管，
  /// 安卓端需用户开启 FFmpeg 内核并显式 registerWith 后才走 libmdk/FFmpeg。
  /// 该 getter 只表达「平台是否支持 fvp」，是否真正启用另由 useFfmpeg 决定。
  bool get _mdkEnabled =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// 安卓端视频输出走 SurfaceView（平台视图），不走 Flutter 纹理。
  ///
  /// 纹理模式要把每一帧经 ImageReader 拷进 Flutter 的 GPU 管线，和 UI 合成
  /// 不同步：帧率被 UI 渲染拖低，画面还会撕裂。SurfaceView 有独立显示层，
  /// 由 SurfaceFlinger 按屏幕刷新直接合成，帧率与显示同步、不会撕裂。
  /// fvp 与官方 ExoPlayer 实现都支持这个 viewType。
  bool get _useSurfaceView => _isAndroid;

  /// 安卓端在用户开启 FFmpeg 内核时显式注册 fvp：fvp 默认只在桌面接管
  /// video_player，移动端需要主动 registerWith 才会走 libmdk/FFmpeg 解码。
  /// 桌面端由启动处统一注册，这里只在安卓补一次；用静态标记避免重复注册。
  static bool _fvpRegistered = false;
  void _ensureFvp() {
    if (_fvpRegistered || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    if (!_app.playerSettings.useFfmpeg) return;
    try {
      final height = _app.playerSettings.tvRenderHeight;
      if (kMisaTv && (height == 720 || height == 1080)) {
        registerWith(
          options: <String, dynamic>{
            'maxWidth': height == 720 ? 1280 : 1920,
            'maxHeight': height,
            'fitMaxSize': true,
          },
        );
      } else {
        registerWith();
      }
      _fvpRegistered = true;
    } catch (_) {
      // 注册失败则退回系统 ExoPlayer，不影响其余播放逻辑
    }
  }

  String get _episodeName =>
      _index >= 0 && _index < _episodes.length ? _episodes[_index].name : '';

  /// 当前条目的可信剪辑版本：仅当仍播放打开会话的同一详情时沿用；
  /// 自动换到其他来源/作品后版本未知（null），不能套用原版本。
  LocalPlaylistItem? _localItemAt(int index) {
    final items = widget.session.localPlaylist;
    return _detail.sourceKey == 'media' && index >= 0 && index < items.length
        ? items[index]
        : null;
  }

  String? get _episodeVersionId {
    final item = _localItemAt(_index);
    if (item != null) return item.versionId;
    final s = widget.session;
    if (s.detail.sourceKey == _detail.sourceKey && s.detail.id == _detail.id) {
      return s.versionId;
    }
    return null;
  }

  String _episodeKey(int index) {
    final name = index >= 0 && index < _episodes.length
        ? _episodes[index].name.trim()
        : '';
    return name.isEmpty ? '第${index + 1}集' : name;
  }

  /// 独立窗口里按视频分辨率切竖版；内嵌播放器没有回调，什么都不做。
  void _applyVideoAspect(VideoPlayerController controller) {
    final apply = widget.onVideoAspect;
    if (apply == null && !_isAndroid) return;
    var size = controller.value.size;
    if (size.width <= 0 || size.height <= 0) {
      // fvp 偶尔不给 VideoPlayerValue 尺寸，退回 libmdk 的 MediaInfo。
      final stats = _readMediaStats();
      if (stats == null) return;
      size = Size(stats.width.toDouble(), stats.height.toDouble());
    }
    if (size.width <= 0 || size.height <= 0) return;
    if (apply != null) {
      unawaited(apply(size.width, size.height));
    }
    if (_isAndroid &&
        !_manualOrientationLocked &&
        _app.playerSettings.autoLandscape) {
      final isPortraitVideo = size.height > size.width * 1.05;
      unawaited(_applyAndroidOrientation(portrait: isPortraitVideo));
    }
  }

  void _syncAudioTracks(VideoPlayerController controller) {
    if (!_mdkEnabled || controller != _controller) return;
    try {
      final info = compatMediaInfo(controller.getMediaInfo());
      final list = <_AudioOption>[];
      final audio = info?.audio;
      if (audio != null) {
        for (final item in audio) {
          final meta = item.metadata;
          list.add(
            _AudioOption(
              index: item.index,
              codec: item.codec,
              channels: item.channels,
              language: (meta['language'] ?? meta['lang'] ?? '').toString(),
              title: (meta['title'] ?? meta['handler_name'] ?? '').toString(),
            ),
          );
        }
      }
      final active = controller.getActiveAudioTracks();
      if (!mounted) return;
      setState(() {
        _audioOptions = list;
        _activeAudio = (active != null && active.isNotEmpty)
            ? active.first
            : (list.isNotEmpty ? list.first.index : null);
      });
    } catch (_) {
      // 非 fvp / 内核未就绪：没有音轨信息，不显示音轨入口
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TvAssistActionRouter.register(this);
    TvAssistActionRouter.registerMedia(this);
    _nextCountdown.onElapsed = _onNextCountdownElapsed;
    _nextCountdown.onTick = () {
      if (mounted) setState(() {});
    };
    _chromeFocus.addListener(_syncChromeFocusHolding);
    _progressFocus.addListener(_onProgressFocusChanged);
    // 全屏过渡动画：Windows 走瞬切（见 [_fsInstant]），这里只为其他平台准备。
    _fsAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      value: 1,
    );
    if (_isDesktop) {
      windowFullScreen.addListener(_onNativeFullScreenChanged);
    }
    // 首屏先把控制栏收起来（进播放器就直接看画面），用户单击再唤出。
    //
    // 不用 `_hideTimer`：那个计时器归光标逻辑所有（[_onPointerMove] 会重建它），
    // 借用会被后续的鼠标移动覆盖掉。也不用 `_chromeAutoHide`：它刻意在暂停时
    // 不生效，而此刻还没开始播放。
    Future<void>.delayed(const Duration(seconds: 3), () {
      if (mounted && !_playing && _controls) {
        setState(() {
          _controls = false;
          _cursorVisible = false;
        });
        _releaseChromeFocus();
      }
    });
    // 设备流转要靠它判断「是否正在播放」，决定直接播还是先弹确认。
    // 用 postFrame 是因为 initState 里还不能安全地 notifyListeners。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _app.isPlayingSomething = true;
    });
    MpvExtension.instance.isInstalled
        .then((value) {
          if (mounted) setState(() => _mpvReady = value);
        })
        // 平台通道不可用（如组件测试/受限环境）时只是没有 MPV 扩展入口，
        // 不能让未处理的异步异常打断播放会话。
        .catchError((Object _) {});
  }

  Future<void> _loadQualityPrefs() async {
    if (!_opened) return;
    final prefs = await SourceQualityStore.load(
      memberKey: _app.activeMemberKey,
    );
    if (mounted) setState(() => _qualityPrefs = prefs);
  }

  /// 读取本成员的下载/预取设置（B 的存储，A 在播放器生命周期里使用）。
  Future<void> _loadDownloadSettings() async {
    try {
      final loaded = _app.downloadSettingsFor(_sessionViewerId);
      int? freeBytes;
      try {
        freeBytes = await freeDiskBytes(LocalRelay.instance.streamCacheDir);
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _downloadSettings = loaded;
        _prefetch.updateSettings(loaded.prefetch);
        _prefetchFreeBytes = freeBytes;
      });
    } catch (_) {}
  }

  String get _prefetchWorkId {
    final siteKey = _detail.sourceKey.isNotEmpty
        ? _detail.sourceKey
        : _site.key;
    return '$siteKey|${_detail.id}';
  }

  /// 本地文件正在播放时登记，下载删除守卫按此拒绝删除。
  void _syncInUsePath(String? url) {
    final value = (url ?? '').trim();
    final local = value.isNotEmpty && !value.startsWith('http') ? value : '';
    if (local == _inUsePath) return;
    PlaybackInUseRegistry.remove(_inUsePath);
    _inUsePath = local;
    PlaybackInUseRegistry.add(_inUsePath);
  }

  String _prefetchTokenAt(int index) {
    if (index < 0 || index >= _episodes.length) return '';
    final name = _episodes[index].name.trim();
    return canonicalEpisodeTokenForName(
      name.isEmpty ? '正片' : name,
      index,
      singleVideo: _episodes.length == 1,
    );
  }

  PrefetchEnvironment _prefetchEnv(String token) => PrefetchEnvironment(
    isPlaying: _playing,
    isStalled: _buffering,
    memberAllowed:
        !_viewerBlocked &&
        _app.familyAllowsVod(
          VodItem(
            id: _detail.id,
            name: _detail.name,
            remarks: _detail.remarks,
            type: _detail.type,
            sourceKey: _detail.sourceKey,
          ),
          surface: 'history',
        ),
    platformSupportsPrefetch:
        !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
    networkType: prefetchNetworkType(),
    freeBytes: _prefetchFreeBytes,
    trafficUsedBytes: _prefetch.stats.prefetchTrafficBytes,
    activeWorkId: '$_prefetchWorkId|$_flag',
    activeEpisodeToken: token,
  );

  /// 唯一预取入口：旧开关已迁移到成员设置，禁止绕过 PrefetchGate 预算。
  Future<void> _requestPrefetch() async {
    if (_index + 1 >= _episodes.length) return;
    final token = _prefetchTokenAt(_index);
    if (token.isEmpty) return;
    final workId = '$_prefetchWorkId|$_flag';
    final key = '$workId|$token';
    // 先建立本集的可工作状态：startEpisode 会清掉上一集/暂停留下的取消标记。
    if (_prefetchEpisodeKey != key) {
      _prefetch.startEpisode(workId: workId, episodeToken: token);
      _prefetchEpisodeKey = key;
      _prefetchTriggered = false;
    }
    if (_prefetchTriggered || _prefetch.isCanceled) return;
    final settings = _downloadSettings.prefetch;
    if (!settings.enabled) return;
    final upcoming = <PrefetchEpisodeTarget>[];
    for (var i = 1; i <= settings.maxEpisodes; i++) {
      final index = _index + i;
      if (index >= _episodes.length) break;
      final targetToken = _prefetchTokenAt(index);
      final url = _episodes[index].url.trim();
      if (targetToken.isEmpty || url.isEmpty) break;
      if (url == _episodes[_index].url.trim()) break;
      final currentChunk = _site.isJarSpider ? _cachedCurrentPlay?.url : null;
      if (_site.isJarSpider &&
          !NextEpisodePreload.canWarmChunk(currentChunk, url)) {
        break;
      }
      if (currentChunk == null) {
        final uri = Uri.tryParse(url);
        if (uri == null ||
            !uri.hasAuthority ||
            !{'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty) {
          break;
        }
        if (RelayAccessPolicy.isPrivateTarget(url)) {
          final current = Uri.tryParse(_cachedCurrentPlay?.url ?? '');
          if (current == null ||
              current.scheme != uri.scheme ||
              current.authority != uri.authority) {
            break;
          }
        }
        final route = _app.preparePlay(
          PlayResult(url: url, flag: _flag),
          forceRelay: true,
        );
        if (route.url != url &&
            (route.url != LocalRelay.instance.playUrl(url) ||
                (!uri.path.toLowerCase().endsWith('.m3u8') &&
                    (!LocalRelay.instance.caching ||
                        ProxyRuntime.instance.enabled)))) {
          break;
        }
      }
      upcoming.add(
        PrefetchEpisodeTarget(
          workId: workId,
          episodeToken: targetToken,
          url: url,
          currentChunk: currentChunk,
        ),
      );
    }
    _prefetchTriggered = true;
    if (upcoming.isEmpty) return;
    try {
      final outcomes = await _prefetch.prefetchAhead(
        upcoming: upcoming,
        env: _prefetchEnv(token),
        currentIndex: _index,
        episodeCount: _episodes.length,
      );
      for (final outcome in outcomes) {
        AppLog.i(
          'prefetch',
          '预取就绪=${outcome.ok} 字节=${outcome.bytesFetched} '
              '原因=${outcome.failure.isEmpty ? outcome.decision.reason.name : outcome.failure}',
        );
      }
    } catch (error) {
      AppLog.w('prefetch', '连播预取失败：${error.runtimeType}');
    }
  }

  Future<void> _toggleBlockedLine(String lineKey) async {
    final next = Set<String>.from(_qualityPrefs.blockedLines);
    if (!next.remove(lineKey)) next.add(lineKey);
    final prefs = _qualityPrefs.copyWith(blockedLines: next);
    await SourceQualityStore.save(prefs, memberKey: _app.activeMemberKey);
    if (mounted) setState(() => _qualityPrefs = prefs);
  }

  Future<void> _blockSource(String siteKey) async {
    final scoped = SourceQualityScorer.sourceKeyFor(_matchProfileId, siteKey);
    final blocked = _qualityPrefs.copyWith(
      blockedSourceKeys: {..._qualityPrefs.blockedSourceKeys, scoped},
    );
    await SourceQualityStore.save(blocked, memberKey: _app.activeMemberKey);
    if (mounted) setState(() => _qualityPrefs = blocked);
    if (mounted) _toast('已屏蔽来源，不再参与搜索与自动选源');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 横竖屏/窗口方向变化时解除手机手势锁，避免把用户困在锁定状态。
    final orientation = MediaQuery.orientationOf(context);
    if (_lastOrientation != null &&
        _lastOrientation != orientation &&
        _gestureLocked) {
      _gestureLocked = false;
      _controls = true;
    }
    _lastOrientation = orientation;
    if (_opened) {
      // 设置页改了缓冲参数：当前播放器立刻跟随，不必等下一集起播。
      final settings = _app.playerSettings;
      if (settings.bufferMinSec != _lastAppliedBufferMin ||
          settings.bufferMaxSec != _lastAppliedBufferMax) {
        _lastAppliedBufferMin = settings.bufferMinSec;
        _lastAppliedBufferMax = settings.bufferMaxSec;
        final controller = _controller;
        if (controller != null) _applyBufferRange(controller);
      }
      return;
    }
    _opened = true;
    if (_isAndroid) _androidDisplay.claim(context);
    _app = AppScope.of(context);
    if (!_assistSettingsBound) {
      _assistSettingsBound = true;
      _lastAudioNormalize = _app.playerSettings.audioNormalize;
      _app.addListener(_onAssistSettingsChanged);
    }
    _sessionViewerId = widget.session.viewerId ?? _app.activeViewerId;
    _sessionProfileId = _app.activeProfileId ?? '';
    unawaited(_loadDownloadSettings());
    // 切到受限档案时立即停播并退出，避免儿童看到上一档案的画面与标题。
    _app.addListener(_onAppPermissionChanged);
    _startPermissionWatch();
    if (!_assistantPrefsLoaded) {
      _assistantPrefsLoaded = true;
      _shortcuts = PlayerShortcuts.load(_app.store);
      _chromePrefs = PlayerChromePrefs.load(_app.store);
      _assistantPrefs = PlaybackAssistantPrefs.load(_app.store);
      _countdownTotalSeconds = _assistantPrefs.countdownSeconds;
    }
    _prefsReady = _loadQualityPrefs();
    // 观众从「一起看」面板自动打开房主地址时，首播已经是共享媒体：
    // 标记为已消费，避免 _onPartyUpdate 再弹一次取链。
    final shared = _app.watchParty.sharedMedia;
    if (!_app.watchParty.hosting &&
        shared != null &&
        widget.session.initialPlay?.url == shared.url) {
      _partyMediaAppliedSeq = _app.watchParty.sharedMediaSeq;
    }
    // 安卓端：用户开启 FFmpeg 内核时让 fvp 接管 video_player（桌面端已在启动处注册）。
    _ensureFvp();
    // 设置里的全局无痕模式：本次播放默认就不写历史 / 进度。
    // 播放器里的「无痕播放」开关仍可对本次播放单独关掉，不改全局设置。
    _ephemeral = _ephemeral || _app.playerSettings.incognito;
    _ensureViewingTracker();
    if (!_partyBound) {
      _partyBound = true;
      // 进播放器之前发生过的房间动作不再回放，只消费绑定之后的新状态。
      _partyActionAppliedSeq = _app.watchParty.remoteStateSeq;
      _app.watchParty.addListener(_onPartyUpdate);
    }
    _lastAppliedBufferMin = _app.playerSettings.bufferMinSec;
    _lastAppliedBufferMax = _app.playerSettings.bufferMaxSec;
    _immersiveMode = _app.playerSettings.immersiveMode;
    // 进度条只在遥控器语义下参与焦点遍历（左右 ±10 秒）；桌面版不新增焦点目标。
    _progressFocus.canRequestFocus = _tvSemantics;
    // 移动端播放时自动横屏：进入播放器即请求横屏，并隐藏系统栏（沉浸模式）
    // 避免系统栏盖住播放器按键。安卓手机退出时，方向恢复和内核释放在后台进行。
    //
    // TV 版**无条件**横屏，不看 autoLandscape 设置：那个包只有横屏形态，
    // 让它受一个「普通 App 竖屏播放」的开关控制没有任何意义，关掉就会
    // 在播放器里竖过来。
    if (_isMobile && (kMisaTv || _app.playerSettings.autoLandscape)) {
      unawaited(
        SystemChrome.setPreferredOrientations(<DeviceOrientation>[
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
      unawaited(
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
      );
      _landscapeUiApplied = true;
      _portraitFullscreen = false;
    }
    if (_isAndroid) {
      unawaited(_syncAndroidDeviceState());
    }
    BossKeyService.instance.bindPlayer(
      this,
      pause: _pauseForBossKey,
      resume: _resumeFromBossKey,
    );
    _rate = _initialSeriesRate();
    _fit = normalizePlayerFit(_app.playerSettings.fit);
    _volume = _app.playerSettings.volume.clamp(0.0, 1.0).toDouble();
    if (_volume > 0.001) _lastVolume = _volume;
    _danmakuEnabled = _app.danmakuSettings.enabled;
    // 「详情」开关跨启动记忆：上次开着就继续开，关掉也保持关闭。
    _detailsVisible = _app.playerSettings.overlayVisible;
    if (_detailsVisible) _startDetailsTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final opening = _openEpisode(
        index: widget.session.episodeIndex,
        play: widget.preResolvedPlay ?? widget.session.initialPlay,
        startMs: widget.session.startPositionMs,
      );
      await _hydrateDetailFromSession(opening);
    });
  }

  /// 后台补全历史快速起播时的完整选集。
  ///
  /// 等首播及同集重试结束，再把取流进程让给详情请求。
  Future<void> _hydrateDetailFromSession(Future<bool> opening) async {
    final session = widget.session;
    final loader = session.loadFullDetail;
    final openSeq = _openSeq;
    await opening;
    if (_handedToExternalPlayer ||
        loader == null ||
        session.episodeIndex < 0 ||
        session.episodeIndex >= session.episodes.length) {
      return;
    }
    bool isCurrent() =>
        mounted &&
        _openSeq == openSeq &&
        identical(_site, session.site) &&
        _flag == session.flag &&
        identical(_episodes, session.episodes);
    final episode = session.episodes[session.episodeIndex];
    VodDetail? detail;
    while (isCurrent()) {
      // 详情请求期间也可能触发低速换路，等播放器用原选集完成重开。
      final recovery = _driveSwitchDone ?? _autoSwitchDone;
      if (recovery != null) {
        await recovery.future;
        continue;
      }
      if (detail != null) break;
      detail = await _loadHistoryDetail(loader);
      if (detail == null) return;
    }
    if (detail == null || !isCurrent()) return;
    // 旧线路可能已下线/改名：只在完整详情中按唯一精确 URL 或唯一精确集名
    // 换到新线路，不按旧签名或数组下标猜测。
    var targetFlag = detail.episodes[session.flag]?.isNotEmpty == true
        ? session.flag
        : null;
    if (targetFlag == null) {
      if (session.initialPlay == null) {
        final urlHits = <({String flag, int index})>[];
        for (final line in detail.flags) {
          final list = detail.episodeList(line);
          for (var i = 0; i < list.length; i++) {
            if (list[i].url == episode.url) {
              urlHits.add((flag: line, index: i));
            }
          }
        }
        if (urlHits.length == 1) targetFlag = urlHits.single.flag;
      }
      if (targetFlag == null) {
        final flagsByName = <String>[];
        for (final line in detail.flags) {
          final list = detail.episodeList(line);
          final hits = [
            for (var i = 0; i < list.length; i++)
              if (list[i].name == episode.name) i,
          ];
          if (hits.length == 1) flagsByName.add(line);
        }
        if (flagsByName.length == 1) targetFlag = flagsByName.single;
      }
      if (targetFlag == null) {
        AppLog.w('player', '历史记录未能确认同一集，保留原定位并提示确认');
        _toast('历史记录未能确认同一集，已保留原定位，请确认选集');
        return;
      }
    }
    final reloadedEpisodes = detail.episodeList(targetFlag);
    int? matchedIndex;
    if (reloadedEpisodes.isNotEmpty &&
        session.episodeIndex >= 0 &&
        session.episodeIndex < session.episodes.length) {
      final bindOrigin = _ContinuationOrigin(
        detail: detail,
        site: session.site,
        flag: targetFlag,
        index: session.episodeIndex,
        positionMs: 0,
        durationMs: 0,
        episodeName: episode.name,
        memberKey: _sessionMemberKey,
        profileId: _matchProfileId,
        subscriptionKey: _sessionProfileId,
        incognito: _ephemeral || _app.playerSettings.incognito,
      );
      final smart = resolveSameSiteContinuation(
        detail: detail,
        sourceFlag: targetFlag,
        sourceIndex: session.episodeIndex,
        sourceEpisodeName: episode.name,
        targetFlag: targetFlag,
        targetEpisodes: reloadedEpisodes,
        positionMs: 0,
        profileId: _matchProfileId.isEmpty ? null : _matchProfileId,
        siteKey: session.site.key,
        associations: _associationBookNow(bindOrigin),
        memberKey: bindOrigin.memberKey,
        incognito: bindOrigin.incognito,
      );
      if (smart.status == ContinuationStatus.autoPlay && smart.chosen != null) {
        matchedIndex = smart.chosen!.episodeIndex;
      }
    }
    if (matchedIndex == null) {
      // 旧记录可能缺少显式季/集身份：只接受唯一精确 URL 或唯一精确集名，
      // 不使用旧签名/数组下标猜测；都无法确认时保留原定位并提示确认。
      if (session.initialPlay == null) {
        final exactUrl = <int>[];
        for (var i = 0; i < reloadedEpisodes.length; i++) {
          if (reloadedEpisodes[i].url == episode.url) exactUrl.add(i);
        }
        if (exactUrl.length == 1) matchedIndex = exactUrl.first;
      }
      if (matchedIndex == null) {
        final exactName = <int>[];
        for (var i = 0; i < reloadedEpisodes.length; i++) {
          if (reloadedEpisodes[i].name == episode.name) exactName.add(i);
        }
        if (exactName.length == 1) matchedIndex = exactName.first;
      }
    }
    if (matchedIndex == null) {
      AppLog.w('player', '历史记录未能确认同一集，保留原定位并提示确认');
      _toast('历史记录未能确认同一集，已保留原定位，请确认选集');
      return;
    }
    final targetIndex = matchedIndex;
    final episodes = reloadedEpisodes;
    // 补全后的线路/选集也要写回详情，否则底栏选集面板仍只看到旧线路。
    final filledFlag = targetFlag;
    final flags = <String>[...detail.flags];
    if (!flags.contains(filledFlag)) flags.add(filledFlag);
    final updatedDetail = detail.copyWith(
      id: session.detail.id,
      flags: flags,
      episodes: {...detail.episodes, filledFlag: episodes},
    );
    setState(() {
      if (_currentPlayIndex == _index) _currentPlayIndex = targetIndex;
      if (_driveSlowEpisode == _index) _driveSlowEpisode = targetIndex;
      if (_driveSlowSwitchedEpisode == _index) {
        _driveSlowSwitchedEpisode = targetIndex;
      }
      if (_directRetriedEpisode == _index) _directRetriedEpisode = targetIndex;
      if (_serveRetriedEpisode == _index) _serveRetriedEpisode = targetIndex;
      if (_mediaRetriedEpisode == _index) _mediaRetriedEpisode = targetIndex;
      _detail = updatedDetail;
      _flag = targetFlag!;
      _episodes = episodes;
      _index = targetIndex;
    });
    _episodeSheetRevision.value++;
    AppLog.i('player', '历史续播已补全选集 ${episodes.length} 集 flag=$_flag');
  }

  Future<VodDetail?> _loadHistoryDetail(
    Future<VodDetail?> Function() loader,
  ) async {
    try {
      return await loader();
    } catch (e) {
      AppLog.w('player', '历史续播补全选集失败（保持单集）', e);
      return null;
    }
  }

  void _onPlayerValue() {
    final controller = _controller;
    if (controller == null || !mounted || _exiting) return;
    final value = controller.value;
    _syncViewingTracker(value);
    if (!_firstStablePositionLogged &&
        value.isInitialized &&
        value.isPlaying &&
        value.position.inMilliseconds > 0) {
      _firstStablePositionLogged = true;
      AppLog.i(
        'player',
        '首个稳定回报 position=${value.position.inMilliseconds}ms '
            'requested=${_requestedStartMs}ms '
            'delta=${value.position.inMilliseconds - _requestedStartMs}ms',
      );
      _emitPlaybackSignal(
        PlayerPlaybackSignal.started,
        'position=${value.position.inMilliseconds}ms',
      );
    }
    if (const bool.fromEnvironment('MISA_CAPTURE_SMOKE') &&
        !_captureSmokeDone &&
        value.isPlaying) {
      // 实播截图自检：显式 define 下播放稳定 2 秒后保存当前帧。
      _captureSmokeDone = true;
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (mounted) unawaited(_captureCurrentFrame());
      });
    }
    final previousResolution = _resolutionLabel;
    _syncResolutionLabel(value);
    // libmdk 对未知时长的直播会给一个接近 Duration 上限的时长；识别到以后
    // 不再显示进度、弹幕与片头片尾逻辑。
    final live = _live || value.duration > const Duration(hours: 24);
    if (!value.hasError && !live && value.duration.inMilliseconds > 0) {
      _lastGoodDurationMs = value.duration.inMilliseconds;
      if (value.position.inMilliseconds > 0) {
        _lastGoodPositionMs = value.position.inMilliseconds;
      }
    }
    if (value.isPlaying && !_wasPlaying) _pauseIntroDismissed = false;
    _wasPlaying = value.isPlaying;
    final positionChanged = _position != value.position;
    final progressOnly =
        !kIsWeb &&
        (kMisaTv || defaultTargetPlatform == TargetPlatform.windows) &&
        value.isInitialized &&
        !_resolving &&
        !value.hasError &&
        !value.isCompleted &&
        _error.isEmpty &&
        _playing == value.isPlaying &&
        _buffering == value.isBuffering &&
        _live == live &&
        _duration == value.duration &&
        previousResolution == _resolutionLabel &&
        (value.isPlaying || _cursorVisible);
    if (progressOnly) {
      _position = value.position;
      if (_controls &&
          !_mini &&
          !live &&
          (positionChanged ||
              !listEquals(_lastBufferedRanges, value.buffered))) {
        _lastBufferedRanges = value.buffered;
        _timelineTick.value++;
      }
      if (positionChanged &&
          _danmakuEnabled &&
          _danmaku.isNotEmpty &&
          !live &&
          !_mini) {
        _danmakuTick.value++;
      }
    } else {
      setState(() {
        _live = live;
        _position = value.position;
        _duration = value.duration;
        _playing = value.isPlaying;
        _buffering = value.isBuffering;
        if (!value.isPlaying) _cursorVisible = true;
        if (value.hasError) {
          _error = value.errorDescription ?? '播放失败';
          _buffering = false;
        }
      });
    }
    final prefetch = _downloadSettings.prefetch;
    _syncInUsePath(_currentPlay?.url);
    // 唯一预取入口：B 的 PrefetchController 负责成员/网络/预算/取消门控；
    // 旧设备级开关在 _loadDownloadSettings 中迁移为成员设置。
    if ((!_playing || _buffering) && _prefetchTriggered) {
      _prefetch.cancel();
      // 暂停/缓冲只中止当前请求；恢复播放时同一集要能重新建立预取状态。
      _prefetchTriggered = false;
      _prefetchEpisodeKey = '';
    }
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.windows &&
        prefetch.enabled &&
        !_prefetchTriggered &&
        _app.playerSettings.autoPlayNext &&
        !_ephemeral &&
        !_live &&
        !_resolving &&
        _playing &&
        !_buffering &&
        !value.hasError &&
        (_site.isCms || _site.isJarSpider) &&
        _site.playUrl.isEmpty &&
        _index + 1 < _episodes.length &&
        NextEpisodePreload.due(_position, _duration) &&
        !(_app.config?.flags.contains(_flag) ?? false)) {
      unawaited(_requestPrefetch());
    }
    _syncBufferingHint(_buffering);
    _watchBuffer(controller);
    _diagTrackBuffering(value);
    _performanceLog?.update(value);
    if (value.hasError) {
      _diagNotePlaybackFailure();
    }
    if (value.hasError && !_errorLogged) {
      _errorLogged = true;
      AppLog.w(
        'player',
        '播放内核报错：$_error url=${redactUrl(_currentPlay?.url ?? '')}',
      );
    }
    if (value.hasError && !_autoErrorHandled && !_autoSwitching) {
      _autoErrorHandled = true;
      unawaited(
        _scheduleAutoSwitch(
          value.errorDescription ?? '播放失败',
          startMs: value.position.inMilliseconds,
        ),
      );
    }
    _syncSleepInhibitor();
    // 一起看：把本地进度上报给 Syncplay 房间。
    //
    // 房间里每个人都有同样义务上报（不再区分房主 / 观众），否则别人的
    // 前向延迟补偿拿不到你的时间戳。1.5 秒一次足够，Syncplay 本身也有节流。
    if (!_live && _app.watchParty.active) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastPartyPushAt >= 1500) {
        _lastPartyPushAt = now;
        unawaited(_publishPartyState());
      }
    }
    if (!_live && value.isCompleted && !_completedHandled) {
      _completedHandled = true;
      _onCompleted();
    }
    if (!_live &&
        !_outroFired &&
        shouldSkipOutro(
          value.position.inMilliseconds,
          value.duration.inMilliseconds,
          _skipOutro,
          _outroFired,
        )) {
      _outroFired = true;
      _onOutroReached();
    }
  }

  void _onOutroReached() {
    _handleNextEpisodeTrigger(fromCompleted: false);
  }

  Future<bool> _openEpisode({
    required int index,
    PlayResult? play,
    int startMs = 0,
    bool allowLogin = true,
    bool bypassRelay = false,
    bool autoAttempt = false,
    int? retryOf,
    int? validateSourceDurationMs,
    bool ignoreQualityPreference = false,
    List<PlayResult>? remainingChoices,
    bool stayPaused = false,
    bool manualQualityChange = false,
    bool bufferRetry = false,
  }) async {
    final app = _app;
    if (!mounted || _exiting || index < 0 || index >= _episodes.length) {
      return false;
    }
    final localItem = _localItemAt(index);
    if (localItem != null && !localItem.canPlay()) {
      _toast('文件不可用或当前档案无权播放');
      return false;
    }
    // 媒体库的 initialPlay 只携带条目标识。每次起播（含切集）都要向
    // 对应服务器重新获取当前 MediaSourceId 和 PlaySessionId。
    final mediaServer = _detail.sourceKey.startsWith('media:');
    if (mediaServer) play = null;
    _cancelHoldRate();
    _cancelNextCountdown();
    // 新的打开会话作废尚未提交的拖动定位与预览值。
    _progressDragGen++;
    _progressDragOpenSeq = 0;
    _progressDragController = null;
    _progressDragPreview = null;
    _progressDragCancelled = false;
    // 同集重试沿用本次打开的序号，外部切集、换线或重试会作废旧请求。
    if (retryOf != null && retryOf != _openSeq) return false;
    if (!autoAttempt && !bufferRetry) {
      // 用户手动切集 / 重试：作废正在进行的自动换线，并允许重新尝试全部线路。
      _manualSeq++;
      _autoErrorHandled = false;
      _autoTriedAttempts.clear();
      _autoTriedSources.clear();
      _autoSwitchDone = null;
      final done = _autoSearchDone;
      if (done != null && !done.isCompleted) done.complete();
      final sub = _autoSearchSub;
      if (sub != null) unawaited(sub.cancel());
      _autoSearchDone = null;
      _autoSearchSub = null;
      _autoSearchTimer?.cancel();
      _autoSearchTimer = null;
    }
    _driveSlowTimer?.cancel();
    _driveSlowEpisode = -1;
    if (index != _index) {
      _directRetriedEpisode = -1;
      _serveRetriedEpisode = -1;
    }
    // 同一集正在取链时重复点击直接忽略：否则会并发拉多个常驻取流进程、
    // 同时初始化多个 controller，最后真的会同时播放好几份。
    if (play == null && _loadingIndex == index) return false;
    _cancelBufferTimeout();
    _syncBufferingHint(false);
    if (retryOf == null && !bufferRetry && !autoAttempt) _bufferRetried = false;
    _prefetch.cancel();
    _prefetch.releaseActive();
    _prefetchEpisodeKey = '';
    _prefetchTriggered = false;
    PlaybackInUseRegistry.remove(_inUsePath);
    _inUsePath = '';
    final seq = retryOf ?? ++_openSeq;
    // 取链可能需要数秒。收到切换请求后即停止旧画面和声音，同时释放旧内核，
    // 不等新地址返回才停播。新内核仍需等待正常的释放完成。
    if (_controller != null) {
      if (_currentPlayIndex == _index) {
        unawaited(_saveProgress().catchError((_) {}));
      }
      unawaited(_disposeControllerForSwitch(wait: const Duration(seconds: 8)));
    }
    _saveTimer?.cancel();
    setState(() {
      // 切集后取链可能先于建播放器失败。诊断、重试和自动换线必须指向
      // 刚选的那一集，不得沿用上一集的时间轴或清晰度。
      if (_index != index) {
        _index = index;
        if (localItem != null) {
          _detail = _detail.copyWith(
            id: localItem.workId,
            name: localItem.title,
          );
        }
        _currentPlayIndex = null;
        _episodeQualities = null;
        _position = _duration = Duration.zero;
        _lastGoodPositionMs = _lastGoodDurationMs = 0;
      }
      _playing = false;
      _resolving = true;
      _error = '';
    });
    if (retryOf == null) {
      // 新的一次打开：旧播放会话的取消抑制不再适用于新会话。
      _autoAdvanceSuppressedKey = '';
      _countdownSessionKey = '';
    }
    if (retryOf == null &&
        (!autoAttempt ||
            _diagRequestId == null ||
            !PlayDiagnosisRecorder.instance.isRequestOpen(_diagRequestId!))) {
      _diagBeginRequest();
    }
    final diagReq = _diagRequestId;
    final diag = _diagBeginAttempt(
      diagReq,
      retry: retryOf != null || bufferRetry,
      switched: autoAttempt,
    );
    if (play == null) {
      _diagStageStart(diag, PlayStage.link);
    } else {
      // 进入播放器前已完成且没有开始时间：标未知。
      _diagStageUnknown(diag, PlayStage.detail);
      _diagStageUnknown(diag, PlayStage.link);
      _diagStageUnknown(diag, PlayStage.resolve);
    }
    _loadingIndex = play == null ? index : null;
    PlayResult? resolved;
    try {
      resolved = mediaServer
          ? await app.mediaServers.resolveEpisode(
              _detail.sourceKey,
              _episodes[index].url,
            )
          : play ?? await _resolve(index);
      if (play == null) _diagStageEnd(diag, PlayStage.link);
    } catch (e) {
      if (seq != _openSeq || !mounted) {
        _diagFailAttempt(
          diag,
          AttemptOutcome.cancelled,
          DiagnoseFailure.cancelled,
        );
        return false;
      }
      if (play == null) _loadingIndex = null;
      if (play == null) _diagStageEnd(diag, PlayStage.link, failed: true);
      final failure = PlayDiagnosisRecorder.classifyFailure(
        kind: 'link',
        message: '$e',
        timedOut: e is TimeoutException,
      );
      _diagFailAttempt(diag, AttemptOutcome.failed, failure);
      setState(() {
        _resolving = false;
        _buffering = false;
        _error = '取链失败：$e';
      });
      _afterFailure('取链失败：$e', autoAttempt: autoAttempt, startMs: startMs);
      return false;
    }
    if (seq != _openSeq || !mounted) {
      _diagFailAttempt(
        diag,
        AttemptOutcome.cancelled,
        DiagnoseFailure.cancelled,
      );
      return false;
    }
    if (resolved == null) {
      if (play == null) _loadingIndex = null;
      final failure = PlayDiagnosisRecorder.classifyFailure(
        kind: 'link',
        message: 'no address',
      );
      _diagFailAttempt(diag, AttemptOutcome.failed, failure);
      setState(() {
        _resolving = false;
        _buffering = false;
        _error = '没有取到播放地址';
      });
      _afterFailure('没有取到播放地址', autoAttempt: autoAttempt, startMs: startMs);
      return false;
    }
    var target = resolved;
    if (remainingChoices == null) {
      _episodeQualities = null;
      if (resolved.alternatives.isNotEmpty) {
        await _prefsReady;
        if (!mounted || seq != _openSeq) return false;
        final options = EpisodeQualities(resolved);
        _episodeQualities = options;
        target = options.preferred(_qualityPrefs.preferQuality);
        final previous = _currentPlay;
        final quality = previous == null ? '' : EpisodeQualities.key(previous);
        if (bufferRetry && quality.isNotEmpty) {
          target = options.streams.firstWhere(
            (item) => EpisodeQualities.key(item) == quality,
            orElse: () => target,
          );
        }
      }
    }
    if (target.parse != 0 && target.externalLink.isEmpty) {
      _diagStageStart(diag, PlayStage.resolve);
    } else {
      _diagStageUnknown(diag, PlayStage.resolve);
    }
    try {
      if (target.parse != 0 && target.externalLink.isEmpty) {
        target = await resolveParsedPlay(
          context,
          app,
          _site,
          target,
          rawUrl: _episodes[index].url,
        );
        if (seq != _openSeq || !mounted) {
          _diagFailAttempt(
            diag,
            AttemptOutcome.cancelled,
            DiagnoseFailure.cancelled,
          );
          return false;
        }
        _diagStageEnd(diag, PlayStage.resolve);
      }
      // 详情页“立即播放”传来的地址也可能是云播 HTML 页面。
      target = await app.unwrapPlayPage(target);
    } catch (e) {
      if (seq != _openSeq || !mounted) {
        _diagFailAttempt(
          diag,
          AttemptOutcome.cancelled,
          DiagnoseFailure.cancelled,
        );
        return false;
      }
      if (play == null) _loadingIndex = null;
      if (target.parse != 0 && target.externalLink.isEmpty) {
        _diagStageEnd(diag, PlayStage.resolve, failed: true);
      }
      _diagFailAttempt(
        diag,
        AttemptOutcome.failed,
        DiagnoseFailure.parseFailed,
      );
      setState(() {
        _resolving = false;
        _buffering = false;
        _error = '解析播放地址失败：$e';
      });
      _afterFailure('解析播放地址失败：$e', autoAttempt: autoAttempt, startMs: startMs);
      return false;
    }
    if (seq != _openSeq || !mounted) {
      _diagFailAttempt(
        diag,
        AttemptOutcome.cancelled,
        DiagnoseFailure.cancelled,
      );
      return false;
    }
    // 源站把海报 / 截图当播放地址返回：fvp/libmdk 在图像解码路径上可能整进程闪退，
    // 打开前直接拦下并提示换线路。
    if (target.playable && looksLikeImageMediaUrl(target.url)) {
      if (play == null) _loadingIndex = null;
      AppLog.w('player', '拒绝播放图片地址 ${redactUrl(target.url)}');
      _diagFailAttempt(diag, AttemptOutcome.failed, DiagnoseFailure.linkFailed);
      setState(() {
        _error = '该线路返回的是图片地址（源站解析异常），请改用其他线路';
        _resolving = false;
        _buffering = false;
      });
      _afterFailure('该线路返回的是图片地址', autoAttempt: autoAttempt, startMs: startMs);
      return false;
    }
    if (!target.playable) {
      // 换集时没登录对应网盘：直接弹扫码，成功后自动重试一次。
      // 可选增强（哔哩）跳过：没 Cookie 也会回低画质直链，重试只会白跑一次。
      if (allowLogin) {
        final hint = driveHintFromMessage(target.message);
        if (hint != null && hint.supported && !hint.optional) {
          if (!mounted) return false;
          final ready = await promptDriveLogin(
            context,
            hint,
            message: target.message,
          );
          if (seq != _openSeq || !mounted) return false;
          if (ready) {
            _loadingIndex = null;
            return _openEpisode(
              index: index,
              startMs: startMs,
              allowLogin: false,
              autoAttempt: autoAttempt,
              retryOf: seq,
            );
          }
        }
      }
      if (play == null) _loadingIndex = null;
      final message = target.message.isEmpty ? '无法播放这一集' : target.message;
      _diagFailAttempt(
        diag,
        AttemptOutcome.failed,
        PlayDiagnosisRecorder.classifyFailure(kind: 'link', message: message),
      );
      setState(() {
        _error = message;
        _resolving = false;
      });
      _afterFailure(message, autoAttempt: autoAttempt, startMs: startMs);
      return false;
    }
    if (play == null) _loadingIndex = null;
    final handoff = widget.onInitialPlayResolved;
    if (handoff != null && seq == 1 && !_handedToExternalPlayer) {
      bool current() => mounted && !_exiting && seq == _openSeq;
      final opened = await handoff(
        target,
        current,
        () => _handedToExternalPlayer = true,
      );
      if (!current()) return false;
      if (opened) {
        await _exitPage();
        return true;
      }
    }
    // ★ 这条线路先前已被证实「网盘直链读不出尾部索引」，直接走壳内取流。
    //
    //   否则用户每换一集都要再白等一次 25 秒超时（实测 18:11:53 → 18:12:18
    //   点 E08 白等 25 秒才失败；换到 1.3GB 的 E24 立刻能播 —— 小文件
    //   libmdk 能一路顺读到尾，6GB 的 E08 就永远等不到）。
    //   只对「同一站点 + 同一线路名」生效，换线路不受影响。
    // ★ 这里**不要**加 `play == null`。
    //
    //   `preferServe` 的语义是「这条线路的直链读不动」，和「这一集有没有
    //   预取到地址」无关。加了那个条件后，从详情页点播 / 页面内连点下一集
    //   （`play != null`）都会绕过它，于是每集都要重新走一遍
    //   「直链 → 等判死 → 换壳内」。
    //
    //   实测代价（2026-11-18 15:42，E11 那一集）：
    //
    //     15:42:04.323  K8m5IUFf  start=0
    //     15:42:04.524  206 len=8388608          首段 8MB，0.2 秒
    //     15:42:05.070  K8m5IUFf  start=8388608
    //     15:42:26.940  K8m5IUFf  start=41943040    ← 22 秒后才要下一段
    //
    //     那一个 32MB 分片拉了 22 秒 = 1.5 MB/s。这 22 秒里僵尸请求全被
    //     拒绝了（日志只有「拒绝僵尸请求」，零字节）—— 不是带宽被分走，
    //     是这条直链本身就这么慢。
    //
    //   去掉条件后：第一集判死一次（约 6 秒），后续每集直接从壳内取流
    //   （约 5 秒），不再每集白等 20 秒，也不再产生僵尸播放器。
    final preferServe =
        _driveServePreferred.contains('${_site.key}|$_flag') &&
        _site.isJarSpider &&
        !bypassRelay;
    if (preferServe && PlayPageUnwrap.isDriveCdnUrl(target.url)) {
      AppLog.i(
        'player',
        '该线路直链读不动，直接走壳内取流 index=$index url=${redactUrl(target.url)}',
      );
      final warm = await app.sourceService.replayViaServe(
        site: _site,
        config: app.config ?? const SiteConfig(),
        flag: _flag,
        rawUrl: _episodes[index].url,
      );
      if (seq != _openSeq || !mounted) return false;
      if (warm != null && warm.playable) {
        target = warm;
      } else {
        AppLog.w('player', '壳内取流未取到，本次仍用直链 index=$index');
        _driveServePreferred.remove('${_site.key}|$_flag');
      }
    }
    // 打开前的「64KB 头体检」曾经在这里：拉文件头看 SeekHead 有没有 Cues 指针，
    // 没有就直接走壳内取流。2026-11-17 全天实测 41 次体检里 **判出 linearOnly
    // 0 次** —— 能取到头的文件（26 次）SeekHead 里都写了 Cues，取不到头的
    // （11 次 403）只能回 unknown。也就是说它一次都没能省下看门狗的时间，
    // 反而每次白花 0.2~0.6 秒。已删除，统一由下面的顺读看门狗负责。
    if (bypassRelay) {
      _diagStageUnknown(diag, PlayStage.relay);
    } else {
      _diagStageStart(diag, PlayStage.relay);
    }
    final source = bypassRelay
        ? target
        : app.preparePlay(target, forceRelay: true);
    if (!bypassRelay) _diagStageEnd(diag, PlayStage.relay);
    if (diag != null) {
      if (bypassRelay) {
        diag.setRelayThroughput(ThroughputAvailability.directNoRelay);
      } else {
        // PlaySpeedMeter.instance 是全进程共享计数器，无法稳定归属当前线路。
        diag.setRelayThroughput(
          ThroughputAvailability.unattributedSharedCounter,
        );
      }
    }
    _currentPlay = target;
    _currentPlayIndex = index;
    // 媒体服务器切集：历史键必须跟着实际播放条目的 itemId 走，
    // 否则本集进度会记到最初选中的那一集上。
    _syncMediaServerItemId(index);
    // 媒体服务器条目：换条目先释放旧时间轴，再异步取章节/Trickplay。
    _disposeMediaTimeline();
    _loadMediaServerTimeline(index);
    final resource = '${_detail.sourceKey}|${_detail.id}';
    final episodeKey = _episodeKey(index);
    final skip = _ephemeral ? null : app.skipFor(resource, episodeKey);
    final effectiveStart = startMs > 0 ? startMs : (skip?.intro ?? 0) * 1000;
    setState(() {
      _index = index;
      _resolving = true;
      _error = '';
      _buffering = true;
      _completedHandled = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _resetSubtitles();
      _sidecars = target.sidecars.isNotEmpty
          ? target.sidecars
          : resolved!.sidecars;
      _resetDanmaku();
      _skipIntro = skip?.intro ?? 0;
      _skipOutro = skip?.outro ?? 0;
      _skipInheritedFrom = skip?.inheritedFrom ?? '';
      _outroFired = false;
      _sleepEndedEpisode = false;
      _pauseIntroDismissed = false;
      _lastGoodPositionMs = 0;
      _lastGoodDurationMs = 0;
      _audioOptions = const [];
      _activeAudio = null;
      _errorLogged = false;
      _mediaStats = null;
      _resolutionLabel = '';
      _netSmoother.reset();
      // 换集/换线路：中继的累计字节归零，否则上一集的流量会算进本集速度。
      PlaySpeedMeter.instance.reset();
      _live = false;
    });
    // 换集 / 换线路：立刻掐掉中继上一条播放的转发会话。
    //
    // 播放器换 URL 时不会通知中继，旧那一集的转发会继续从上游拉数据 ——
    // 实测 2026-11-18 13:21：82.2GB 奥德赛开播后，前一部「复仇者联盟」
    // （Ent9tGSS）的上游连接还在拉，一直拉到 13:21:58。结果是同一个 CDN
    // 连接池被多个片分掉：单独跑 32MB 分片能到 12.27 MB/s，实际播放只有
    // 4.47 MB/s，而这条片码率 5.90 MB/s —— 立刻卡。
    LocalRelay.instance.releasePlaySessions();
    // ★ 这一集如果之前被判死过，先解除标记 —— 用户主动点回来就该给它
    //   一次机会。真读不动的话看门狗 2.5 秒会再判一次，代价可接受。
    LocalRelay.instance.revivePlayTarget(target.url);
    // ★ 同时清空探针窗口。这里正好是「确实换片了」的语义边界。
    //
    //   探针现在是滑动时间窗口，不清就会把上一集的样本带进新一集：
    //   实测 2026-11-18 14:00:45 直链判死后换到 `/chunk`，chunk 自己只发了
    //   1 条请求，但窗口里还积压着 9 条直链的样本 —— 250 毫秒后
    //   `looksSequentialOnly()` 仍然成立，刚打开的 chunk 立刻被判死。
    //
    //   放在这里而不是 `_watchSequentialOnly()` 里，是因为后者每个实例都会
    //   调一次，连点几集时会互相清空（那正是上一版的 bug）。
    PlaySeekProbe.instance.reset();
    // 取链与正常旧内核释放并行，创建新内核前仍等待释放。
    final pendingDispose = _controllerDisposePending;
    if (pendingDispose != null) await pendingDispose;
    if (seq != _openSeq || !mounted) return false;
    AppLog.i(
      'player',
      '开始打开 ${_detail.name} · ${_episodeName.isEmpty ? '正片' : _episodeName} '
          'url=${redactUrl(source.url)}',
    );
    var attemptInitialized = false;
    PlayResponseWatch? responseWatch;
    try {
      // 本地文件必须走 DataSourceType.file：fvp 只在该类型下解码百分号编码，
      // 否则中文目录/文件名的 file URI 会被当成不可播放的网络地址。
      final localPath = localMediaFilePath(source.url);
      final playbackUrl =
          !bypassRelay &&
              !_viewerBlocked &&
              app.preloadEnabled &&
              source.headers.isEmpty &&
              index < _episodes.length
          ? _prefetch.playbackUrl(
              workId: '$_prefetchWorkId|$_flag',
              episodeToken: _prefetchTokenAt(index),
              rawUrl: _episodes[index].url.trim(),
              sourceUrl: source.url,
            )
          : source.url;
      final controller = localPath != null
          ? VideoPlayerController.file(
              File(localPath),
              viewType: _useSurfaceView
                  ? VideoViewType.platformView
                  : VideoViewType.textureView,
            )
          : VideoPlayerController.networkUrl(
              Uri.parse(playbackUrl),
              httpHeaders: source.headers,
              // 安卓走 SurfaceView：独立显示层，帧率与屏幕刷新同步、不撕裂。
              viewType: _useSurfaceView
                  ? VideoViewType.platformView
                  : VideoViewType.textureView,
            );
      _controller = controller;
      bool isCurrent() =>
          mounted && seq == _openSeq && identical(_controller, controller);
      controller.addListener(_onPlayerValue);
      // 4K / HDR 线路经过本机中继时，个别清单会让 fvp 一直没首帧；
      // 25 秒没有初始化完成就放弃，后面会尝试绕过中继直连。
      //
      // ★ 但「等满 25 秒」对大文件网盘直链来说太浪费：实测 libmdk 打开
      //   夸克 6.0GB mkv 时会从 0 开始纯顺序读，25 秒只走到 209MB，
      //   期间**没有任何请求落在文件尾部**（Cues 索引在 6.42GB）。
      //   这种模式注定打不开 —— 等 25 秒只是让用户多黑屏 20 秒。
      //   所以并行挂一个看门狗：中继的 PlaySeekProbe 一旦确认「只顺读、
      //   从不摸尾部、5 秒还不到 20%」，就提前放弃这一次，立刻换壳内取流。
      final initSw = Stopwatch()..start();
      _diagStageStart(diag, PlayStage.init);
      final deathWatch = _watchSequentialOnly(source.url);
      if (LocalRelay.instance.isRelayUrl(playbackUrl)) {
        responseWatch = PlayResponseWatch.start(playbackUrl);
      }
      try {
        await Future.any<void>([
          controller.initialize().timeout(const Duration(seconds: 25)),
          deathWatch.future,
        ]);
        if (!isCurrent()) return false;
        if (deathWatch.fired()) {
          // 看门狗先到：抛一个带标记的超时，让下面的失败分支走「换路重取」。
          //
          // ★ 同时打上「这只内核已判死」的标记：它正卡在原生 prepare 里
          //   （顺序扫 Cues），dispose 一定等到超时。换路时不该为它再等 8 秒。
          _deadControllerPending = true;
          // ★★ 立刻掐掉这条已经判死的直链转发。
          //
          //   不掐的话，从判死到换路取链成功之间（实测 14:00:45.25 →
          //   14:00:53.02，约 8 秒）旧连接还在从 CDN 拉 32MB 分片 ——
          //   日志里 14:00:47 / 14:00:49 / 14:00:52 三条 `bytes=...` 就是它。
          //   这 8 秒的带宽全是浪费，而且会和壳内取流抢同一个 CDN 名额。
          AppLog.i('player', '判死的直链连接立刻释放');
          LocalRelay.instance.releasePlaySessions();
          throw TimeoutException(
            '顺序读 ${PlaySeekProbe.instance}',
            const Duration(seconds: 25),
          );
        }
      } finally {
        responseWatch?.close();
        deathWatch.cancel();
      }
      _diagStageEnd(diag, PlayStage.init);
      attemptInitialized = true;
      // 没有真实首帧事件：只记录初始化完成，不用播放标志冒充首帧。
      diag?.firstFrameUnavailable();
      AppLog.i(
        'player',
        '打开就绪 ${_episodeName.isEmpty ? '正片' : _episodeName} '
            'initialize=${initSw.elapsedMilliseconds}ms',
      );
      // 缓冲参数要在起播前设好：fvp 的 bufferRange 只影响后续拉流。
      _applyBufferRange(controller);
      // 音量标准化只作用于 libmdk 真实输出链；关闭时写空图恢复原输出。
      _applyAudioNormalize(controller);
      final live = _detectLive(controller);
      _live = live;
      // 02C：自动选源的实际画质校验；低于用户画质偏好时不做静默降级，
      // 结束本次尝试让自动流程继续尝试下一候选。
      if (autoAttempt &&
          !ignoreQualityPreference &&
          _qualityPrefs.strictQualityFilter &&
          !live &&
          _qualityPrefs.preferQuality != QualityPreference.auto) {
        final stats = _readMediaStats();
        final height = stats != null && stats.height > 0
            ? stats.height
            : controller.value.size.height.round();
        final minHeight = _qualityPrefs.preferQuality == QualityPreference.uhd4k
            ? 1800
            : 1000;
        if (height > 0 && height < minHeight) {
          AppLog.i(
            'player',
            '自动候选画质 ${height}p 低于硬筛选偏好 '
                '${_qualityPrefs.preferQuality.name}，主动略过（不计入健康失败）',
          );
          _toast('当前候选画质（${height}p）低于画质筛选条件，正在尝试下一候选');
          _diagFailAttempt(
            diag,
            AttemptOutcome.cancelled,
            DiagnoseFailure.cancelled,
          );
          await _disposeControllerForSwitch();
          return false;
        }
      }
      await controller.setPlaybackSpeed(_rate);
      if (!isCurrent()) return false;
      await controller.setVolume(_volume);
      if (!isCurrent()) return false;
      final durationMs = controller.value.duration.inMilliseconds;
      // 片头记录/续播位置可能超过片长：越界就不跳；匹配续播还必须在
      // 选中控制器初始化后校验真实时长（版本/时长证据不足时绝不盲目 seek）。
      var appliedStart = live ? 0 : effectiveStart;
      if (!live && appliedStart > 0 && autoAttempt) {
        // 自动续播路径：目标过短、片长不相容或无法判断时跳过本候选，
        // 不静默改成从头播放、不落历史，交给后续候选或用户确认。
        String? skipReason;
        if (durationMs <= 0) {
          skipReason = '目标时长未知，无法确认时间轴';
        } else if (appliedStart >= durationMs - 1000) {
          skipReason = '目标时长短于续播位置';
        } else if (validateSourceDurationMs != null &&
            validateSourceDurationMs > 0) {
          final diff = (durationMs - validateSourceDurationMs).abs();
          final threshold = validateSourceDurationMs * 0.1 > 120000
              ? validateSourceDurationMs * 0.1
              : 120000.0;
          if (diff > threshold) {
            skipReason = '目标片长与原版本差异明显';
          }
        }
        if (skipReason != null) {
          AppLog.i('player', '自动续播候选不兼容（$skipReason），跳过并继续下一候选');
          _diagFailAttempt(
            diag,
            AttemptOutcome.cancelled,
            DiagnoseFailure.cancelled,
          );
          await _disposeControllerForSwitch();
          if (mounted && seq == _openSeq) {
            setState(() {
              _resolving = false;
              _buffering = false;
              _playing = false;
            });
          }
          return false;
        }
      } else if (!live && appliedStart > 0) {
        if (durationMs > 0) {
          if (appliedStart >= durationMs - 1000) {
            appliedStart = 0;
            if (validateSourceDurationMs != null) {
              _toast('目标线路时长短于当前进度，已改为从头播放');
            }
          }
          if (validateSourceDurationMs != null &&
              validateSourceDurationMs > 0) {
            final diff = (durationMs - validateSourceDurationMs).abs();
            final threshold = validateSourceDurationMs * 0.1 > 120000
                ? validateSourceDurationMs * 0.1
                : 120000.0;
            if (diff > threshold) {
              appliedStart = 0;
              _toast('目标线路片长与当前版本差异明显，已改为从头播放');
            }
          }
        } else if (validateSourceDurationMs != null) {
          // 目标时长未知时无法验证时间轴，不冒险带入进度。
          appliedStart = 0;
        }
      }
      if (appliedStart > 0) {
        await controller.seekTo(Duration(milliseconds: appliedStart));
      }
      if (!isCurrent()) return false;
      _requestedStartMs = appliedStart;
      _firstStablePositionLogged = false;
      if (!stayPaused) await controller.play();
      if (!isCurrent()) return false;
      _diagFreezeStartup(diag);
      AppLog.i(
        'player',
        '打开成功 ${_detail.name} · ${_episodeName.isEmpty ? '正片' : _episodeName} '
            'url=${redactUrl(source.url)}',
      );
      _mediaRetriedEpisode = -1;
      _directRetriedEpisode = -1;
      _serveRetriedEpisode = -1;
      setState(() {
        _resolving = false;
        _buffering = controller.value.isBuffering;
        _live = live;
        _position = controller.value.position;
        _duration = controller.value.duration;
        _playing = controller.value.isPlaying;
      });
      // play() 可能已经发出最后一次 buffering 回调，不能再等下一次回调才计时。
      _syncBufferingHint(_buffering);
      _startPerformanceLog(diag, controller);
      _syncSleepInhibitor();
      _syncAudioTracks(controller);
      if (!live) unawaited(_autoRestoreSubtitle(controller));
      if (!bypassRelay && PlayPageUnwrap.isRangeThrottledDriveCdn(target.url)) {
        _watchDriveThroughput(
          index: index,
          target: target,
          startMs: appliedStart,
        );
      }
      _watchBuffer(controller);
      _applyVideoAspect(controller);
      if (!_ephemeral) {
        final session = widget.session;
        final temporaryHistoryPlaylist = session.isHistoryPlaceholder(
          _episodes,
        );
        await app.recordHistory(
          detail: _detail,
          site: _site,
          flag: _flag,
          episodeName: _episodeName,
          episodeIndex: session.persistentEpisodeIndex(_episodes, _index),
          url: target.url,
          rawUrl: temporaryHistoryPlaylist && session.initialPlay != null
              ? ''
              : _episodes[_index].url,
          headers: target.headers,
          positionMs: appliedStart,
          totalEpisodes: _episodes.length,
          viewerId: session.viewerId,
          viewerSessionId: session.viewerSessionId,
        );
      }
      if (!isCurrent()) return false;
      _startSaveTimer();
      _showControls();
      if (_danmakuEnabled && !live && _danmakuMatch.value == null) {
        unawaited(_loadDanmaku());
      }
      return true;
    } catch (e) {
      // ★ 先记日志，再判断要不要继续。
      //
      //   原先是「seq 变了 / 页面已关 → 直接 return false」，连日志都不打。
      //   结果：用户点一条卡死的线路，25 秒超时之后**日志里什么都没有**，
      //   既看不到超时、也看不到「改用直连重试」—— 排查时只能靠猜。
      //   实测 13:49:44 与 13:51:01 两次点 5.7GB E05 就是这样：只有
      //   「开始打开」，之后 129 秒一片空白。
      //
      //   日志是观测手段，不该被状态守卫吞掉；`seq`/`mounted` 只决定后面
      //   要不要 setState / 自动重试。
      final stale = seq != _openSeq;
      AppLog.e(
        'player',
        '打开失败 ${_detail.name} · ${_episodeName.isEmpty ? '正片' : _episodeName} '
            '${stale ? '(已切走) ' : ''}url=${redactUrl(target.url)}',
        e,
      );
      if (stale || !mounted) {
        _diagFailAttempt(
          diag,
          AttemptOutcome.cancelled,
          DiagnoseFailure.cancelled,
        );
        return false;
      }
      final timedOut = e is TimeoutException;
      final upstreamStatus = attemptInitialized ? null : responseWatch?.status;
      final rejected = upstreamStatus != null && upstreamStatus >= 400;
      final diagFailure = timedOut && !rejected
          ? DiagnoseFailure.initTimeout
          : PlayDiagnosisRecorder.classifyFailure(
              upstreamStatus: upstreamStatus,
              kind: _looksLikeDashUrl(target.url) ? 'format' : 'init',
              message: '$e',
            );
      if (diag != null && diag.startupSucceeded) {
        // 已起播后的异常单独记录为播放中断，不抹掉起播成功结果。
        _diagNotePlaybackFailure();
      } else {
        if (!attemptInitialized) {
          _diagStageEnd(diag, PlayStage.init, failed: true);
        }
        _diagFailAttempt(diag, AttemptOutcome.failed, diagFailure);
      }
      // ★ 网盘直链读不出索引 → 立刻改用壳内 serve host 的 `/chunk` 重取。
      //
      //   必须放在 dispose **之前**：`VideoPlayerController.dispose()` 第一件事是
      //   `await _creatingCompleter!.future`，而 prepare 卡住时它不返回，这里要
      //   白等 5 秒（实测 18:12:18 失败 → 18:12:23 才走到下面的分支）。
      //   更糟的是这 5 秒里用户往往已经点了别的线路，`seq` 一变，换路分支就
      //   永远进不去 —— 18:11:53 那次就是这样：失败后 0.9 秒用户换了 E24，
      //   日志里连一条「改用壳内取流」都没有。
      //
      //   实测依据（2026-11-17 18:11:53，玩偶「嫁金钗」[6.0GB]E08.mkv，夸克直链）：
      //     libmdk 从 0 开始按 32MB 步长纯顺序读，25 秒只走到 209MB / 6422MB，
      //     期间**一次也没请求文件尾部**；mkv 的 Cues 索引在文件尾，
      //     读不到索引就只有黑屏。同一部剧的「叫金钗 DV」走 JVM `/chunk`：
      //     18:13:50 开始 → 18:13:53 就绪，initialize=2768ms。
      final driveDirect = PlayPageUnwrap.isDriveCdnUrl(target.url);
      if (!autoAttempt &&
          timedOut &&
          driveDirect &&
          _serveRetriedEpisode != index &&
          _site.isJarSpider &&
          index >= 0 &&
          index < _episodes.length) {
        _serveRetriedEpisode = index;
        // 记住「这条线路的网盘直链读不动」：同一线路的下一集直接走壳内取流，
        // 不再让用户每集都白等一次超时。
        _driveServePreferred.add('${_site.key}|$_flag');
        AppLog.w(
          'player',
          '网盘直链读不到索引，改用壳内取流重试 index=$index '
              'url=${redactUrl(target.url)}',
        );
        setState(() {
          _resolving = true;
          _buffering = true;
          _error = '';
        });
        _toast('大文件直链读取超时，正在改用壳内取流');
        final again = await app.sourceService.replayViaServe(
          site: _site,
          config: app.config ?? const SiteConfig(),
          flag: _flag,
          rawUrl: _episodes[index].url,
        );
        if (seq != _openSeq || !mounted) return false;
        if (again == null || !again.playable) {
          AppLog.w('player', '壳内取流也未取到，改走直连（本集不再重试壳内）index=$index');
          // ★ 这里**不能**把 `_serveRetriedEpisode` 重置回 -1。
          //
          //   实测 2026-11-18 11:02:43 → 11:03:02 出现过死循环：壳内取流失败
          //   → 重置标记 → 用直链重开 → 看门狗 2.5 秒又判死 → 再次尝试壳内
          //   → 又失败……每 6.5 秒一轮，用户看到的是「一直在转圈」。
          //
          //   现在保留标记：本集的壳内取流已经试过且失败了，就老实用直链，
          //   由看门狗之外的正常流程处理（`bypassRelay: true` 让 libmdk 自己
          //   去顺序读，5.7GB 虽然慢但不至于原地打转）。
          _driveServePreferred.remove('${_site.key}|$_flag');
          return _openEpisode(
            index: index,
            play: target,
            startMs: startMs,
            bypassRelay: true,
            retryOf: seq,
          );
        }
        return _openEpisode(
          index: index,
          play: again,
          startMs: startMs,
          retryOf: seq,
        );
      }
      await _disposeControllerForSwitch();
      // ★ `await` 之后必须重新检查 mounted：dispose 释放内核可能要几百毫秒，
      //   这期间用户完全可能已经退出播放页（或切集把本页 pop 掉）。
      //   下面几处 `setState` 都在这条 await 之后 —— 漏检会在已销毁的
      //   State 上调 setState，抛 `Null check operator used on a null value`
      //   （栈顶是 framework.dart 的 State.setState）。实测今天报过 6 次，
      //   每次都是「某条线路失败后立刻切集 / 返回」的场景。
      if (seq != _openSeq || !mounted) return false;
      // 加固壳/网盘源的地址是本机 JVM 的 /chunk、/proxy：JVM 已退出或端口没起来时
      // fvp 只会报 invalid or unsupported media。自动重新取链一次（会重起常驻进程）。
      final localSpiderUrl =
          target.url.contains('127.0.0.1') &&
          (target.url.contains('/chunk') || target.url.contains('/proxy'));
      // 已经明确收到 HTTP 拒绝，先用源在同一集提供的其他清晰度。
      // 只消费本次取链的去重候选，不循环重取同一个失效地址。
      final choices =
          remainingChoices ??
          _episodeQualities?.backups(target) ??
          const <PlayResult>[];
      if (!autoAttempt &&
          (manualQualityChange ||
              const {403, 404, 410}.contains(upstreamStatus)) &&
          choices.isNotEmpty) {
        if (manualQualityChange) {
          _toast('所选清晰度无法播放，正在恢复原清晰度');
        } else {
          AppLog.w('player', '上游 HTTP $upstreamStatus，尝试同集备用清晰度');
        }
        return _openEpisode(
          index: index,
          play: choices.first,
          startMs: startMs,
          retryOf: seq,
          remainingChoices: choices.skip(1).toList(growable: false),
          stayPaused: stayPaused,
          ignoreQualityPreference: true,
          validateSourceDurationMs: validateSourceDurationMs,
        );
      }
      // 4K / 大码率清单经中继初始化超时：再试一次直连上游，避免一直转圈。
      // 自动换线尝试不再占用时间做直连重试，直接交给下一条线路。
      if (!autoAttempt &&
          timedOut &&
          !driveDirect &&
          !bypassRelay &&
          source.url != target.url &&
          _directRetriedEpisode != index) {
        _directRetriedEpisode = index;
        AppLog.w(
          'player',
          '初始化超时，改用直连上游地址重试 index=$index url=${redactUrl(target.url)}',
        );
        setState(() {
          _resolving = true;
          _buffering = true;
          _error = '';
        });
        _toast('线路加载超时，正在尝试直连播放');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return _openEpisode(
          index: index,
          play: target,
          startMs: startMs,
          bypassRelay: true,
          retryOf: seq,
        );
      }
      if (!autoAttempt && localSpiderUrl && _mediaRetriedEpisode != index) {
        _mediaRetriedEpisode = index;
        AppLog.w('player', '本机取流地址打不开，自动重新取链一次 index=$index');
        setState(() {
          _resolving = true;
          _error = '';
        });
        _toast('取流进程未就绪，正在重新取链');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        return _openEpisode(
          index: index,
          startMs: startMs,
          retryOf: seq,
          validateSourceDurationMs: validateSourceDurationMs,
        );
      }
      // 远程直链被防盗链拒绝（403 / 过期签名）时，fvp 同样只报
      // `invalid or unsupported media`。历史续播复用的是上一次解析出的地址，
      // 旧记录没存请求头、新记录的头也可能过期 —— 重新取一次链即可恢复。
      final mediaOpenFailed =
          e is PlatformException &&
          '$e'.contains('invalid or unsupported media');
      final canResolveAgain =
          index >= 0 &&
          index < _episodes.length &&
          _episodes[index].url.trim().isNotEmpty &&
          _episodes[index].url != target.url &&
          !_looksLikeDashUrl(target.url);
      if (!autoAttempt &&
          mediaOpenFailed &&
          remainingChoices == null &&
          canResolveAgain &&
          _mediaRetriedEpisode != index) {
        _mediaRetriedEpisode = index;
        AppLog.w(
          'player',
          '播放地址打不开，自动重新取链一次 index=$index url=${redactUrl(target.url)}',
        );
        setState(() {
          _resolving = true;
          _buffering = true;
          _error = '';
        });
        _toast('播放地址可能已过期，正在重新获取');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return _openEpisode(
          index: index,
          startMs: startMs,
          retryOf: seq,
          validateSourceDurationMs: validateSourceDurationMs,
        );
      }
      _mediaRetriedEpisode = -1;
      // DASH(MPD) 线路：内置内核（libmdk + 随包 ffmpeg 只有 muxer、没有 dashdec）
      // 解不了这种清单，fvp 只会回 "invalid or unsupported media"。这不是
      // 网络或防盗链问题，换线路才有用 —— 给出可操作的说明，而不是英文原文。
      // 实测：wex 的 BiliGuard（高中课堂 / 少儿教育）只下发 dash+xml。
      final dashLine = _looksLikeDashUrl(target.url);
      final message = rejected
          ? '上游服务器返回 HTTP $upstreamStatus，请切换线路或更新订阅'
          : timedOut
          ? '播放器加载超时：该线路可能是 4K / HDR 或编码不受支持，请换线路或改用外部播放器'
          : dashLine
          ? '该线路是 DASH(MPD) 格式，内置播放内核不支持；请切换到其它线路'
          : '播放器打开失败：$e';
      // 走到这里可能已经过若干 async 分支，同样要防止在已销毁的 State 上 setState。
      if (seq != _openSeq || !mounted) return false;
      // 自动重试/换线期间不回报失败，只在最终一次失败时通知外部。
      if (!autoAttempt) {
        _emitPlaybackSignal(PlayerPlaybackSignal.failed, message);
      }
      setState(() {
        _resolving = false;
        _buffering = false;
        _error = message;
      });
      _afterFailure(message, autoAttempt: autoAttempt, startMs: startMs);
      return false;
    }
  }

  /// 看门狗：判定「播放器只在纯顺序读、从不 seek 文件尾」就提前失败。
  ///
  /// 实测依据（2026-11-17 18:11:53，玩偶「嫁金钗」[6.0GB]E08.mkv，夸克直链）：
  ///
  /// ```
  /// 18:11:53  Range bytes=0-          → 8MB
  /// 18:11:55  Range bytes=8388608-    → +32MB
  /// 18:11:59  Range bytes=41943040-   → +32MB
  /// …         每 3~5 秒推进 32MB，25 秒共走到 209MB / 6422MB
  /// 18:12:18  打开失败 TimeoutException after 0:00:25
  /// ```
  ///
  /// mkv 的 Cues 索引在文件尾 6.42GB 处，读不到索引就没有首帧。同一部剧的
  /// mp4（1.3GB）第二个请求就是 `bytes=1398159625-`（正好文件尾），968ms 开画。
  ///
  /// 判据全部来自该样本，留足余量：≥3 条请求、走过 <20%、从未摸尾部。
  ///
  /// ★ 观察窗口从 5 秒缩到 2.5 秒（2026-11-17 20:01:24 实测依据）：
  ///   那台盘的 CDN 当时 32MB 一片只要 0.15~3.3 秒，3 条请求在 **5.3 秒**内
  ///   就凑齐了（日志 `requests=3 … elapsed=5329ms`）。判据是「≥3 条请求」，
  ///   时间只是防止刚起播就误判的下限；5 秒这个数字让每一次要换路的情况都
  ///   白等 1.7 秒。缩到 2.5 秒仍比 3 条请求的自然耗时短得多，不会误伤。
  ({Future<void> future, void Function() cancel, bool Function() fired})
  _watchSequentialOnly(String url) {
    var done = false;
    var hit = false;
    final completer = Completer<void>();
    // ★ 这里**不能**调 PlaySeekProbe.instance.reset()。
    //
    //   连点几集时多个播放器实例共存，每个实例进来都重置一次，会把别的实例
    //   刚写入的样本清掉 —— 计时永远从 0 开始，判据永远不成立。
    //   实测 2026-11-18：单独播放能正常判死（13:15 / 13:16 / 13:31），
    //   而 13:23 连续切三集时三次全部走满 25 秒超时，一次都没判死。
    //
    //   现在探针是滑动时间窗口，靠样本自身过期，不需要也不允许外部重置。
    final timer = Timer.periodic(const Duration(milliseconds: 250), (t) {
      if (done) {
        t.cancel();
        return;
      }
      final snap = PlaySeekProbe.instance;
      if (!snap.looksSequentialOnly()) {
        return;
      }
      hit = true;
      done = true;
      t.cancel();
      AppLog.w('player', '判定为纯顺序读（从不 seek 尾部），提前放弃 ${redactUrl(url)} | $snap');
      if (!completer.isCompleted) completer.complete();
    });
    return (
      future: completer.future,
      cancel: () {
        done = true;
        timer.cancel();
      },
      fired: () => hit,
    );
  }

  /// 网盘直链能初始化，但持续低速/缓冲时改用壳内 `/chunk`。
  ///
  /// 直链超时分支只在「完全打不开」时触发；这里补的是「能播但一直缓冲」：
  /// 夸克/UC/百度的部分 CDN 单连接只有 1~2 MB/s，5.2GB 的 4K mkv 会一直转圈。
  /// 采样 `PlaySpeedMeter.totalBytes`，宽限期 8 秒后连续 4 个样本里至少 3 个
  /// buffering 且 3 个低于 2.5 MB/s，才换路，避免起播/seek 被误判。
  void _watchDriveThroughput({
    required int index,
    required PlayResult target,
    required int startMs,
  }) {
    _driveSlowTimer?.cancel();
    _driveSlowEpisode = index;
    if (_driveSlowSwitchedEpisode == index ||
        !_site.isJarSpider ||
        !PlayPageUnwrap.isRangeThrottledDriveCdn(target.url)) {
      return;
    }
    AppLog.i('player', '网盘直链开始监测下行 index=$index url=${redactUrl(target.url)}');
    final started = DateTime.now();
    var lastAt = started;
    var lastBytes = PlaySpeedMeter.instance.totalBytes;
    var samples = 0;
    var stalls = 0;
    var lowSpeed = 0;

    _driveSlowTimer = Timer.periodic(DriveSlowSwitchPolicy.sampleInterval, (
      timer,
    ) {
      final index = _driveSlowEpisode;
      if (!mounted ||
          index < 0 ||
          _index != index ||
          _error.isNotEmpty ||
          _handedToExternalPlayer) {
        timer.cancel();
        return;
      }
      final now = DateTime.now();
      if (now.difference(started) < DriveSlowSwitchPolicy.warmup) {
        lastAt = now;
        lastBytes = PlaySpeedMeter.instance.totalBytes;
        return;
      }
      final bytes = PlaySpeedMeter.instance.totalBytes;
      final elapsedMs = now.difference(lastAt).inMilliseconds;
      final speed = elapsedMs > 0
          ? (bytes - lastBytes) * 1000 / elapsedMs
          : 0.0;
      lastAt = now;
      lastBytes = bytes;
      // 暂停时不采样；buffering 时 _playing 可能仍为 true。
      if (!_playing && !_buffering) return;
      samples++;
      if (_buffering) stalls++;
      if (speed < DriveSlowSwitchPolicy.lowSpeedBytesPerSecond) lowSpeed++;
      if (DriveSlowSwitchPolicy.shouldSwitch(
        samples: samples,
        stallSamples: stalls,
        lowSpeedSamples: lowSpeed,
        isDriveCdn: true,
        isJarSpider: _site.isJarSpider,
        alreadyRetried: _driveSlowSwitchedEpisode == index,
      )) {
        timer.cancel();
        unawaited(
          _switchDriveToServe(index: index, target: target, startMs: startMs),
        );
      }
    });
  }

  Future<void> _switchDriveToServe({
    required int index,
    required PlayResult target,
    required int startMs,
  }) async {
    if (_driveSwitchDone != null ||
        _driveSlowSwitchedEpisode == index ||
        !_site.isJarSpider ||
        !PlayPageUnwrap.isRangeThrottledDriveCdn(target.url) ||
        index < 0 ||
        index >= _episodes.length) {
      return;
    }
    final done = _driveSwitchDone = Completer<void>();
    final openSeq = _openSeq;
    final lineKey = '${_site.key}|$_flag';
    _driveSlowSwitchedEpisode = index;
    _serveRetriedEpisode = index;
    _driveServePreferred.add(lineKey);
    final resume = _controller?.value.position.inMilliseconds ?? startMs;
    AppLog.w(
      'player',
      '网盘直链持续低速，改用壳内取流 index=$index resume=${resume}ms '
          'url=${redactUrl(target.url)}',
    );
    _toast('网盘直链速度过慢，正在改用壳内取流');
    try {
      final again = await _app.sourceService.replayViaServe(
        site: _site,
        config: _app.config ?? const SiteConfig(),
        flag: _flag,
        rawUrl: _episodes[index].url,
      );
      if (!mounted || _openSeq != openSeq) return;
      if (again == null || !again.playable) {
        _driveServePreferred.remove(lineKey);
        AppLog.w('player', '壳内取流未取到，保持当前直链 index=$index');
        _toast('壳内取流未取到，继续使用当前直链');
        return;
      }
      await _openEpisode(
        index: index,
        play: again,
        startMs: resume,
        retryOf: openSeq,
      );
    } finally {
      _driveSwitchDone = null;
      done.complete();
    }
  }

  Future<PlayResult?> _resolve(int index) async {
    if (index < 0 || index >= _episodes.length) return null;
    final localItem = _localItemAt(index);
    if (localItem != null) {
      if (!localItem.canPlay()) return null;
      final path = localItem.episode.url;
      return PlayResult(
        url: path.startsWith('/') ? Uri.file(path).toString() : path,
      );
    }
    final resolveEpisode = widget.session.resolveEpisode;
    if (resolveEpisode != null && _detail == widget.session.detail) {
      return resolveEpisode(index);
    }
    final app = _app;
    if (_detail.sourceKey.startsWith('media:')) {
      return app.mediaServers.resolveEpisode(
        _detail.sourceKey,
        _episodes[index].url,
      );
    }
    return resolveSubscriptionEpisode(
      context,
      app,
      _site,
      _flag,
      _episodes[index].url,
    );
  }

  /// 一次播放失败后的收尾：手动播放才触发自动换线，自动尝试由外层继续。
  void _afterFailure(
    String reason, {
    required bool autoAttempt,
    int startMs = 0,
  }) {
    if (autoAttempt) return;
    if (!_app.playerSettings.autoSwitchLine || _ephemeral) {
      _diagEndRequest(RequestOutcome.failed, _lastDiagFailure);
      return;
    }
    // startMs 是这一次打开想要的起播位置；不能拿全局 _position 代替，
    // 否则「上一集播到 30 分钟、这一集取链失败」会把这一集也跳到 30 分钟。
    unawaited(_scheduleAutoSwitch(reason, startMs: startMs));
  }

  /// 当前成员 + 当前订阅的关联账本（持久化决定）。
  AssociationBook _associationBookNow(_ContinuationOrigin origin) {
    try {
      return AssociationStore(_app.store).bookFor(
        memberKey: origin.memberKey,
        subscriptionKey: origin.subscriptionKey,
      );
    } catch (_) {
      return AssociationBook();
    }
  }

  Future<void> _recordAssociationDecision({
    required _ContinuationOrigin origin,
    required SourceBean candidateSite,
    required VodDetail candidateDetail,
    required String flag,
    required String episodeName,
    required AssociationState state,
    required bool automatic,
    VodItem? candidateItem,
  }) async {
    if (origin.incognito) return;
    try {
      final store = AssociationStore(_app.store);
      final pairKey = crossSourceAssociationPairKey(
        sourceDetail: origin.detail,
        sourceSiteKey: origin.site.key,
        sourceProfileId: origin.profileId,
        candidateDetail: candidateDetail,
        candidateSiteKey: candidateSite.key,
        candidateItem: candidateItem,
      );
      final canonical = canonicalWorkKey(
        subscriptionKey: origin.subscriptionKey,
        name: origin.detail.name,
        year: origin.detail.year,
        type: origin.detail.type,
      );
      // 决定 ID 必须包含候选条目身份：同站同线路的两个不同条目不能共用一条决定。
      final itemId = candidateItem?.id.trim().isNotEmpty == true
          ? candidateItem!.id.trim()
          : candidateDetail.id;
      final decision = AssociationDecision(
        id:
            '$canonical|${origin.memberKey}|${candidateSite.key}|'
            '${candidateDetail.id}|$itemId|$flag',
        memberKey: origin.memberKey,
        subscriptionKey: origin.subscriptionKey,
        canonicalKey: canonical,
        pairKey: pairKey,
        siteKey: candidateSite.key,
        flag: flag,
        episodeName: episodeName,
        sourceTitle: origin.detail.name,
        sourceSiteKey: origin.site.key,
        sourceFlag: origin.flag,
        sourceEpisodeName: origin.episodeName,
        state: state,
        decidedBy: automatic
            ? AssociationEvidence.trustedMetadata
            : AssociationEvidence.human,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (automatic) {
        // 自动路径只记录可信候选，不写人工事实、不占人工撤销栈。
        if (decision.state != AssociationState.candidate ||
            decision.decidedBy != AssociationEvidence.trustedMetadata) {
          return;
        }
        await store.applyAutomaticSuggestion(
          decision,
          incognito: origin.incognito,
        );
      } else {
        await store.humanDecision(decision, incognito: origin.incognito);
      }
    } catch (e) {
      AppLog.w('player', '保存关联决定失败：$e');
    }
  }

  /// 当前源线路全部失败后，换到其他源的同名资源继续尝试。
  Future<void> _scheduleAutoSwitch(String reason, {int startMs = 0}) async {
    if (_autoSwitching || !mounted) return;
    if (!_app.playerSettings.autoSwitchLine || _ephemeral) return;
    final done = _autoSwitchDone = Completer<void>();
    final manual = _manualSeq;
    // 固定原始播放目标：同站尝试失败/状态被改写后，跨源仍按最初详情、
    // 线路、集下标、位置、时长、成员与订阅判断。
    final origin = _captureContinuationOrigin(startMs: startMs);
    try {
      // 旧 controller 必须在下一只初始化前彻底释放；否则 fvp/libmdk 的
      // 销毁与初始化并发会把播放内核拖崩。失败时旧画面也可能还在放。
      await _disposeControllerForSwitch();
      if (!mounted || manual != _manualSeq) return;
      _autoTriedAttempts.add(
        _attemptKey(
          origin.site.key,
          origin.detail.id,
          origin.flag,
          origin.episodeName,
        ),
      );
      final associations = _associationBookNow(origin);
      for (final flag in nextLineCandidates(origin.detail.flags, origin.flag)) {
        if (!mounted || manual != _manualSeq) return;
        final episodes = origin.detail.episodeList(flag);
        if (episodes.isEmpty) continue;
        // 同站自动换线与手动/跨源共用同一屏蔽判断。
        final lineKey = SourceQualityScorer.lineKeyFor(
          origin.profileId,
          origin.site.key,
          flag,
        );
        if (_qualityPrefs.blockedLines.contains(lineKey)) continue;
        final match = resolveSameSiteContinuation(
          detail: origin.detail,
          sourceFlag: origin.flag,
          sourceIndex: origin.index,
          targetFlag: flag,
          targetEpisodes: episodes,
          positionMs: origin.positionMs,
          profileId: origin.profileId,
          siteKey: origin.site.key,
          sourceDurationMs: origin.durationMs > 0 ? origin.durationMs : null,
          associations: associations,
          memberKey: origin.memberKey,
          incognito: origin.incognito,
          sourceEpisodeName: origin.episodeName,
        );
        // 同站自动换线也只接受强阳性唯一同集；歧义/版本冲突等不自动猜。
        if (match.status != ContinuationStatus.autoPlay ||
            match.chosen == null ||
            match.chosen!.requiresConfirmation) {
          continue;
        }
        final chosen = match.chosen!;
        final index = chosen.episodeIndex;
        if (index < 0 || index >= episodes.length) continue;
        final key = _attemptKey(
          origin.site.key,
          origin.detail.id,
          flag,
          episodes[index].name,
        );
        if (!_autoTriedAttempts.add(key)) continue;
        AppLog.i('player', '自动换线路 ${origin.flag} → $flag index=$index');
        final snapshot = _capturePlayerSnapshot();
        _applyAutoAttempt(origin.site, origin.detail, flag, episodes, index);
        final ok = await _openEpisode(
          index: index,
          startMs: chosen.suggestedStartMs ?? origin.positionMs,
          allowLogin: false,
          autoAttempt: true,
          validateSourceDurationMs: origin.durationMs > 0
              ? origin.durationMs
              : null,
        );
        if (ok) {
          _toast('线路「${origin.flag}」播放失败，已自动切换到「$flag」');
          return;
        }
        _restorePlayerSnapshot(snapshot);
        if (!mounted || manual != _manualSeq) return;
      }
      await _tryOtherSources(reason: reason, origin: origin, manual: manual);
    } finally {
      if (identical(_autoSwitchDone, done)) _autoSwitchDone = null;
      if (!done.isCompleted) done.complete();
    }
  }

  /// 当前源没有可用线路时，流式消费搜索结果并提前验证可信候选。
  Future<void> _tryOtherSources({
    required String reason,
    required _ContinuationOrigin origin,
    required int manual,
  }) async {
    if (!mounted || manual != _manualSeq) return;
    _activeContinuationOrigin = origin;
    setState(() {
      _resolving = true;
      _buffering = true;
      _error = '';
    });
    _toast('本源线路不可用，正在搜索其他源的《${origin.detail.name}》…');
    final app = _app;
    final searchTitle = ArtworkService.dramaTitle(origin.detail.name).trim();
    final keyword = searchTitle.isEmpty ? origin.detail.name : searchTitle;
    final targetTitle = titleSignature(
      ArtworkService.dramaTitle(origin.detail.name),
    );
    final targetYear = origin.detail.year.trim();
    AppLog.i('player', '自动换源搜索 $keyword（资源名 ${origin.detail.name}）');
    final filter = app.contentFilter;
    final sites = filter.active
        ? app.usableSites.where((s) => !filter.blocksSource(s)).toList()
        : app.usableSites;
    final autoFilter = AutoSwitchSearchFilter(
      titleKeyOf: (name) => titleSignature(ArtworkService.dramaTitle(name)),
      sourceTitleKey: targetTitle,
      sourceYear: targetYear,
      sourceType: origin.detail.type,
      sourceExternalIds: parseExternalIds(origin.detail.remarks),
    );
    final blockedSiteKeys = <String>{
      for (final s in sites)
        if (_qualityPrefs.isSourceBlocked(origin.profileId, s.key)) s.key,
      ..._qualityPrefs.blockedSources,
    };
    final stream = app.searchService.search(
      keyword,
      sites,
      blockedSources: blockedSiteKeys,
      autoFilter: autoFilter,
    );
    final fetched = <String, List<VodItem>>{};
    final autoExcluded = <String, String>{};
    final done = _autoSearchDone = Completer<void>();
    Completer<void>? wake;
    void signalWake() {
      final w = wake;
      if (w != null && !w.isCompleted) w.complete();
    }

    var searchGeneration = 0;
    final sub = _autoSearchSub = stream.listen(
      (progress) {
        if (progress.generation > 0) searchGeneration = progress.generation;
        fetched
          ..clear()
          ..addAll(progress.sourceItems);
        autoExcluded
          ..clear()
          ..addAll(progress.autoExclusions);
        if (progress.finished && !done.isCompleted) done.complete();
        signalWake();
      },
      onError: (_) {
        if (!done.isCompleted) done.complete();
        signalWake();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
        signalWake();
      },
    );
    _autoSearchTimer = Timer(const Duration(seconds: 60), () {
      if (!done.isCompleted) done.complete();
      signalWake();
    });

    Future<void> cleanupSearch() async {
      _autoSearchTimer?.cancel();
      _autoSearchTimer = null;
      if (searchGeneration > 0) {
        // 只取消自己这一轮：若用户已新开搜索（代际变化），不误伤新轮次。
        app.searchService.cancelActiveRound(generation: searchGeneration);
      }
      unawaited(sub.cancel().catchError((_) {}));
      if (identical(_autoSearchSub, sub)) _autoSearchSub = null;
      if (identical(_autoSearchDone, done)) _autoSearchDone = null;
      if (!done.isCompleted) done.complete();
    }

    final attemptedCandidateKeys = <String>{};
    final manualChoices = <_CrossSourceChoice>[];
    void addManualChoice(_CrossSourceChoice choice) {
      final key =
          '${choice.site.key}|${choice.detail.id}|${choice.item?.id ?? ''}|'
          '${choice.flag}|${choice.episodeIndex}|${choice.fromStartOnly}';
      if (manualChoices.any(
        (e) =>
            '${e.site.key}|${e.detail.id}|${e.item?.id ?? ''}|${e.flag}|'
                '${e.episodeIndex}|${e.fromStartOnly}' ==
            key,
      )) {
        return;
      }
      manualChoices.add(choice);
    }

    try {
      while (true) {
        if (!mounted || manual != _manualSeq) return;
        // 只消费已有结果；慢源未返回时仍可先验证已到达的可信候选。
        final available =
            <({SourceBean site, VodItem item, SourceScore score})>[];
        for (final entry in fetched.entries) {
          if (entry.key == origin.site.key) continue;
          if (_autoTriedSources.contains(entry.key)) continue;
          if (_qualityPrefs.isSourceBlocked(origin.profileId, entry.key)) {
            continue;
          }
          final site = _siteByKey(entry.key);
          if (site == null || !app.isSiteUsable(site)) continue;
          for (final item in entry.value) {
            if (titleSignature(ArtworkService.dramaTitle(item.name)) !=
                targetTitle) {
              continue;
            }
            if (item.id.trim().isEmpty) continue;
            if (autoExcluded.containsKey('${item.sourceKey}|${item.id}') ||
                autoExcluded.containsKey('${entry.key}|${item.id}')) {
              continue;
            }
            final candKey = '${site.key}|${item.id}';
            if (attemptedCandidateKeys.contains(candKey)) continue;
            final score = SourceQualityScorer.score(
              siteKey: site.key,
              flag: '',
              profileId: origin.profileId,
              memberKey: origin.memberKey,
              recorder: PlayDiagnosisRecorder.instance,
              prefs: _qualityPrefs,
              sourceHealthy: app.searchService.breaker.isAvailable(
                SearchService.healthKeyOf(site),
              ),
              itemQualityText: '${item.name} ${item.remarks} ${item.tag}',
            );
            if (score.blocked) continue;
            available.add((site: site, item: item, score: score));
          }
        }
        available.sort((a, b) {
          final byScore = SourceQualityScorer.compare(a.score, b.score);
          if (byScore != 0) return byScore;
          return '${a.site.key}|${a.item.id}'.compareTo(
            '${b.site.key}|${b.item.id}',
          );
        });
        if (available.isEmpty) {
          if (done.isCompleted) break;
          final w = wake = Completer<void>();
          await Future.any<void>([w.future, done.future]);
          wake = null;
          continue;
        }
        // 同一批已到达的候选一起评估：两个无法区分的候选必须提示，
        // 不能把已经收齐的候选分别当成唯一项自动切换。
        final batch = available;
        for (final c in batch) {
          attemptedCandidateKeys.add('${c.site.key}|${c.item.id}');
          _autoTriedSources.add(c.site.key);
        }
        final evaluated =
            <
              ({
                SourceBean site,
                VodItem item,
                VodDetail detail,
                List<String> allowedFlags,
                Map<String, SourceScore> flagScores,
              })
            >[];
        for (final candidate in batch) {
          if (!mounted || manual != _manualSeq) return;
          VodDetail? detail;
          try {
            detail = await app.sourceService.detail(
              candidate.site,
              candidate.item.id,
              name: candidate.item.name,
            );
          } catch (e) {
            AppLog.w('player', '自动换源详情失败 ${candidate.site.key} $e');
          }
          if (!mounted || manual != _manualSeq) return;
          if (detail == null || detail.episodes.isEmpty) continue;
          if (titleSignature(ArtworkService.dramaTitle(detail.name)) !=
              targetTitle) {
            continue;
          }
          final sourceType = origin.detail.type.toLowerCase();
          final sourceIsMovie =
              sourceType.contains('电影') || sourceType.contains('movie');
          if (sourceIsMovie &&
              detail.episodes.values.any((list) => list.length > 1)) {
            continue;
          }
          final detailFlags = detail.flags.isEmpty ? const [''] : detail.flags;
          final flagScores = <String, SourceScore>{};
          final allowedFlags = <String>[];
          for (final flag in detailFlags) {
            final score = SourceQualityScorer.score(
              siteKey: candidate.site.key,
              flag: flag,
              profileId: origin.profileId,
              memberKey: origin.memberKey,
              recorder: PlayDiagnosisRecorder.instance,
              prefs: _qualityPrefs,
              sourceHealthy: app.searchService.breaker.isAvailable(
                SearchService.healthKeyOf(candidate.site),
              ),
              itemQualityText:
                  '${candidate.item.name} ${candidate.item.remarks} ${detail.name} $flag',
            );
            flagScores[flag] = score;
            if (!score.blocked) allowedFlags.add(flag);
          }
          if (allowedFlags.isEmpty) {
            AppLog.i('player', '候选源线路均被屏蔽 ${candidate.site.key}');
            continue;
          }
          allowedFlags.sort((a, b) {
            final byScore = SourceQualityScorer.compare(
              flagScores[a]!,
              flagScores[b]!,
            );
            return byScore != 0 ? byScore : a.compareTo(b);
          });
          evaluated.add((
            site: candidate.site,
            item: candidate.item,
            detail: detail,
            allowedFlags: allowedFlags,
            flagScores: flagScores,
          ));
        }
        if (evaluated.isEmpty) continue;
        evaluated.sort((a, b) {
          final sa = a.flagScores[a.allowedFlags.first]!;
          final sb = b.flagScores[b.allowedFlags.first]!;
          final byScore = SourceQualityScorer.compare(sa, sb);
          if (byScore != 0) return byScore;
          return a.site.key.compareTo(b.site.key);
        });
        final rankedOrder = <String>[
          for (final e in evaluated)
            for (final flag in e.allowedFlags) '${e.site.key}|$flag',
        ];
        final continuation = resolveCrossSourceContinuation(
          sourceDetail: origin.detail,
          sourceFlag: origin.flag,
          sourceIndex: origin.index,
          sourceSiteKey: origin.site.key,
          sourceProfileId: origin.profileId,
          positionMs: origin.positionMs,
          candidates: [
            for (final e in evaluated)
              CrossSourceCandidate(
                siteKey: e.site.key,
                siteName: e.site.displayName,
                detail: e.detail,
                item: e.item,
                flags: e.allowedFlags,
              ),
          ],
          sourceDurationMs: origin.durationMs > 0 ? origin.durationMs : null,
          associations: _associationBookNow(origin),
          memberKey: origin.memberKey,
          incognito: origin.incognito,
          rankedCandidateOrder: rankedOrder,
        );
        final ambiguousArrived =
            evaluated.length > 1 &&
            continuation.status == ContinuationStatus.autoPlay &&
            continuation.options.length > 1;
        if (continuation.status == ContinuationStatus.autoPlay &&
            continuation.chosen != null &&
            !continuation.chosen!.requiresConfirmation &&
            !ambiguousArrived) {
          final chosen = continuation.chosen!;
          // 必须用 candidateIndex 定位实际选中的条目并交叉校验站点；
          // 索引越界/身份不一致时绝不回退取第一条，转人工确认。
          final ci = chosen.candidateIndex;
          final matchEntry =
              (ci >= 0 &&
                  ci < evaluated.length &&
                  evaluated[ci].site.key == chosen.siteKey)
              ? evaluated[ci]
              : null;
          if (matchEntry == null) {
            for (final option in continuation.options) {
              final oi = option.candidateIndex;
              if (oi < 0 || oi >= evaluated.length) continue;
              final entry = evaluated[oi];
              if (entry.site.key != option.siteKey) continue;
              final quality = entry.flagScores[option.flag];
              addManualChoice(
                _CrossSourceChoice(
                  site: entry.site,
                  detail: entry.detail,
                  flag: option.flag,
                  episodeIndex: option.episodeIndex,
                  episodeName: option.episodeName,
                  workName: option.workName,
                  year: option.year,
                  type: option.type,
                  message: '候选身份校验不一致，请人工确认来源。',
                  suggestedStartMs: option.suggestedStartMs,
                  fromStartOnly: option.fromStartOnly,
                  requiresRuntimeCheck: option.requiresRuntimeTimelineCheck,
                  qualityText: quality == null
                      ? ''
                      : SourceQualityScorer.qualitySummaryText(quality),
                  item: entry.item,
                ),
              );
            }
            continue;
          }
          final detail = matchEntry.detail;
          final episodes = detail.episodeList(chosen.flag);
          if (chosen.episodeIndex < 0 ||
              chosen.episodeIndex >= episodes.length) {
            continue;
          }
          final key = _attemptKey(
            matchEntry.site.key,
            detail.id,
            chosen.flag,
            episodes[chosen.episodeIndex].name,
          );
          if (!_autoTriedAttempts.add(key)) continue;
          AppLog.i(
            'player',
            '自动换源 ${matchEntry.site.key} · ${chosen.flag} index=${chosen.episodeIndex}',
          );
          final snapshot = _capturePlayerSnapshot();
          _applyAutoAttempt(
            matchEntry.site,
            detail,
            chosen.flag,
            episodes,
            chosen.episodeIndex,
          );
          final ok = await _openEpisode(
            index: chosen.episodeIndex,
            startMs: chosen.suggestedStartMs ?? origin.positionMs,
            allowLogin: false,
            autoAttempt: true,
            validateSourceDurationMs: origin.durationMs > 0
                ? origin.durationMs
                : null,
          );
          if (ok) {
            await cleanupSearch();
            _toast('已切换到其他源「${matchEntry.site.displayName}」·「${chosen.flag}」');
            final strongAuto =
                continuation.raw?.decision == MatchDecision.autoSelect &&
                chosen.match.decision == MatchDecision.autoSelect;
            if (strongAuto) {
              await _recordAssociationDecision(
                origin: origin,
                candidateSite: matchEntry.site,
                candidateDetail: detail,
                flag: chosen.flag,
                episodeName: chosen.episodeName,
                state: AssociationState.candidate,
                automatic: true,
                candidateItem: matchEntry.item,
              );
            }
            return;
          }
          _restorePlayerSnapshot(snapshot);
          if (!mounted || manual != _manualSeq) return;
          // 自动路径跳过不兼容候选：把「从头播放」决定权交给用户。
          final quality = matchEntry.flagScores[chosen.flag];
          addManualChoice(
            _CrossSourceChoice(
              site: matchEntry.site,
              detail: detail,
              flag: chosen.flag,
              episodeIndex: chosen.episodeIndex,
              episodeName: chosen.episodeName,
              workName: chosen.workName,
              year: chosen.year,
              type: chosen.type,
              message: '自动续播候选（时长/版本/画质）不兼容，可改为从头播放或取消',
              suggestedStartMs: null,
              fromStartOnly: true,
              requiresRuntimeCheck: false,
              qualityText: quality == null
                  ? ''
                  : SourceQualityScorer.qualitySummaryText(quality),
              item: matchEntry.item,
            ),
          );
          continue;
        }
        if (continuation.status == ContinuationStatus.needsConfirmation ||
            ambiguousArrived) {
          final message = ambiguousArrived
              ? '同时到达多个无法区分的候选，请选择确认或从头播放。'
              : continuation.message;
          for (final option in continuation.options) {
            final oi = option.candidateIndex;
            if (oi < 0 || oi >= evaluated.length) continue;
            final matchEntry = evaluated[oi];
            if (matchEntry.site.key != option.siteKey) continue;
            final quality = matchEntry.flagScores[option.flag];
            addManualChoice(
              _CrossSourceChoice(
                site: matchEntry.site,
                detail: matchEntry.detail,
                flag: option.flag,
                episodeIndex: option.episodeIndex,
                episodeName: option.episodeName,
                workName: option.workName,
                year: option.year,
                type: option.type,
                message: message,
                suggestedStartMs: option.suggestedStartMs,
                fromStartOnly: option.fromStartOnly,
                requiresRuntimeCheck: option.requiresRuntimeTimelineCheck,
                qualityText: quality == null
                    ? ''
                    : SourceQualityScorer.qualitySummaryText(quality),
                item: matchEntry.item,
              ),
            );
          }
        }
      }
    } finally {
      await cleanupSearch();
    }
    if (!mounted || manual != _manualSeq) return;
    if (manualChoices.isNotEmpty) {
      _crossSourceChoiceRejected = false;
      final picked = await _showCrossSourceChoiceDialog(manualChoices);
      if (_crossSourceChoiceRejected) {
        _autoFail('已拒绝该来源的续播关联，不再自动建议');
        return;
      }
      if (picked != null && mounted && manual == _manualSeq) {
        final choice = picked.choice;
        final episodes = choice.detail.episodeList(choice.flag);
        if (choice.episodeIndex >= 0 && choice.episodeIndex < episodes.length) {
          final key = _attemptKey(
            choice.site.key,
            choice.detail.id,
            choice.flag,
            episodes[choice.episodeIndex].name,
          );
          if (_autoTriedAttempts.add(key)) {
            AppLog.i(
              'player',
              '人工确认换源 ${choice.site.key} · ${choice.flag} index=${choice.episodeIndex} fromStart=${picked.fromStart}',
            );
            final snapshot = _capturePlayerSnapshot();
            _applyAutoAttempt(
              choice.site,
              choice.detail,
              choice.flag,
              episodes,
              choice.episodeIndex,
            );
            final ok = await _openEpisode(
              index: choice.episodeIndex,
              startMs: picked.fromStart ? 0 : (choice.suggestedStartMs ?? 0),
              allowLogin: false,
              autoAttempt: true,
              validateSourceDurationMs:
                  !picked.fromStart && choice.requiresRuntimeCheck
                  ? (origin.durationMs > 0 ? origin.durationMs : null)
                  : null,
            );
            if (ok) {
              await _recordAssociationDecision(
                origin: origin,
                candidateSite: choice.site,
                candidateDetail: choice.detail,
                flag: choice.flag,
                episodeName: choice.episodeName,
                state: AssociationState.confirmed,
                automatic: false,
                candidateItem: choice.item,
              );
              _toast(
                picked.fromStart
                    ? '已切换「${choice.site.displayName}」并从头播放'
                    : '已确认切换到「${choice.site.displayName}」续播',
              );
              return;
            }
            _restorePlayerSnapshot(snapshot);
          }
        }
      }
    }
    if (!mounted || manual != _manualSeq) return;
    if (_error.isNotEmpty) {
      _autoFail('所有线路和其他源都失败：$_error');
    } else if (attemptedCandidateKeys.isEmpty) {
      _autoFail('没有找到其他源的相同片名：$reason');
    } else {
      _autoFail('所有线路和其他源都失败');
    }
  }

  Future<void> _disposeControllerForSwitch({
    Duration wait = const Duration(seconds: 5),
  }) async {
    _cancelBufferTimeout();
    _stopPerformanceLog();
    final old = _controller;
    if (old == null) return;
    // 硬筛选和自动换线可能直接等待释放。Android 必须立即触发旧视图卸载。
    if (_isAndroid && mounted) {
      setState(() => _controller = null);
    } else {
      _controller = null;
    }
    old.removeListener(_onPlayerValue);
    final tracker = _viewingTracker;
    if (tracker != null) {
      tracker.pause();
      _persistViewingEventsFrom(tracker);
    }
    // 先断开旧画面和声音，再释放其取流会话。即使原生销毁阻塞也不继续播放。
    LocalRelay.instance.releasePlaySessions();
    PlaySeekProbe.instance.reset();
    final dead = _deadControllerPending;
    _deadControllerPending = false;

    Future<void> retire() async {
      if (_isAndroid) {
        await releaseAndroidVideo(old);
        return;
      }
      if (old.value.isInitialized) {
        try {
          await Future.wait<void>([old.pause(), old.setVolume(0)])
              .timeout(const Duration(seconds: 1));
        } catch (_) {
          // 个别后端已经报错；仍继续请求销毁。
        }
      }
      await old.dispose();
    }

    final retirement = retire();
    if (dead) {
      // 看门狗已确认 prepare 阻塞；沿用既有后台释放策略。
      unawaited(retirement.catchError((_) {}));
      return;
    }
    final future = retirement.timeout(wait).catchError((_) {});
    _controllerDisposePending = future;
    try {
      await future;
    } finally {
      if (identical(_controllerDisposePending, future)) {
        _controllerDisposePending = null;
      }
    }
  }

  _ContinuationOrigin _captureContinuationOrigin({int startMs = 0}) {
    final episodes = _detail.episodeList(_flag);
    final name = _index >= 0 && _index < episodes.length
        ? episodes[_index].name
        : _episodeName;
    final position = startMs > 0
        ? startMs
        : (_lastGoodPositionMs > 0
              ? _lastGoodPositionMs
              : _position.inMilliseconds);
    final duration = _lastGoodDurationMs > 0
        ? _lastGoodDurationMs
        : _duration.inMilliseconds;
    return _ContinuationOrigin(
      detail: _detail,
      site: _site,
      flag: _flag,
      index: _index,
      positionMs: position,
      durationMs: duration > 0 ? duration : 0,
      episodeName: name,
      memberKey: _sessionMemberKey,
      profileId: _matchProfileId,
      subscriptionKey: _sessionProfileId,
      incognito: _ephemeral || _app.playerSettings.incognito,
    );
  }

  _PlayerStateSnapshot _capturePlayerSnapshot() => _PlayerStateSnapshot(
    detail: _detail,
    site: _site,
    flag: _flag,
    episodes: _episodes,
    index: _index,
    position: _position,
    duration: _duration,
    error: _error,
    resolving: _resolving,
    buffering: _buffering,
    playing: _playing,
    currentPlay: _currentPlay,
    currentPlayIndex: _currentPlayIndex,
  );

  void _restorePlayerSnapshot(_PlayerStateSnapshot snapshot) {
    if (!mounted) return;
    setState(() {
      _detail = snapshot.detail;
      _site = snapshot.site;
      _flag = snapshot.flag;
      _episodes = snapshot.episodes;
      _index = snapshot.index;
      _position = snapshot.position;
      _duration = snapshot.duration;
      _error = snapshot.error;
      _resolving = snapshot.resolving;
      _buffering = snapshot.buffering;
      _playing = snapshot.playing;
      _currentPlay = snapshot.currentPlay;
      _currentPlayIndex = snapshot.currentPlayIndex;
    });
  }

  void _applyAutoAttempt(
    SourceBean site,
    VodDetail detail,
    String flag,
    List<Episode> episodes,
    int index,
  ) {
    if (!mounted) return;
    setState(() {
      _site = site;
      _detail = detail;
      _flag = flag;
      _episodes = episodes;
      _index = index;
      _currentPlayIndex = null;
      _driveSlowSwitchedEpisode = -1;
      _resolving = true;
      _buffering = true;
      _playing = false;
      _error = '';
      _autoErrorHandled = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _rate = _preferredRateForDetail(detail);
      _resetSubtitles();
      _resetDanmaku();
      _audioOptions = const [];
      _activeAudio = null;
      _errorLogged = false;
      _mediaStats = null;
      _resolutionLabel = '';
      _netSmoother.reset();
      _live = false;
    });
  }

  void _autoFail(String message) {
    _diagEndRequest(RequestOutcome.failed, _lastDiagFailure);
    if (!mounted) return;
    setState(() {
      _resolving = false;
      _buffering = false;
      _error = message;
    });
    _toast(message);
  }

  String _attemptKey(
    String siteKey,
    String detailId,
    String flag,
    String episodeName,
  ) => '$siteKey|$detailId|$flag|${episodeSignature(episodeName)}';

  SourceBean? _siteByKey(String key) {
    for (final site in _app.config?.sites ?? const <SourceBean>[]) {
      if (site.key == key) return site;
    }
    return null;
  }

  /// 打开睡眠定时器弹层并应用选择。
  Future<void> _openSleepTimer() async {
    final choice = await showSleepTimerSheet(
      context: context,
      current: _sleepTimer.state,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    if (choice == null || !mounted) return;
    if (choice.cancel) {
      _sleepTimer.cancel();
      _toast('已关闭睡眠定时');
      return;
    }
    if (choice.atEndOfVideo) {
      _sleepTimer.startAtEndOfVideo();
      _toast('这一集播完后暂停，不会自动连播');
      return;
    }
    final duration = choice.duration;
    if (duration != null) {
      _sleepTimer.startForDuration(duration);
      _toast('${SleepTimer.formatDuration(duration.inMilliseconds)} 后自动暂停');
    }
  }

  void _onCompleted() {
    if (_live) return;
    // 可信完成证据：媒体内核真正到达完成事件才记「已看」。
    unawaited(_recordEpisodeWatched());
    _cleanWatchedDownloads();
    _handleNextEpisodeTrigger(fromCompleted: true);
  }

  /// 完播清理走 B 的成员级设置（默认关闭）；只清理同成员、同作品、同集。
  /// 从当前播放地址 `/Videos/<itemId>/stream` 取实际条目 id 并更新详情。
  ///
  /// 地址缺失标识、被代理改写或使用非标准路径时标记身份不明：保留当前
  /// detail.id 但停止写回，绝不把本集进度记到上一集。
  void _syncMediaServerItemId(int index) {
    if (!_detail.sourceKey.startsWith('media:')) {
      _mediaItemIdentityAmbiguous = false;
      return;
    }
    if (index < 0 || index >= _episodes.length) {
      _mediaItemIdentityAmbiguous = true;
      return;
    }
    final itemId = mediaServerItemIdFromUrl(_episodes[index].url);
    _mediaItemIdentityAmbiguous = itemId.isEmpty;
    if (itemId.isEmpty || itemId == _detail.id) return;
    _detail = _detail.copyWith(id: itemId);
  }

  void _cleanWatchedDownloads() {
    if (_ephemeral) return;
    final member = _sessionViewerId.value.trim();
    if (member.isEmpty) return;
    final workId = _prefetchWorkId;
    final token = _prefetchTokenAt(_index);
    if (!workId.contains('|') || token.isEmpty) return;
    // 媒体服务器条目不属于订阅下载记录，交给 C 的服务器同步处理。
    if (_detail.sourceKey.startsWith('media:')) return;
    unawaited(() async {
      try {
        await _app.videoDownloads.cleanWatchedForMember(
          memberId: member,
          isChild: _app.activeViewerMember?.kind == ViewerKind.child,
          workId: workId,
          episodeToken: token,
          scopeKind: 'subscription',
          subscriptionId: _sessionProfileId.isEmpty
              ? 'default'
              : _sessionProfileId,
          versionId: _episodeVersionId,
        );
      } catch (error) {
        AppLog.w('download', '看完清理跳过：$error');
      }
    }());
  }

  Future<void> _switchTo(int index, {bool allowLogin = true}) {
    // 取链 / 打开过程中忽略换集点击，避免并发打开多份。
    if (_resolving) return Future<void>.value();
    if (index != _index) {
      // 新的一集重新开始自动换线记录，避免上一集的失败源被误跳过。
      _autoTriedAttempts.clear();
      _autoTriedSources.clear();
    }
    return _openEpisode(index: index, allowLogin: allowLogin);
  }

  /// 当前工作区的订阅上下文。
  ///
  /// [AppState.activeProfileId] 在尚未导入订阅或测试环境可能为空；此时当前
  /// 来源与同站线路仍属于同一已知工作区，不应被匹配器判成“旧订阅未知”。
  /// 历史记录里没有上下文的旧数据仍按未知处理，不在此处补造旧订阅。
  String get _matchProfileId {
    final id = _app.activeProfileId?.trim() ?? '';
    return id.isEmpty ? 'local-workspace' : id;
  }

  int get _matchingPositionMs =>
      _controller?.value.position.inMilliseconds ?? _position.inMilliseconds;

  EpisodeContinuationResult _sameSiteContinuation(
    String targetFlag, {
    required int sourceIndex,
    int? positionMs,
    List<Episode>? targetEpisodes,
    String? sourceFlag,
  }) {
    final target =
        targetEpisodes ??
        (targetFlag == _flag ? _episodes : _detail.episodeList(targetFlag));
    final origin = _captureContinuationOrigin();
    return resolveSameSiteContinuation(
      detail: _detail,
      sourceFlag: sourceFlag ?? _flag,
      sourceIndex: sourceIndex,
      targetFlag: targetFlag,
      targetEpisodes: target,
      positionMs: positionMs ?? _matchingPositionMs,
      profileId: _matchProfileId.isEmpty ? null : _matchProfileId,
      siteKey: _site.key,
      sourceDurationMs: _duration.inMilliseconds > 0
          ? _duration.inMilliseconds
          : null,
      associations: _associationBookNow(origin),
      memberKey: origin.memberKey,
      incognito: origin.incognito,
    );
  }

  /// 手动换线：先按本剧集显式身份定位同一集；版本/时长未知则交给播放器
  /// 初始化后校验再 seek；歧义/低证据弹确认，不静默猜集或从头播。
  Future<void> _manualSwitchLine(String flag) async {
    if (_resolving || flag == _flag) return;
    final targetEpisodes = _detail.episodeList(flag);
    if (targetEpisodes.isEmpty) {
      _toast('该线路暂无选集');
      return;
    }
    final sourceDuration = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds
        : null;
    final result = _sameSiteContinuation(
      flag,
      sourceIndex: _index,
      positionMs: _matchingPositionMs,
      targetEpisodes: targetEpisodes,
    );
    if (result.status == ContinuationStatus.autoPlay &&
        result.chosen != null &&
        !result.chosen!.requiresConfirmation) {
      final chosen = result.chosen!;
      await _switchLine(
        flag,
        chosen.episodeIndex,
        startMs: chosen.suggestedStartMs ?? 0,
        validateSourceDurationMs: chosen.requiresRuntimeTimelineCheck
            ? sourceDuration
            : null,
      );
      return;
    }
    if (!mounted) return;
    final options = result.options;
    final fallback = _index.clamp(0, targetEpisodes.length - 1);
    final picked = await showDialog<({int index, bool fromStart})>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认续播线路'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(result.message),
              const SizedBox(height: 8),
              for (final o in options.take(6))
                TextButton(
                  key: ValueKey(
                    'continuation-option-${o.flag}-${o.episodeIndex}',
                  ),
                  onPressed: () =>
                      Navigator.of(ctx)
                          .pop((index: o.episodeIndex, fromStart: true)),
                  child: Text(
                    '${o.flag.isEmpty ? '默认线路' : o.flag} · ${o.episodeName}（从头播放）',
                  ),
                ),
              if (options.isEmpty)
                TextButton(
                  key: const ValueKey('continuation-fallback-start'),
                  onPressed: () =>
                      Navigator.of(ctx).pop((index: fallback, fromStart: true)),
                  child: Text('从该线路第 ${fallback + 1} 集从头播放'),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const Key('continuation-cancel'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _switchLine(flag, picked.index, startMs: 0);
  }

  Future<({_CrossSourceChoice choice, bool fromStart})?>
  _showCrossSourceChoiceDialog(List<_CrossSourceChoice> choices) async {
    final visible = choices.take(6).toList();
    return showDialog<({_CrossSourceChoice choice, bool fromStart})>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认续播来源'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (visible.isNotEmpty)
                Text(
                  visible.first.message,
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              const SizedBox(height: 8),
              for (final c in visible) ...[
                Text(
                  '${c.site.displayName} · ${c.flag.isEmpty ? '默认线路' : c.flag} · '
                  '${c.workName}${c.year.isEmpty ? '' : '（${c.year}）'} · ${c.episodeName}',
                  style: Theme.of(ctx).textTheme.bodyMedium,
                ),
                if (c.qualityText.isNotEmpty)
                  Text(c.qualityText, style: Theme.of(ctx).textTheme.bodySmall),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      key: ValueKey(
                        'cross-source-start-${c.site.key}-${c.detail.id}-${c.flag}-${c.episodeIndex}',
                      ),
                      onPressed: () =>
                          Navigator.of(ctx).pop((choice: c, fromStart: true)),
                      child: const Text('从头播放'),
                    ),
                    if (!c.fromStartOnly && c.suggestedStartMs != null)
                      TextButton(
                        key: ValueKey(
                          'cross-source-carry-${c.site.key}-${c.detail.id}-${c.flag}-${c.episodeIndex}',
                        ),
                        onPressed: () =>
                            Navigator.of(ctx)
                                .pop((choice: c, fromStart: false)),
                        child: const Text('确认续播'),
                      ),
                    TextButton(
                      key: ValueKey(
                        'cross-source-block-${c.site.key}-${c.detail.id}',
                      ),
                      onPressed: () {
                        unawaited(_blockSource(c.site.key));
                        Navigator.of(ctx).pop();
                      },
                      child: const Text('屏蔽该来源'),
                    ),
                    TextButton(
                      key: ValueKey(
                        'cross-source-reject-${c.site.key}-${c.detail.id}-${c.flag}-${c.episodeIndex}',
                      ),
                      onPressed: () {
                        _crossSourceChoiceRejected = true;
                        final origin = _activeContinuationOrigin;
                        if (origin != null) {
                          unawaited(
                            _recordAssociationDecision(
                              origin: origin,
                              candidateSite: c.site,
                              candidateDetail: c.detail,
                              flag: c.flag,
                              episodeName: c.episodeName,
                              state: AssociationState.rejected,
                              automatic: false,
                              candidateItem: c.item,
                            ),
                          );
                        }
                        Navigator.of(ctx).pop();
                      },
                      child: const Text('拒绝此关联'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const Key('cross-source-cancel'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }

  /// 选集面板里手动换线路：线路和选集一起切换，再打开对应线路的这一集。
  Future<void> _switchLine(
    String flag,
    int index, {
    int? startMs,
    int? validateSourceDurationMs,
  }) async {
    if (_resolving) return;
    if (flag == _flag) {
      if (index != _index) {
        await _openEpisode(
          index: index,
          startMs: startMs ?? 0,
          validateSourceDurationMs: validateSourceDurationMs,
        );
      }
      return;
    }
    final episodes = _detail.episodeList(flag);
    if (index < 0 || index >= episodes.length) return;
    setState(() {
      _flag = flag;
      _episodes = episodes;
      _index = index;
      _currentPlayIndex = null;
      _error = '';
      _directRetriedEpisode = -1;
      _mediaRetriedEpisode = -1;
      _serveRetriedEpisode = -1;
      _driveSlowSwitchedEpisode = -1;
    });
    _toast('已切换到线路「${flag.isEmpty ? '默认线路' : flag}」');
    await _openEpisode(
      index: index,
      startMs: startMs ?? 0,
      validateSourceDurationMs: validateSourceDurationMs,
    );
  }

  void _startSaveTimer() {
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _saveProgress(checkpoint: true),
    );
  }

  // 定时存档照常写盘、同步内存，切集和退出时再通知被播放器覆盖的页面。
  Future<void> _saveProgress({bool checkpoint = false}) async {
    if (_live || _ephemeral) return;
    // 媒体服务器条目身份不明：宁可不写，也不能把本集进度记到上一集。
    if (_mediaItemIdentityAmbiguous) return;
    PlaybackInUseRegistry.touch();
    final app = _app;
    if (!app.playerSettings.rememberProgress) return;
    // 定时/退出保存开始即绑定成员、订阅、作品、集、版本、会话与当时位置：
    // 等待落盘期间切换成员/切集/退出，也只会写回最初那一条，不污染新状态。
    final detail = _detail;
    final flag = _flag;
    final siteKey = detail.sourceKey.isNotEmpty ? detail.sourceKey : _site.key;
    final episodeName = _episodeName.trim().isEmpty ? '正片' : _episodeName;
    final episodeIndex = widget.session.persistentEpisodeIndex(
      _episodes,
      _index,
    );
    final episode = _index >= 0 && _index < _episodes.length
        ? _episodes[_index]
        : Episode(name: episodeName, url: '');
    final versionId = _episodeVersionId;
    final localItem = _localItemAt(_index);
    final stableWorkKey =
        localItem?.workKey ?? widget.session.progressWorkKey?.trim() ?? '';
    final workKey = stableWorkKey.isNotEmpty
        ? stableWorkKey
        : playbackWorkKey(
            subscriptionKey: _sessionProfileId,
            sourceKey: siteKey,
            vodId: detail.id,
          );
    final stableToken =
        localItem?.token ?? widget.session.progressEpisodeToken?.trim() ?? '';
    final identityKey = stableToken.isNotEmpty
        ? '$workKey|$stableToken|v${normalizedEpisodeVersionId(localItem?.versionId ?? widget.session.progressVersionId ?? versionId)}'
        : episodeWatchKeyFor(
            workKey: workKey,
            episode: episode,
            index: _index,
            versionId: versionId,
          ).key;
    final viewerId = _sessionViewerId;
    final positionMs = _position.inMilliseconds;
    final durationMs = _duration.inMilliseconds;
    if (durationMs <= 0) return;
    await app.updateHistoryProgress(
      '$siteKey|${detail.id}',
      positionMs,
      durationMs,
      viewerId: viewerId,
      episodeToken: '$flag|$episodeName|$episodeIndex',
      notify: !checkpoint,
    );
    await EpisodeWatchStateStore(app.store, viewerId: viewerId).recordProgress(
      key: identityKey,
      positionMs: positionMs,
      durationMs: durationMs,
      incognito: false,
    );
  }

  void _showControls() {
    if (!mounted || (_androidPhone && _gestureLocked)) return;
    setState(() {
      _controls = true;
      _cursorVisible = true;
    });
    _syncChromeFocusHolding();
    _chromeAutoHide.schedule();
  }

  /// 鼠标进入 / 离开顶栏与底栏。
  ///
  /// 进入：取消倒计时，控制栏保持显示；
  /// 离开：重新开始倒计时，行为与「唤出后不作任何操作」一致。
  void _onChromeHover(bool hovering) => _chromeAutoHide.setHovering(hovering);

  /// 鼠标移动的处理。
  ///
  /// 开了「鼠标移动唤出控制栏」（默认）时：移动即唤出顶栏 / 底栏，静止后由
  /// [_chromeAutoHide] 收起——无边框播放器窗口只有顶栏能拖动，必须先点一下才能
  /// 看到顶栏的旧行为等于「想移动窗口得先点一下」。
  ///
  /// 关掉该项时保持旧行为：只负责光标，控制栏收起时光标也跟着隐藏，此时移动
  /// 鼠标必须能看见指针，否则用户既看不到控制栏、也看不到自己在点哪里。
  void _onPointerMove() {
    if (!mounted) return;
    if (_app.playerSettings.chromeOnMouseMove) {
      if (_controls) {
        // 已在显示：移动鼠标算一次交互，重新开始自动收起倒计时。
        _chromeAutoHide.schedule();
        return;
      }
      _showControls();
      return;
    }
    if (_controls) return;
    if (!_cursorVisible) setState(() => _cursorVisible = true);
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_controls) setState(() => _cursorVisible = false);
    });
  }

  void _cancelBufferTimeout() {
    _bufferTimeout?.cancel();
    _bufferTimeout = null;
    _bufferAnchor = null;
  }

  bool _waitingForData(VideoPlayerController controller) {
    final value = controller.value;
    return mounted &&
        !_exiting &&
        _playbackVisible &&
        identical(_controller, controller) &&
        value.isInitialized &&
        value.isBuffering &&
        value.isPlaying &&
        !value.isCompleted &&
        !value.hasError &&
        _error.isEmpty &&
        !_resolving &&
        !_live &&
        !_ephemeral &&
        !_handedToExternalPlayer &&
        !_app.watchParty.active &&
        _seekDragTarget == null &&
        _progressDragPreview == null &&
        _currentPlayIndex == _index;
  }

  /// Windows 网络点播在续播 seek 后可能只报一次 buffering，随后连进度回调也停止。
  /// 计时独立于性能日志；短暂缺数据、暂停或仍在走时的画面不能触发重开。
  void _watchBuffer(VideoPlayerController controller) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    if (!_waitingForData(controller)) {
      if (_bufferTimeout != null) _cancelBufferTimeout();
      return;
    }
    final position = controller.value.position;
    if (_bufferTimeout != null && _bufferAnchor == position) return;
    _cancelBufferTimeout();
    final url = _currentPlay?.url ?? '';
    if (!url.startsWith('https://') && !url.startsWith('http://')) return;
    _bufferAnchor = position;
    final seq = _openSeq;
    // 已有的网盘低速换路优先，避免两个流程同时发起取链。
    final minimum = _driveSlowTimer?.isActive == true ? 20 : 10;
    // 用户调高了预缓冲时，留出时间让内核填满启动缓冲。
    final timeout = (_app.playerSettings.bufferMinSec.ceil() + 5).clamp(
      minimum,
      35,
    );
    _bufferTimeout = Timer(Duration(seconds: timeout), () {
      _bufferTimeout = null;
      if (seq != _openSeq || !_waitingForData(controller)) return;
      if (_autoSwitching ||
          _driveSwitchDone != null ||
          _refreshing ||
          controller.value.position != position) {
        _watchBuffer(controller);
        return;
      }
      final resume = position.inMilliseconds > 0
          ? position.inMilliseconds
          : _lastGoodPositionMs;
      AppLog.w(
        'player',
        '连续缓冲 ${timeout}s 进度未变 index=$_index positionMs=$resume retried=$_bufferRetried',
      );
      if (_bufferRetried) {
        const message = '重新连接后仍未收到播放数据，请重试或切换线路';
        _syncBufferingHint(false);
        unawaited(_disposeControllerForSwitch());
        setState(() {
          _playing = false;
          _buffering = false;
          _error = message;
        });
        _syncSleepInhibitor();
        _afterFailure(message, autoAttempt: false, startMs: resume);
        return;
      }
      _bufferRetried = true;
      _toast('缓冲时间过长，正在从当前进度重新连接');
      // 历史快开有时只有最终地址，没有可用于重新取链的原始条目。
      final placeholder =
          widget.session.isHistoryPlaceholder(_episodes) &&
          widget.session.initialPlay != null;
      unawaited(
        _openEpisode(
          index: _index,
          play: placeholder ? _currentPlay : null,
          startMs: resume,
          allowLogin: false,
          bufferRetry: true,
        ),
      );
    });
  }

  /// 缓冲提示：短暂缓冲（不到 350ms）不亮转圈。
  ///
  /// 最大缓冲偏小时，每个分片交界处都可能出现一次很短的 buffering；
  /// 立刻盖一层转圈会让本来只是轻微补帧的播放看起来「一卡一卡」。
  void _syncBufferingHint(bool buffering) {
    if (buffering) {
      if (_bufferingHint || _bufferingHintTimer != null) return;
      _bufferingHintTimer = Timer(const Duration(milliseconds: 350), () {
        _bufferingHintTimer = null;
        if (!mounted || !_buffering) return;
        setState(() => _bufferingHint = true);
      });
    } else {
      _bufferingHintTimer?.cancel();
      _bufferingHintTimer = null;
      if (_bufferingHint) setState(() => _bufferingHint = false);
    }
  }

  /// 播放中阻止系统自动休眠 / 关屏；暂停、出错时立即恢复系统策略。
  void _syncSleepInhibitor() {
    final active = _error.isEmpty && (_playing || _buffering);
    if (active && !_sleepHeld) {
      _sleepHeld = true;
      SleepInhibitor.acquire();
    } else if (!active && _sleepHeld) {
      _sleepHeld = false;
      SleepInhibitor.release();
    }
  }

  /// 单击画面：控制栏在「显示」与「收缩」之间切换。
  ///
  /// 和双击共用手势识别器，避免双击顺带切换控制栏。
  void _toggleControls() {
    if (!mounted) return;
    if (_controls) {
      // 收缩：光标一起收，并取消待执行的自动收起倒计时，
      // 否则下次唤出后旧的计时器可能立刻把控制栏又收掉。
      _chromeAutoHide.cancel();
      setState(() {
        _controls = false;
        _cursorVisible = false;
      });
      _releaseChromeFocus();
    } else {
      _showControls();
    }
  }

  /// 只在点播画面临时提速，普通倍速更高时保持原速。
  Future<void> _startHoldRate() async {
    final controller = _controller;
    if (_holdingRate ||
        _live ||
        _gestureLocked ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }
    final boost = _app.playerSettings.holdToSpeedRate;
    if (boost <= _rate + 0.001) return;
    final generation = ++_holdGeneration;
    _rateBeforeHold = _rate;
    try {
      await controller.setPlaybackSpeed(boost);
    } catch (_) {
      if (mounted && generation == _holdGeneration) {
        await _endHoldRate();
        if (mounted) _toast('当前播放器无法临时加速');
      }
      return;
    }
    if (!mounted || generation != _holdGeneration) return;
    setState(() {
      _rate = boost;
      _holdAppliedRate = boost;
    });
    AppLog.i('player', '长按加速 $_rateBeforeHold× → $boost×');
  }

  /// 有控制栏时占用标题位置，收起后移到右上角，直到松开。
  Widget _holdRateHint({Widget? title}) {
    final speed = _holdAppliedRate;
    if (speed == null || (title != null && !_controls)) {
      return title ?? const SizedBox.shrink();
    }
    final chip = IgnorePointer(
      child: Container(
        key: const ValueKey('hold-rate-chip'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: const BoxDecoration(
          color: Colors.black87,
          borderRadius: BorderRadius.all(Radius.circular(16)),
        ),
        child: Text(
          '${holdToSpeedRateLabel(speed)} 加速中',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    return title == null
        ? chip
        : Align(alignment: Alignment.centerLeft, heightFactor: 1, child: chip);
  }

  Future<void> _endHoldRate() async {
    final back = _rateBeforeHold;
    if (back == null) return;
    _cancelHoldRate();
    try {
      await _controller?.setPlaybackSpeed(back);
      AppLog.i('player', '长按松开恢复 $back×');
    } catch (_) {
      AppLog.w('player', '长按松开恢复 $back× 失败');
    }
  }

  /// 切集、换线或手动选速时也要清理临时倍率，旧回调不能覆盖新状态。
  void _cancelHoldRate() {
    final back = _rateBeforeHold;
    if (back == null) return;
    _holdGeneration++;
    _rateBeforeHold = null;
    _holdAppliedRate = null;
    if (mounted) setState(() => _rate = back);
  }

  @override
  bool canHandle(TvAssistAction action) => switch (action) {
    TvAssistAction.danmaku => identical(TvAssistActionRouter.mediaTarget, this),
    TvAssistAction.pause ||
    TvAssistAction.resume ||
    TvAssistAction.volumeUp ||
    TvAssistAction.volumeDown ||
    TvAssistAction.previousEpisode ||
    TvAssistAction.nextEpisode => true,
    _ => false,
  };

  // ---------------------------------------------------------------------------
  // TvAssistMediaTarget：手机字幕只进入接收时确认的当前视频/剧集
  // ---------------------------------------------------------------------------

  @override
  String get assistMediaContextId =>
      '$_openSeq|${_detail.sourceKey}|${_detail.id}|$_index';

  @override
  String get assistMediaLabel {
    final episode = _episodeName.trim();
    return episode.isEmpty ? _detail.name : '${_detail.name} · $episode';
  }

  @override
  bool get assistCanAcceptSubtitle {
    if (kIsWeb || _live || !_mdkEnabled) return false;
    if (_isAndroid && !_app.playerSettings.useFfmpeg) return false;
    final controller = _controller;
    return mounted && controller != null && controller.value.isInitialized;
  }

  @override
  Future<TvAssistActionOutcome> assistApplySubtitle({
    required String name,
    required String content,
  }) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized || _live) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.targetUnavailable,
        message: '当前没有可接收字幕的视频',
      );
    }
    if (!assistCanAcceptSubtitle) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.unsupported,
        message: '当前播放内核不支持外挂字幕',
      );
    }
    try {
      final path = await SubtitleOffsetFiles.writeEphemeral(
        text: content,
        offsetMs: 0,
        originalName: name,
        seq: ++_subtitleShiftSeq,
      );
      if (!mounted || !identical(controller, _controller)) {
        try {
          File(path).deleteSync();
        } catch (_) {}
        return TvAssistActionOutcome.reject(
          reason: TvAssistRejectReason.targetUnavailable,
          message: '播放已切换，字幕未应用',
        );
      }
      _assistSubtitleFiles.add(path);
      _pruneAssistSubtitleFiles(keep: path);
      PlayerKernelHooks.setExternalSubtitle(controller, path);
      PlayerKernelHooks.setSubtitleTracks(controller, const [0]);
      _setState(() {
        _subtitleSourceText = content;
        _subtitleSourcePath = path;
        _subtitleSourceName = name;
        _subtitleOffsetAvailable = true;
        _subtitleOffsetMs = 0;
        _subtitleMuted = false;
        _subtitleMode = 'local';
        _activeSubtitle = null;
        _subtitleStatus = name;
      });
      return TvAssistActionOutcome.done(message: '已在当前视频显示字幕：$name');
    } catch (error) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.internal,
        message: '字幕应用失败：$error',
      );
    }
  }

  @override
  Future<TvAssistActionOutcome> handle(TvAssistActionCommand command) async {
    if (_live) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.unsupported,
        message: '直播播放器不支持该操作',
      );
    }
    switch (command.action) {
      case TvAssistAction.danmaku:
        return _handleAssistDanmaku(command);
      case TvAssistAction.pause:
        final controller = _controller;
        if (controller == null || !controller.value.isInitialized) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.busy,
            retryable: true,
            message: '播放器尚未就绪',
          );
        }
        if (!controller.value.isPlaying) {
          return TvAssistActionOutcome.done(message: '当前已是暂停状态');
        }
        controller.pause();
        return TvAssistActionOutcome.done(message: '已暂停');
      case TvAssistAction.resume:
        final controller = _controller;
        if (controller == null || !controller.value.isInitialized) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.busy,
            retryable: true,
            message: '播放器尚未就绪',
          );
        }
        if (controller.value.isPlaying) {
          return TvAssistActionOutcome.done(message: '当前正在播放');
        }
        controller.play();
        return TvAssistActionOutcome.done(message: '已继续播放');
      case TvAssistAction.volumeUp:
        await _setVolume((_volume + 0.05).clamp(0.0, 1.0), persist: true);
        return TvAssistActionOutcome.done(
          message: '音量 ${(_volume * 100).round()}%',
        );
      case TvAssistAction.volumeDown:
        await _setVolume((_volume - 0.05).clamp(0.0, 1.0), persist: true);
        return TvAssistActionOutcome.done(
          message: '音量 ${(_volume * 100).round()}%',
        );
      case TvAssistAction.previousEpisode:
        return _switchByRemote(-1);
      case TvAssistAction.nextEpisode:
        return _switchByRemote(1);
      default:
        return TvAssistActionOutcome.reject(
          reason: TvAssistRejectReason.targetUnavailable,
          message: '播放器不支持该动作',
        );
    }
  }

  Future<TvAssistActionOutcome> _switchByRemote(int delta) async {
    if (_resolving) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.busy,
        retryable: true,
        message: '正在切换播放资源',
      );
    }
    final target = _index + delta;
    if (target < 0 || target >= _episodes.length) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.targetUnavailable,
        message: delta < 0 ? '已经是第一集' : '已经是最后一集',
      );
    }
    await _switchTo(target);
    return TvAssistActionOutcome.done(message: delta < 0 ? '已切到上一集' : '已切到下一集');
  }

  void _togglePlay() {
    final controller = _controller;
    if (controller == null) return;
    final willPause = controller.value.isPlaying;
    if (willPause) {
      controller.pause();
    } else {
      controller.play();
    }
    // 一起看：暂停 / 继续播放**双向同步**（房主与观众都强制上报）。
    // 房主走 _publishPartyState(force)，观众走 _publishPartyAction（带 doSeek）。
    final seconds = controller.value.position.inMilliseconds / 1000.0;
    if (_app.watchParty.active && !_live) {
      if (_app.watchParty.hosting) {
        unawaited(_publishPartyState(force: true, positionSeconds: seconds));
      } else {
        unawaited(
          _publishPartyAction(positionSeconds: seconds, paused: willPause),
        );
      }
    }
    _showControls();
  }

  /// 老板键：暂停当前视频；返回是否真的从播放中暂停（原本暂停就不恢复）。
  bool _pauseForBossKey() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return false;
    if (!controller.value.isPlaying) return false;
    controller.pause();
    return true;
  }

  /// 老板键恢复：只有按下前正在播放时才继续播放。
  void _resumeFromBossKey() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (!controller.value.isPlaying) controller.play();
  }

  void _seekBy(Duration delta) {
    if (_live) return;
    final controller = _controller;
    if (controller == null) return;
    final total = controller.value.duration;
    var target = controller.value.position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    _seekTo(target);
  }

  void _seekTo(Duration target) {
    if (_live) return;
    final controller = _controller;
    if (controller == null) return;
    final total = controller.value.duration;
    var safe = target;
    if (safe < Duration.zero) safe = Duration.zero;
    if (total > Duration.zero && safe > total) safe = total;
    final tracker = _viewingTracker;
    tracker?.seek();
    if (tracker != null) {
      _persistViewingEventsFrom(tracker);
      if (tracker.isRunning) _markViewingSegmentStart();
    }
    _cancelBufferTimeout();
    if (safe == Duration.zero) _lastGoodPositionMs = 0;
    _performanceLog?.seek();
    controller.seekTo(safe);
    // 一起看：显式拖动必须带 doSeek 上报（房主与观众都要发），否则对方只能
    // 等 1.5 秒心跳被动对齐，还会被随后到达的旧位置广播拽回去。
    unawaited(_publishPartySeek(safe));
  }

  /// 手机全屏横向滑动：按屏幕宽度映射成进度，松手才真正 seek。
  ///
  /// 手指在画面任意位置左右滑都能用，符合安卓播放器的操作习惯；
  /// 拖动过程中只更新预览 HUD，避免每一帧都向内核发 seek。
  void _onSeekDragStart(DragStartDetails details) {
    if (!_isMobile || _live) return;
    if (_duration <= Duration.zero) return;
    _seekScreens = 0;
    _seekDragBase = _position;
    setState(() => _seekDragTarget = _position);
  }

  void _onSeekDragUpdate(DragUpdateDetails details) {
    if (_seekDragTarget == null || _duration <= Duration.zero) return;
    final width = MediaQuery.sizeOf(context).width;
    if (width <= 0) return;
    _seekScreens += (details.primaryDelta ?? 0) / width;
    setState(() {
      _seekDragTarget = swipeSeekTarget(_seekDragBase, _duration, _seekScreens);
    });
  }

  void _onSeekDragEnd(DragEndDetails details) {
    final target = _seekDragTarget;
    if (target == null) return;
    setState(() => _seekDragTarget = null);
    _seekTo(target);
  }

  void _onSeekDragCancel() {
    if (_seekDragTarget == null) return;
    setState(() => _seekDragTarget = null);
  }

  /// 横向滑动进度的预览浮层：目标时间 + 相对起点的快进 / 快退量。
  Widget _seekDragHud() {
    final target = _seekDragTarget;
    if (target == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final diff = target - _seekDragBase;
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.74),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      diff.isNegative
                          ? Icons.fast_rewind_rounded
                          : Icons.fast_forward_rounded,
                      color: theme.colorScheme.primary,
                      size: 22,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${_fmt(target)} / ${_fmt(_duration)}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${diff.isNegative ? '-' : '+'}${_fmt(diff.abs())}',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.72),
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get _androidPhone => _isAndroid && !kMisaTv;

  // Windows 沉浸模式也使用底栏播放键，避免重复遮挡画面。
  bool get _useCenterControls => _isAndroid || kMisaTv;

  Future<void> _syncAndroidDeviceState() async {
    if (!_isAndroid) return;
    try {
      final brightness = await _androidDeviceChannel.invokeMethod<num>(
        'getScreenBrightness',
      );
      if (brightness != null && brightness >= 0) {
        _androidBrightness = brightness.toDouble().clamp(0.01, 1.0);
      }
    } catch (_) {}
  }

  Future<void> _applyAndroidOrientation({
    required bool portrait,
    bool manual = false,
  }) async {
    if (!_isAndroid || !mounted || _exiting || !_androidDisplay.isCurrent) {
      return;
    }
    if (manual) {
      _manualOrientationLocked = true;
    }
    if (_landscapeUiApplied && portrait == _portraitFullscreen) return;
    setState(() {
      _fullscreen = false;
      _portraitFullscreen = portrait;
      _landscapeUiApplied = true;
    });
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (!mounted ||
        _exiting ||
        !_androidDisplay.isCurrent ||
        _portraitFullscreen != portrait) {
      return;
    }
    await SystemChrome.setPreferredOrientations(
      portrait
          ? const [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown]
          : const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
    );
  }

  void _onVerticalDragStart(DragStartDetails details) {
    if (!_isAndroid) return;
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    // 有意避开系统栏手势区，避免与系统返回或下拉通知栏冲突。
    final topGuard = padding.top + 32 > 48 ? padding.top + 32 : 48.0;
    final bottomGuard = padding.bottom + 32 > 48 ? padding.bottom + 32 : 48.0;
    final dy = details.globalPosition.dy;
    if (dy < topGuard || dy > size.height - bottomGuard) {
      _verticalDragMode = null;
      return;
    }
    _verticalDragMode = details.globalPosition.dx < size.width / 2
        ? 'brightness'
        : 'volume';
    if (_verticalDragMode == 'brightness' && _androidBrightness == null) {
      unawaited(_syncAndroidDeviceState());
    }
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    if (!_isAndroid || _verticalDragMode == null) return;
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final usableHeight = size.height - padding.top - padding.bottom;
    if (usableHeight <= 0) return;
    final delta = -details.delta.dy / (usableHeight * 0.65);
    if (delta == 0) return;
    if (_verticalDragMode == 'brightness') {
      final cur = _androidBrightness;
      if (cur == null) return;
      final next = (cur + delta).clamp(0.01, 1.0).toDouble();
      _androidBrightness = next;
      _brightnessOverridden = true;
      unawaited(
        _androidDeviceChannel.invokeMethod<void>('setScreenBrightness', next),
      );
      _flashBrightnessHud();
    } else if (_verticalDragMode == 'volume') {
      unawaited(_setVolume(_volume + delta));
      _flashVolumeHud();
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) => _finishVerticalDrag();

  void _onVerticalDragCancel() => _finishVerticalDrag();

  void _finishVerticalDrag() {
    final mode = _verticalDragMode;
    _verticalDragMode = null;
    if (mode == 'volume' && mounted) {
      unawaited(_setVolume(_volume, persist: true));
    }
  }

  void _flashBrightnessHud() {
    _brightnessHudTimer?.cancel();
    if (mounted) {
      setState(() => _brightnessHudVisible = true);
    }
    _brightnessHudTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _brightnessHudVisible = false);
    });
  }

  Widget _androidBrightnessHud() {
    if (!_isAndroid) return const SizedBox.shrink();
    final value = (_androidBrightness ?? 0.5).clamp(0.0, 1.0);
    final icon = value < 0.35
        ? Icons.brightness_low_rounded
        : (value < 0.7
              ? Icons.brightness_medium_rounded
              : Icons.brightness_high_rounded);
    return Positioned(
      left: 0,
      right: 0,
      bottom: 110,
      child: Center(
        child: IgnorePointer(
          child: AnimatedOpacity(
            opacity: _brightnessHudVisible ? 1 : 0,
            duration: const Duration(milliseconds: 160),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.62),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, color: Colors.white, size: 18),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 132,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(3),
                      child: LinearProgressIndicator(
                        value: value,
                        minHeight: 4,
                        backgroundColor: Colors.white24,
                        valueColor: const AlwaysStoppedAnimation(Colors.white),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '${(value * 100).round()}%',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  IconData get _volumeIcon {
    if (_volume <= 0.001) return Icons.volume_off_rounded;
    if (_volume < 0.5) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  /// 调播放器自己的音量（0–1），`persist` 为 true 时写入播放设置。
  Future<void> _setVolume(double value, {bool persist = false}) async {
    final volume = value.clamp(0.0, 1.0).toDouble();
    if (_volume > 0.001) _lastVolume = _volume;
    if (mounted) setState(() => _volume = volume);
    await _controller?.setVolume(volume);
    if (!persist) return;
    final app = _app;
    await app.setPlayerSettings(app.playerSettings.copyWith(volume: volume));
  }

  /// 鼠标滚轮：向上加音量，向下减音量（每次一格 5%，与 ↑/↓ 一致）。
  void _onWheelVolume(double dy) {
    if (dy == 0) return;
    unawaited(_setVolume(_volume + (dy < 0 ? 0.05 : -0.05)));
    _flashVolumeHud();
    _showControls();
    _volumeWheelTimer?.cancel();
    _volumeWheelTimer = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      unawaited(_setVolume(_volume, persist: true));
    });
  }

  /// 音量提示：每次调整重置计时，停手 1.2 秒后自动收起。
  void _flashVolumeHud() {
    if (!mounted) return;
    setState(() => _volumeHudVisible = true);
    _volumeHudTimer?.cancel();
    _volumeHudTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _volumeHudVisible = false);
    });
  }

  void _toggleMute() {
    if (_volume > 0.001) {
      unawaited(_setVolume(0, persist: true));
    } else {
      unawaited(
        _setVolume(_lastVolume <= 0.001 ? 1 : _lastVolume, persist: true),
      );
    }
  }

  Future<void> _showVolume() => showVolumeSheet(
    context: context,
    volume: _volume,
    onChanged: (v) => _setVolume(v),
    onCommit: (v) => _setVolume(v, persist: true),
    onToggleMute: _toggleMute,
    hint: '↑ / ↓ 以 5% 步进调节，M 静音；播放器音量与 Windows 系统音量互不影响。',
  );

  void _onNativeFullScreenChanged() {
    if (!mounted || _fsToggling) return;
    final next = windowFullScreen.value;
    if (_fullscreen == next) return;
    setState(() => _fullscreen = next);
  }

  Future<void> _toggleFullscreen() async {
    if (_androidImmersive || _exiting || !mounted) return;
    // 小窗也允许全屏：进入全屏后临时铺满屏幕，退出全屏时窗口恢复成原来的
    // 小窗尺寸，`_mini` 状态保持不变。
    if (_fsToggling) return;
    _fsToggling = true;
    final next = !_fullscreen;
    try {
      // Windows 瞬切：不重置动画，画面不会先黑一帧。其他平台保留压黑淡入，
      // 先把过渡动画归零，窗口切换后的第一帧从黑场开始。
      setState(() {
        _fullscreen = next;
        if (!_fsInstant) _fsAnim.value = 0;
      });
      if (_isMobile) {
        await SystemChrome.setEnabledSystemUIMode(
          next ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
        );
      } else {
        await setWindowFullscreen(next);
      }
    } catch (e, s) {
      AppLog.e('player', '切换全屏失败', e, s);
      if (mounted) _toast('全屏切换未完成，请重试');
    } finally {
      // 原生窗口调用失败也不能把淡入动画停在黑场；成功与失败都统一归位。
      if (mounted && !_fsInstant) {
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) _fsAnim.forward();
      }
      _fsToggling = false;
    }
  }

  bool get _isMobile =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  bool get _isDesktop => !kIsWeb && !_isMobile;

  /// Windows 全屏切换是**瞬时**的：窗口一次切到位，画面全程可见。
  ///
  /// 旧实现用「整屏压黑 + 260ms 淡入」去遮窗口尺寸跳变，但全屏窗口铺满屏幕时
  /// 那一帧纯黑就是「屏幕黑一下」，比尺寸跳变本身更突兀。主流播放器
  /// （PotPlayer / VLC / mpv）全屏都是瞬切、不压黑，这里对齐它们。
  bool get _fsInstant => defaultTargetPlatform == TargetPlatform.windows;

  Future<void> _toggleAlwaysOnTop() async {
    if (!_isDesktop) return;
    final next = !_alwaysOnTop;
    setState(() => _alwaysOnTop = next);
    await setAppWindowAlwaysOnTop(next);
    if (mounted) _toast(next ? '窗口已置顶（仅本次播放生效）' : '已取消窗口置顶');
  }

  Future<void> _toggleMini() => _setMini(!_mini);

  /// 展开 / 收起小窗；[announce] 只在用户手动切换时提示。
  Future<void> _setMini(bool next, {bool announce = true}) async {
    if (!_isDesktop || next == _mini) return;
    if (next) {
      // 小窗不显示倒计时浮层：进入小窗即安全取消本次自动连播，不留后台切集。
      _cancelNextCountdown(suppress: true);
    }
    if (next && _fullscreen) await _toggleFullscreen();
    if (next) {
      _pinnedBeforeMini = _alwaysOnTop;
      await enterMiniPlayerWindow();
    } else {
      await exitMiniPlayerWindow();
    }
    if (!mounted) return;
    setState(() {
      _mini = next;
      if (next) {
        // 小窗本身始终置顶；顶栏图钉同步为「已置顶」，可在小窗里手动取消。
        _alwaysOnTop = true;
        _controls = false;
      } else {
        _alwaysOnTop = _pinnedBeforeMini;
      }
    });
    // exitMiniPlayerWindow 会把置顶关掉，这里恢复退出小窗后的选择。
    if (!next) await setAppWindowAlwaysOnTop(_alwaysOnTop);
    if (next && announce) _toast('小窗模式：窗口已置顶，点画面显示控制');
  }

  bool get _phoneFullscreenRoute =>
      _androidPhone &&
      !_immersiveMode &&
      _landscapeUiApplied &&
      widget.onExit == null;

  Future<void> _exitPage() async {
    if (!mounted || _exiting) return;
    _exiting = true;
    if (_isAndroid) {
      AppLog.i('player', 'Android 请求退出播放页');
      unawaited(AppLog.flush());
    }
    _diagClosePlayback();
    // 独立窗口关闭后主窗口会重新读盘，先把最后进度落下来。
    if (_phoneFullscreenRoute) {
      unawaited(_saveProgress().catchError((_) {}));
    } else {
      try {
        await _saveProgress();
      } catch (_) {}
    }
    if (!mounted) return;
    _reportClosedProgress();
    final exit = widget.onExit;
    if (exit != null) {
      try {
        await exit();
      } finally {
        if (mounted) _exiting = false;
      }
      return;
    }
    // 保存进度期间系统返回可能已经弹出当前路由，不能连带弹出详情页。
    if (ModalRoute.of(context)?.isCurrent == false) {
      _exiting = false;
      return;
    }
    if (_phoneFullscreenRoute) {
      final controller = _controller;
      controller?.removeListener(_onPlayerValue);
      _saveTimer?.cancel();
      _cancelBufferTimeout();
      _stopPerformanceLog();
      setState(() {
        _openSeq++;
        _controller = null;
      });
      _androidDisplay.popAndClose(
        context,
        controller,
        pending: _controllerDisposePending,
      );
      return;
    }
    Navigator.of(context).pop();
  }

  /// 把最后一次进度交给 [PlayerSession.onClosedProgress]（只报一次）。
  ///
  /// 流转接收端靠它把进度回传给推送方；没真正起播（时长为 0）时不报，
  /// 否则会把推送方的历史拽回 0。
  void _reportClosedProgress() {
    final hook = widget.session.onClosedProgress;
    if (hook == null || _closedProgressReported) return;
    if (!_opened || _duration.inMilliseconds <= 0) return;
    _closedProgressReported = true;
    try {
      hook(_position.inMilliseconds, _duration.inMilliseconds);
    } catch (_) {
      // 回传失败不影响退出播放。
    }
  }

  void _requestExit() {
    _cancelNextCountdown();
    unawaited(_exitPage());
  }

  /// 活动档案变化：新档案看不到当前作品时立即停播并退出。
  ///
  /// 成人之间切换仍沿用会话绑定（独立窗口/书签不串档）；只有新档案受限且
  /// 当前内容不在其允许范围时才强制结束，避免儿童看到上一档案的画面。
  /// 档案/作品变化时重建统计会话；旧会话立即结清并持久化。
  void _ensureViewingTracker() {
    final workId = _workKeyOf(_detail);
    if (_viewingTracker != null && _viewingWorkKey == workId) return;
    _flushViewingTracker();
    _viewingWorkKey = workId;
    _viewingBuffering = false;
    _viewingPersisted = 0;
    _viewingSegmentStartMonoMs = 0;
    _viewingSegmentStartWallMs = 0;
    _viewingProvisionalMonoMs = 0;
    _viewingMono
      ..reset()
      ..start();
    final tracker = ViewingSessionTracker(
      memberId: _sessionViewerId.value,
      profileId: _sessionProfileId,
      workId: workId,
      sessionId: 'v${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}',
      monotonicNowMs: () => _viewingMono.elapsedMilliseconds,
      wallNowMs: () => DateTime.now().millisecondsSinceEpoch,
      utcOffsetMinutes: DateTime.now().timeZoneOffset.inMinutes,
      incognito: _ephemeral,
    );
    _viewingTracker = tracker;
    if (_controller?.value.isPlaying == true) {
      tracker.play();
      _markViewingSegmentStart();
    }
  }

  void _markViewingSegmentStart() {
    _viewingSegmentStartMonoMs = _viewingMono.elapsedMilliseconds;
    _viewingSegmentStartWallMs = DateTime.now().millisecondsSinceEpoch;
    _viewingProvisionalMonoMs = _viewingSegmentStartMonoMs;
  }

  void _flushViewingTracker() {
    final tracker = _viewingTracker;
    _viewingTracker = null;
    _viewingWorkKey = null;
    _viewingBuffering = false;
    _viewingSegmentStartMonoMs = 0;
    _viewingSegmentStartWallMs = 0;
    _viewingProvisionalMonoMs = 0;
    if (tracker == null) return;
    tracker.stop();
    _persistViewingEventsFrom(tracker);
  }

  /// 只追加本会话尚未落盘的事件；写入成功后才推进已持久化下标。
  ///
  /// 失败时保留下标，下一次暂停/检查点会重试；重复 id 由存储层去重。
  void _persistViewingEventsFrom(ViewingSessionTracker tracker) {
    final events = tracker.events;
    if (events.length <= _viewingPersisted) return;
    final pending = events.sublist(_viewingPersisted);
    if (pending.isEmpty) return;
    final confirmedCount = events.length;
    unawaited(
      _app.recordViewingEvents(_sessionViewerId, pending).then((ok) {
        if (ok && confirmedCount > _viewingPersisted) {
          _viewingPersisted = confirmedCount;
        }
      }),
    );
  }

  /// 播放中滚动写入同一条事件快照（id 与最终结清事件一致）。
  ///
  /// 这样长播只占一条事件，不会因频繁切段逼近事件上限；进程被关闭或崩溃时
  /// 最多丢掉最后一个检查点间隔。最终 pause/stop 会用同 id 覆盖为精确值。
  void _checkpointViewingProvisional(ViewingSessionTracker tracker) {
    if (!tracker.isRunning || tracker.incognito) return;
    if (_viewingSegmentStartMonoMs <= 0) return;
    final mono = _viewingMono.elapsedMilliseconds;
    final elapsed = mono - _viewingSegmentStartMonoMs;
    if (elapsed < _viewingCheckpointIntervalMs) return;
    if (mono - _viewingProvisionalMonoMs < _viewingCheckpointIntervalMs) return;
    _viewingProvisionalMonoMs = mono;
    final wall = DateTime.now().millisecondsSinceEpoch;
    final event = (
      id: 'view:${tracker.sessionId}:${tracker.events.length + 1}',
      memberId: tracker.memberId,
      profileId: tracker.profileId,
      workId: tracker.workId,
      episodeId: tracker.episodeId,
      sessionId: tracker.sessionId,
      startedAtMs: _viewingSegmentStartWallMs,
      endedAtMs: wall < _viewingSegmentStartWallMs
          ? _viewingSegmentStartWallMs
          : wall,
      activeMs: elapsed,
      utcOffsetMinutes: tracker.utcOffsetMinutes,
      source: tracker.source,
      incognito: false,
    );
    unawaited(
      _app.recordViewingEvents(_sessionViewerId, [event], notify: false),
    );
  }

  /// 把播放器状态映射为统计段：缓冲/暂停结清，seek 单独切断。
  void _syncViewingTracker(VideoPlayerValue value) {
    _ensureViewingTracker();
    final tracker = _viewingTracker;
    if (tracker == null) return;
    final wasRunning = tracker.isRunning;
    tracker.setIncognito(_ephemeral);
    if (value.isBuffering) {
      _viewingBuffering = true;
      tracker.bufferStart();
      _persistViewingEventsFrom(tracker);
      return;
    }
    if (_viewingBuffering) {
      _viewingBuffering = false;
      if (value.isPlaying) tracker.play();
    }
    if (value.isPlaying) {
      tracker.play();
    } else {
      tracker.pause();
    }
    if (!wasRunning && tracker.isRunning) _markViewingSegmentStart();
    _persistViewingEventsFrom(tracker);
    _checkpointViewingProvisional(tracker);
  }

  /// 同一档案的明确许可可能在播放中被家长撤回：轮询共享许可文档。
  ///
  /// 独立播放器窗口是另一个引擎，收不到主窗口的 AppState 通知；必须让本
  /// isolate 的偏好缓存失效后重读共享文件，不能读旧缓存。
  void _startPermissionWatch() {
    _permissionWatchTimer?.cancel();
    unawaited(_refreshPermissionWatch(force: true));
    _permissionWatchTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_refreshPermissionWatch());
    });
  }

  Future<void> _refreshPermissionWatch({bool force = false}) async {
    if (!mounted || _permissionPolling) return;
    _permissionPolling = true;
    try {
      final raw = await _app.store.readRawMetaFresh(
        AppState.kFamilyAllowanceStoreKey,
      );
      if (!mounted) return;
      if (!force && raw == _lastAllowanceRaw) return;
      _lastAllowanceRaw = raw;
      _app.refreshFamilyVisibility();
      _onAppPermissionChanged();
    } catch (_) {
      // 读取失败保持当前许可，下一轮再试。
    } finally {
      _permissionPolling = false;
    }
  }

  void _onAppPermissionChanged() {
    if (!mounted || _viewerBlocked) return;
    final item = VodItem(
      id: _detail.id,
      name: _detail.name,
      remarks: _detail.remarks,
      type: _detail.type,
      sourceKey: _detail.sourceKey,
    );
    // 不论成员是否变化都重判实际作品：同档案撤回明确许可也要立即停播。
    if (_app.familyAllowsVod(item, surface: 'history')) return;
    _viewerBlocked = true;
    _prefetch.dispose();
    _prefetchEpisodeKey = '';
    _prefetchTriggered = false;
    PlaybackInUseRegistry.remove(_inUsePath);
    _inUsePath = '';
    _cancelPendingSkipPick();
    _flushViewingTracker();
    final controller = _controller;
    if (controller != null) unawaited(controller.pause());
    _app.isPlayingSomething = false;
    AppLog.i('player', '当前档案已无权查看该作品，停止播放并退出');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_exitPage());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _performanceLog?.lifecycle(state);
    _playbackVisible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    final controller = _controller;
    if (controller != null) _watchBuffer(controller);
    // 切后台、锁屏或窗口失焦：结束长按加速并恢复普通倍速，不留下临时状态。
    if (state != AppLifecycleState.resumed && _holdingRate) {
      unawaited(_endHoldRate());
    }
  }

  @override
  void dispose() {
    _exiting = true;
    if (_isAndroid) {
      AppLog.i(
        'player',
        'Android 播放页开始释放 kernel=${_fvpRegistered ? "fvp" : "exo"} initialized=${_controller?.value.isInitialized}',
      );
      unawaited(AppLog.flush());
    }
    _emitPlaybackSignal(PlayerPlaybackSignal.cancelled, '播放器在起播前关闭');
    WidgetsBinding.instance.removeObserver(this);
    TvAssistActionRouter.unregister(this);
    _app.removeListener(_onAppPermissionChanged);
    _permissionWatchTimer?.cancel();
    _permissionWatchTimer = null;
    _flushViewingTracker();
    _diagClosePlayback();
    _prefetch.dispose();
    _prefetchEpisodeKey = '';
    _prefetchTriggered = false;
    PlaybackInUseRegistry.remove(_inUsePath);
    _inUsePath = '';
    // MISA-06-02 B2：播放退出释放占用后，按当前成员复核重启前遗留的
    // 完播清理登记；无法确认的文件保留。
    unawaited(() async {
      try {
        await _app.videoDownloads.resumePendingWatchedCleanupsOnRestart(
          memberId: _sessionViewerId.value,
          isChild: _app.activeViewerMember?.kind == ViewerKind.child,
          actingMemberId: _app.activeViewerId.value,
        );
      } catch (error) {
        AppLog.w('download', '播放退出后复核完播清理失败：$error');
      }
    }());
    _clearIncognitoSubtitleFiles();
    _episodeSheetRevision.dispose();
    unawaited(LocalRelay.instance.trimStreamCache());
    // 离开播放器：清掉「正在播放」标志，流转进来时就不会再弹打断确认。
    _app.isPlayingSomething = false;
    // 离开播放器即作废睡眠定时器：它的作用域就是这一集，不该在后台继续倒计时。
    _sleepTimer.dispose();
    _cancelBufferTimeout();
    _bufferingHintTimer?.cancel();
    _brightnessHudTimer?.cancel();
    if (_isAndroid && _brightnessOverridden) {
      unawaited(
        _androidDeviceChannel.invokeMethod<void>('setScreenBrightness', -1.0),
      );
    }
    BossKeyService.instance.unbindPlayer(this);
    TvAssistActionRouter.unregister(this);
    TvAssistActionRouter.unregisterMedia(this);
    _app.removeListener(_onAssistSettingsChanged);
    _clearAssistSubtitleFiles();
    // 一起看：只解绑监听，**不散场**。
    //
    // 房间的生命周期归「功能 → 一起看」管：房主关掉播放器只是暂时没在播，
    // 房间应当保留（换一集 / 重开播放器都能继续），观众也还在等房主。
    // 以前这里直接 leave()，等于「关播放器即散场」，所以建房 / 加入
    // 只能发生在播放器里。
    if (_partyBound) {
      _app.watchParty.removeListener(_onPartyUpdate);
      _partyBound = false;
    }
    if (_opened && !_androidDisplay.closing) _saveProgress();
    _reportClosedProgress();
    // 网盘取流地址指向常驻 JVM 自己的内存服务，离开播放器就回收该进程。
    // 但地址已交给外部播放器时不能回收：Yaozhi MPV / PotPlayer 还在读 /chunk。
    if (_opened && !_handedToExternalPlayer) {
      unawaited(_app.sourceService.jar.stopPlayback());
    }
    _nextCountdown.dispose();
    _timelineTick.dispose();
    _danmakuTick.dispose();
    _danmakuMatch.dispose();
    _detailsTick.dispose();
    _hideTimer?.cancel();
    _chromeAutoHide.dispose();
    _chromeFocus.removeListener(_syncChromeFocusHolding);
    _progressFocus.removeListener(_onProgressFocusChanged);
    _rootFocus.dispose();
    _chromeFocus.dispose();
    _chromeEntry.dispose();
    _progressFocus.dispose();
    _sliderFocus.dispose();
    _disposeTimelinePreviewSource();
    _disposeMediaTimeline();
    for (final node in _chromeActionFocus.values) {
      node.dispose();
    }
    _chromeActionFocus.clear();
    _saveTimer?.cancel();
    _detailsTimer?.cancel();
    _driveSlowTimer?.cancel();
    _driveSlowTimer = null;
    _cancelPendingSkipPick();
    final autoSearchDone = _autoSearchDone;
    if (autoSearchDone != null && !autoSearchDone.isCompleted) {
      autoSearchDone.complete();
    }
    final autoSearchSub = _autoSearchSub;
    if (autoSearchSub != null) unawaited(autoSearchSub.cancel());
    _autoSearchSub = null;
    _autoSearchTimer?.cancel();
    _autoSearchTimer = null;
    if (_sleepHeld) {
      _sleepHeld = false;
      SleepInhibitor.releaseAll();
    }
    if (_mini) unawaited(exitMiniPlayerWindow());
    // 置顶只在本次播放会话内有效：离开播放器时无论如何都复位。
    unawaited(setAppWindowAlwaysOnTop(false));
    _volumeWheelTimer?.cancel();
    _volumeHudTimer?.cancel();
    _fsAnim.dispose();
    _controller?.removeListener(_onPlayerValue);
    if (_isAndroid) {
      final keepLandscape = _immersiveMode || kMisaTv;
      final restoreBars = _landscapeUiApplied || _fullscreen;
      unawaited(
        _androidDisplay.close(
          _controller,
          pending: _controllerDisposePending,
          keepLandscape: keepLandscape,
          restoreBars: restoreBars,
          restoreOrientation: _opened && (restoreBars || keepLandscape),
        ),
      );
    } else {
      unawaited(_controller?.dispose());
    }
    _controller = null;
    final isDesktop =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.macOS);
    if (_fullscreen && isDesktop && !_immersiveMode) {
      setWindowFullscreen(false);
    } else if (!_isAndroid &&
        !isDesktop &&
        (_fullscreen || _landscapeUiApplied)) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    if (_opened && _isMobile && !_isAndroid) {
      unawaited(
        SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]),
      );
    }
    if (_isDesktop) {
      windowFullScreen.removeListener(_onNativeFullScreenChanged);
    }
    super.dispose();
  }

  /// 播放器按键入口：面板优先 → 控制栏焦点优先 → 根焦点。
  ///
  /// 分三层的原因：遥控器的方向键 / OK / 返回在三种位置上的语义完全不同，
  /// 旧实现只有根焦点一层，方向键被无条件吞掉，遥控器进不了控制栏。
  /// 映射本身抽在 `player/player_key_map.dart`，便于单测。
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final vertical =
        kMisaTv &&
        (event.logicalKey == LogicalKeyboardKey.arrowUp ||
            event.logicalKey == LogicalKeyboardKey.arrowDown);
    if (event is! KeyDownEvent && !(vertical && event is KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    // 文本输入 / 搜索 / 书签改名时不响应播放器快捷键（优先级：弹层 >
    // 控制栏 > 画面，输入框获得焦点时直接放行）。
    if (_textInputHasFocus()) return KeyEventResult.ignored;
    final layer = _panelOpen > 0
        ? PlayerKeyLayer.panel
        : (_controls && _chromeFocus.hasFocus
              ? PlayerKeyLayer.chrome
              : PlayerKeyLayer.root);
    if (vertical && layer == PlayerKeyLayer.chrome) {
      final down = event.logicalKey == LogicalKeyboardKey.arrowDown;
      final tool = _chromeActionFocus[ChromeActionId.danmaku];
      if (down &&
          _progressFocus.hasFocus &&
          tool?.context != null &&
          tool!.canRequestFocus) {
        tool.requestFocus();
      } else {
        moveTvRow(_chromeFocus, down: down);
      }
      return KeyEventResult.handled;
    }
    final mapped = layer == PlayerKeyLayer.root && !vertical
        ? _shortcutActionFor(event.logicalKey)
        : null;
    final action = mapped != null
        ? _playerKeyActionForShortcut(mapped)
        : playerKeyActionOf(
            event.logicalKey,
            tvSemantics: _tvSemantics,
            layer: layer,
            tvRemote: kMisaTv,
          );
    switch (action) {
      case PlayerKeyAction.focusTimeline:
        _showControls();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_controls || _panelOpen > 0) return;
          if (_progressFocus.context != null) {
            _progressFocus.requestFocus();
          } else {
            _chromeEntry.requestFocus();
          }
        });
        return KeyEventResult.handled;
      case PlayerKeyAction.none:
        return KeyEventResult.ignored;
      case PlayerKeyAction.closePanel:
        Navigator.of(context).maybePop();
        return KeyEventResult.handled;
      case PlayerKeyAction.togglePlay:
        _togglePlay();
        _showControls();
        // 遥控器按 OK 的目的就是操作控制栏：把焦点带进去，方向键才有东西可移。
        if (_tvSemantics) _focusChromeEntry();
        return KeyEventResult.handled;
      case PlayerKeyAction.stop:
        _controller?.pause();
        _showControls();
        return KeyEventResult.handled;
      case PlayerKeyAction.seekBackward:
        _seekBy(const Duration(seconds: -10));
        _showControls();
        return KeyEventResult.handled;
      case PlayerKeyAction.seekForward:
        _seekBy(const Duration(seconds: 10));
        _showControls();
        return KeyEventResult.handled;
      case PlayerKeyAction.volumeUp:
        unawaited(_setVolume(_volume + 0.05, persist: true));
        _flashVolumeHud();
        _showControls();
        return KeyEventResult.handled;
      case PlayerKeyAction.volumeDown:
        unawaited(_setVolume(_volume - 0.05, persist: true));
        _flashVolumeHud();
        _showControls();
        return KeyEventResult.handled;
      case PlayerKeyAction.toggleMute:
        _toggleMute();
        _flashVolumeHud();
        _showControls();
        return KeyEventResult.handled;
      case PlayerKeyAction.toggleFullscreen:
        _toggleFullscreen();
        return KeyEventResult.handled;
      case PlayerKeyAction.back:
        if (kMisaTv && _controls && _chromeFocus.hasFocus) {
          _toggleControls();
          return KeyEventResult.handled;
        }
        if (_fullscreen) {
          _toggleFullscreen();
        } else {
          _requestExit();
        }
        return KeyEventResult.handled;
      case PlayerKeyAction.openMenu:
        unawaited(_showPlayerMenu());
        return KeyEventResult.handled;
      case PlayerKeyAction.showHelp:
        unawaited(showPlayerKeyHelp(context, live: false, tv: _tvSemantics));
        return KeyEventResult.handled;
      case PlayerKeyAction.nextEpisode:
        if (!_live && _index + 1 < _episodes.length) {
          unawaited(_switchTo(_index + 1));
        }
        return KeyEventResult.handled;
      case PlayerKeyAction.previousEpisode:
        if (!_live && _index > 0) unawaited(_switchTo(_index - 1));
        return KeyEventResult.handled;
    }
  }

  /// 当前打开的面板层数（由 `showPlayerSheet` 维护）。
  int get _panelOpen => playerSheetDepth.value;

  /// 焦点进入 / 离开控制栏时同步自动隐藏：遥控器正在栏里移动，栏不能消失。
  void _syncChromeFocusHolding() =>
      _chromeAutoHide.setFocusHolding(_controls && _chromeFocus.hasFocus);

  /// 把焦点交给控制栏里的播放键。
  void _focusChromeEntry() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controls) return;
      // 缓冲时中央按键不在树中，遥控器仍可从进度条进入控制栏。
      if (_chromeEntry.context != null) {
        _chromeEntry.requestFocus();
      } else if (_progressFocus.context != null) {
        _progressFocus.requestFocus();
      }
    });
  }

  /// 收起控制栏时焦点一并回到根节点，否则遥控器方向键会打在看不见的按钮上。
  void _releaseChromeFocus() {
    if (_chromeFocus.hasFocus) _rootFocus.requestFocus();
    _syncChromeFocusHolding();
  }

  void _onProgressFocusChanged() {
    if (!mounted) return;
    if (_progressFocused == _progressFocus.hasFocus) return;
    setState(() => _progressFocused = _progressFocus.hasFocus);
  }

  /// 进度条聚焦时的左右键：±10 秒；按住不放（KeyRepeatEvent）连续快进 / 快退。
  KeyEventResult _onProgressKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (tvIntentOf(event.logicalKey, tvSemantics: true)) {
      case TvIntent.ok when kMisaTv:
        if (event is KeyDownEvent) _togglePlay();
        return KeyEventResult.handled;
      case TvIntent.left:
        _seekBy(const Duration(seconds: -10));
        return KeyEventResult.handled;
      case TvIntent.right:
        _seekBy(const Duration(seconds: 10));
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  /// 播放失败时按片名回主界面做一次全源搜索，方便直接换到其他源。
  void _switchSource() {
    final name = _detail.name.trim();
    if (name.isEmpty) {
      _toast('没有可搜索的片名');
      return;
    }
    final remote = widget.onSwitchSource;
    if (remote != null) {
      unawaited(remote(name));
      return;
    }
    AppScope.of(context).requestSearch(name);
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  /// part 里的 extension 不能直接调用 @protected 的 setState，统一走这里。
  void _setState(VoidCallback fn) => setState(fn);

  void _toast(String message) {
    if (!mounted) return;
    // 播放器底栏是自绘的：默认 fixed SnackBar 会压在进度条和播放键上。
    // 改成悬浮提示，并抬高到底栏上方，效果接近 Android Toast。
    const bottomGap = 150.0;
    final screenHeight = MediaQuery.sizeOf(context).height;
    final gap = (bottomGap + MediaQuery.paddingOf(context).bottom)
        .clamp(24.0, screenHeight * 0.5)
        .toDouble();
    final messenger = ScaffoldMessenger.of(context);
    messenger.removeCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            height: 1.4,
          ),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: Colors.black.withValues(alpha: 0.86),
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        margin: EdgeInsets.fromLTRB(24, 0, 24, gap),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  /// 悬浮层的进度格式：`1:08` / `30:00` / `1:02:00`（分钟不补零）。
  String _fmtOverlay(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$s' : '$m:$s';
  }

  void _toggleDetails() {
    setState(() => _detailsVisible = !_detailsVisible);
    _startDetailsTimer();
    if (_detailsVisible) _showControls();
    // 记忆开关状态：下次打开播放器沿用这次的选择。
    unawaited(
      _app.setPlayerSettings(
        _app.playerSettings.copyWith(overlayVisible: _detailsVisible),
      ),
    );
  }

  /// 时钟、码率、缓冲这些不是播放器回调驱动，靠每秒重绘。
  void _startDetailsTimer() {
    _detailsTimer?.cancel();
    _detailsTimer = null;
    if (!_detailsVisible) {
      _mediaStats = null;
      _netSmoother.reset();
      return;
    }
    _updateDetailsStats();
    _detailsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _updateDetailsStats();
      if (mounted) _detailsTick.value++;
    });
  }

  /// 同步顶栏的分辨率文案。
  ///
  /// 优先用 `VideoPlayerValue.size`；fvp 偶尔不给尺寸，这时只在还没有值时读一次
  /// libmdk 的 MediaInfo 兜底（[_onPlayerValue] 回调很密，不能每次都读）。
  void _syncResolutionLabel(VideoPlayerValue value) {
    final w = value.size.width.round();
    final h = value.size.height.round();
    if (w > 0 && h > 0) {
      final next = '$w×$h';
      if (next != _resolutionLabel) _resolutionLabel = next;
      return;
    }
    if (_resolutionLabel.isNotEmpty) return;
    final stats = _readMediaStats();
    final sw = stats?.width ?? 0;
    final sh = stats?.height ?? 0;
    if (sw > 0 && sh > 0) _resolutionLabel = '$sw×$sh';
  }

  /// 每秒采样一次 fvp MediaInfo，并更新平滑后的网速展示值。
  void _updateDetailsStats() {
    final stats = _readMediaStats();
    _mediaStats = stats;
    _netSmoother.add(stats?.bitRate ?? 0);
  }

  /// 刷新播放（主流播放器行为）：按当前进度重新取链、重建播放器。
  Future<void> _refreshPlayback() async {
    if (_refreshing || _resolving) return;
    final posMs = _position.inMilliseconds;
    _refreshing = true;
    if (mounted) setState(() {});
    _toast('正在刷新播放地址…');
    try {
      await _openEpisode(index: _index, startMs: posMs > 2000 ? posMs : 0);
    } finally {
      _refreshing = false;
      if (mounted) setState(() {});
    }
  }

  PlayPlatform _diagPlatform() {
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
        return PlayPlatform.windows;
      case TargetPlatform.android:
        return PlayPlatform.android;
      case TargetPlatform.iOS:
        return PlayPlatform.ios;
      case TargetPlatform.macOS:
        return PlayPlatform.macos;
      case TargetPlatform.linux:
        return PlayPlatform.linux;
      case TargetPlatform.fuchsia:
        return kIsWeb ? PlayPlatform.web : PlayPlatform.unknown;
    }
  }

  PlayKernel _diagKernel() {
    if (_mdkEnabled && (!_isAndroid || _app.playerSettings.useFfmpeg)) {
      return PlayKernel.fvpLibmdk;
    }
    if (_useSurfaceView) return PlayKernel.exoPlayer;
    return PlayKernel.unknown;
  }

  void _diagBeginRequest() {
    final recorder = PlayDiagnosisRecorder.instance;
    final startKind = _diagHadRequest ? PlayStartKind.warm : PlayStartKind.cold;
    _diagHadRequest = true;
    _diagRequestId = recorder.beginRequest(
      kind: PlayKind.vod,
      platform: _diagPlatform(),
      kernel: _diagKernel(),
      startKind: startKind,
      ephemeral: _ephemeral,
      memberKey: _app.activeMemberKey,
    );
    _diag = null;
    _diagInitialized = false;
    _diagBufferingActive = false;
    _diagLastPositionMs = 0;
    _lastDiagFailure = DiagnoseFailure.unknown;
  }

  _DiagHandle? _diagBeginAttempt(
    int? requestId, {
    required bool retry,
    required bool switched,
  }) {
    if (requestId == null) return null;
    final profile = _app.activeProfileId ?? '';
    // 稳定线路标识：订阅 + 来源 + 线路名，不含当前集下标/临时签名地址。
    final lineIdentity = 'vod|$profile|${_site.key}|$_flag';
    final sourceIdentity = '$profile|${_site.key}';
    final token = PlayDiagnosisRecorder.instance.beginAttempt(
      requestId,
      isRetry: retry,
      isSwitched: switched,
      lineIdentity: lineIdentity,
      sourceIdentity: sourceIdentity,
    );
    final handle = token == null ? null : _DiagHandle(requestId, token);
    _diag = handle;
    _diagInitialized = false;
    _diagBufferingActive = false;
    _diagLastPositionMs = 0;
    return handle;
  }

  /// 以下方法都绑定到调用时捕获的不可变 [diag]，旧异步回调不会读写当前新尝试。
  void _diagStageStart(_DiagHandle? diag, PlayStage stage) {
    diag?.stageStart(stage);
  }

  void _diagStageEnd(
    _DiagHandle? diag,
    PlayStage stage, {
    bool failed = false,
  }) {
    diag?.stageEnd(stage, failed: failed);
  }

  void _diagStageUnknown(_DiagHandle? diag, PlayStage stage) {
    diag?.stageUnknown(stage);
  }

  void _diagTrackBuffering(VideoPlayerValue value) {
    final diag = _diag;
    if (diag == null || !_diagInitialized) return;
    final recorder = PlayDiagnosisRecorder.instance;
    final pos = value.position.inMilliseconds;
    final jumped = (pos - _diagLastPositionMs).abs() > 1500;
    _diagLastPositionMs = pos;
    final active =
        value.isBuffering && _playing && !_resolving && _error.isEmpty;
    if (active && !_diagBufferingActive) {
      _diagBufferingActive = true;
      recorder.markBufferingStart(
        diag.requestId,
        userPaused: !value.isPlaying,
        seeking: jumped || _seekDragTarget != null,
        exiting: false,
        started: true,
      );
    } else if (!active && _diagBufferingActive) {
      _diagBufferingActive = false;
      recorder.markBufferingEnd(diag.requestId);
    }
  }

  void _diagFailAttempt(
    _DiagHandle? diag,
    AttemptOutcome outcome,
    DiagnoseFailure failure,
  ) {
    if (diag == null) return;
    if (identical(diag, _diag)) _lastDiagFailure = failure;
    diag.endAttempt(outcome, failure);
  }

  void _diagFreezeStartup(_DiagHandle? diag) {
    if (diag == null) return;
    diag.freezeStartup();
    if (identical(diag, _diag)) _diagInitialized = true;
  }

  void _diagNotePlaybackFailure() {
    _stopPerformanceLog();
    final diag = _diag;
    if (diag == null || !_diagInitialized) return;
    PlayDiagnosisRecorder.instance.notePlaybackFailure(diag.requestId);
    _diagInitialized = false;
    _diagBufferingActive = false;
  }

  void _diagClosePlayback() {
    _stopPerformanceLog();
    final diag = _diag;
    if (diag == null) return;
    PlayDiagnosisRecorder.instance.closePlayback(diag.requestId);
    _diagInitialized = false;
    _diagBufferingActive = false;
  }

  void _diagEndRequest(RequestOutcome outcome, DiagnoseFailure failure) {
    final diag = _diag;
    if (diag == null) return;
    PlayDiagnosisRecorder.instance.endRequest(
      diag.requestId,
      outcome: outcome,
      failure: failure,
    );
    _diagInitialized = false;
    _diagBufferingActive = false;
  }

  Future<void> _showPlayDiagnosis() async {
    _performanceLog?.flush(force: true);
    await _performanceLog?.sampleTexture();
    if (!mounted || _exiting) return;
    final diag = _diag;
    // 查看时刷新片源信息，避免在播放进度回调里查询原生媒体信息。
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.windows &&
        !_ephemeral &&
        diag != null &&
        _diagInitialized &&
        _controller?.value.isInitialized == true) {
      PlayDiagnosisRecorder.instance.setPlaybackRates(
        diag.requestId,
        sourceFps: _readMediaStats()?.fps,
        displayRefreshHz: View.of(context).display.refreshRate,
      );
    }
    await showPlayDiagnosisSheet(
      context,
      recorder: PlayDiagnosisRecorder.instance,
      memberKey: _app.activeMemberKey,
    );
  }

  /// 长按「详情」：勾选要显示的指标、调整字号，保存到播放设置。
  Future<void> _showDetailsSettings() async {
    final app = _app;
    final result = await showPlayerOverlaySettings(
      context: context,
      title: '播放详情显示',
      metrics: kPlayerOverlayMetrics,
      defaultMetrics: kDefaultPlayerOverlayMetrics,
      selectedMetrics: app.playerSettings.overlayMetrics,
      fontSize: app.playerSettings.overlayFontSize,
    );
    if (result == null) return;
    await app.setPlayerSettings(
      app.playerSettings.copyWith(
        overlayMetrics: result.metrics,
        overlayFontSize: result.fontSize,
      ),
    );
    if (mounted) setState(() {});
  }

  Widget _detailsOverlay(BuildContext context) {
    final settings = _app.playerSettings;
    final fontSize = settings.overlayFontSize.clamp(10.0, 28.0).toDouble();
    final enabled = settings.overlayMetrics.toSet();
    final media = _mediaStats;
    final topLeft = _cornerLines('tl', enabled, fontSize, media);
    final topRight = _cornerLines('tr', enabled, fontSize, media);
    final bottomLeft = _cornerLines('bl', enabled, fontSize, media);
    final bottomRight = _cornerLines('br', enabled, fontSize, media);
    if (topLeft.isEmpty &&
        topRight.isEmpty &&
        bottomLeft.isEmpty &&
        bottomRight.isEmpty) {
      return const SizedBox.shrink();
    }
    final padding = EdgeInsets.fromLTRB(
      18,
      MediaQuery.paddingOf(context).top + (_controls ? 62 : 16),
      18,
      MediaQuery.paddingOf(context).bottom + (_controls ? 108 : 16),
    );
    return Positioned.fill(
      child: IgnorePointer(
        child: AnimatedPadding(
          duration: const Duration(milliseconds: 220),
          padding: padding,
          child: Stack(
            children: [
              if (topLeft.isNotEmpty)
                Align(
                  alignment: Alignment.topLeft,
                  child: _overlayColumn(topLeft),
                ),
              if (topRight.isNotEmpty)
                Align(
                  alignment: Alignment.topRight,
                  child: _overlayColumn(topRight, end: true),
                ),
              if (bottomLeft.isNotEmpty)
                Align(
                  alignment: Alignment.bottomLeft,
                  child: _overlayColumn(bottomLeft),
                ),
              if (bottomRight.isNotEmpty)
                Align(
                  alignment: Alignment.bottomRight,
                  child: _overlayColumn(bottomRight, end: true),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _overlayColumn(List<Widget> lines, {bool end = false}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: end
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: lines,
    );
  }

  List<Widget> _cornerLines(
    String corner,
    Set<String> enabled,
    double fontSize,
    _MediaStats? media,
  ) {
    final lines = <Widget>[];
    for (final metric in kPlayerOverlayMetrics) {
      if (metric.corner != corner || !enabled.contains(metric.id)) continue;
      final text = _metricText(metric.id, media);
      if (text == null || text.isEmpty) continue;
      final title = metric.id == 'title';
      lines.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Text(
            text,
            style: TextStyle(
              color: Colors.white,
              fontSize: title ? fontSize + 4 : fontSize,
              fontWeight: title ? FontWeight.w700 : FontWeight.w500,
              height: 1.25,
              shadows: const [Shadow(color: Colors.black87, blurRadius: 4)],
            ),
          ),
        ),
      );
    }
    return lines;
  }

  String? _metricText(String id, _MediaStats? media) {
    final value = _controller?.value;
    switch (id) {
      case 'title':
        return _detail.name;
      case 'episode':
        if (_live) return '直播';
        return _episodeName.isEmpty ? '${_index + 1}集' : _episodeName;
      case 'resolution':
        final w = media?.width ?? value?.size.width.round() ?? 0;
        final h = media?.height ?? value?.size.height.round() ?? 0;
        return w > 0 && h > 0 ? '$w×$h' : null;
      case 'fps':
        final fps = media?.fps ?? 0;
        return fps > 0
            ? '${fps.toStringAsFixed(fps % 1 == 0 ? 0 : 2)} fps'
            : null;
      case 'codec':
        final codec = media?.videoCodec ?? '';
        return codec.isEmpty ? null : codec;
      case 'format':
        final format = media?.format ?? '';
        return format.isEmpty ? null : format;
      case 'source':
        return _site.displayName;
      case 'line':
        return _flag;
      case 'clock':
        final now = DateTime.now();
        final h = now.hour.toString().padLeft(2, '0');
        final m = now.minute.toString().padLeft(2, '0');
        final s = now.second.toString().padLeft(2, '0');
        return '$h:$m:$s';
      case 'progress':
        if (_live) return null;
        return _duration.inMilliseconds > 0
            ? '${_fmtOverlay(_position)}/${_fmtOverlay(_duration)}'
            : null;
      case 'remaining':
        if (_live || _duration.inMilliseconds <= 0) return null;
        final left = _duration - _position;
        return left.isNegative ? null : '-${_fmtOverlay(left)}';
      case 'net':
        // ★ 数据源改成中继的真实转发字节，**显示格式保持原版不变**。
        //
        //   原版读的是 fvp 的 `MediaInfo.bitRate`，那是容器里写的标称码率：
        //   奥德赛 82.2G 那条 Remux 读出来是 0，右下角就一直空着。中继 `/play`
        //   是播放数据的必经之路，在那里数字节才是真正的下行速率。
        //   格式与原版逐字一致（`12.3 Mb/s` / `860 kb/s`），只换数据源；
        //   只有没走中继的线路（fvp 直连）才退回标称码率。
        final relayBytes = PlaySpeedMeter.instance.bytesPerSecond;
        final bits = relayBytes > 0
            ? relayBytes * 8.0
            : _netSmoother.value.toDouble();
        if (bits <= 0) return null;
        return bits >= 1000000
            ? '${(bits / 1000000).toStringAsFixed(1)} Mb/s'
            : '${(bits / 1000).round()} kb/s';
      case 'buffer':
        if (_live) return null;
        final ahead = _bufferedAhead(value);
        return ahead == null ? null : '缓冲 ${ahead.toStringAsFixed(1)}s';
      case 'audio':
        final codec = media?.audioCodec ?? '';
        if (codec.isEmpty) return null;
        final channels = media?.audioChannels ?? 0;
        return channels > 0 ? '$codec ${channels}ch' : codec;
      case 'volume':
        return value == null ? null : '音量 ${(value.volume * 100).round()}%';
      case 'rate':
        return '${_rate.toStringAsFixed(_rate % 1 == 0 ? 0 : 2)}x';
    }
    return null;
  }

  double? _bufferedAhead(VideoPlayerValue? value) {
    if (value == null || value.buffered.isEmpty) return null;
    var end = Duration.zero;
    for (final range in value.buffered) {
      if (range.end > end) end = range.end;
    }
    final ahead = end - value.position;
    return ahead.inMilliseconds <= 0 ? null : ahead.inMilliseconds / 1000;
  }

  /// 已缓冲到的位置（毫秒）：取所有 buffered range 里最靠后的 end。
  double _bufferedEndMs() {
    final value = _controller?.value;
    if (value == null || value.buffered.isEmpty) return 0;
    var end = Duration.zero;
    for (final range in value.buffered) {
      if (range.end > end) end = range.end;
    }
    return end.inMilliseconds.toDouble();
  }

  /// 把设置里的「起播预缓冲 / 最大缓冲」写进 fvp（libmdk）内核。
  ///
  /// video_player 没有等价参数，非 fvp 内核时直接跳过。换集时调用一次；
  /// 设置变更由 didChangeDependencies 触发重新下发，当前集立即生效。
  void _applyBufferRange(VideoPlayerController controller) {
    if (!_mdkEnabled) return;
    final settings = _app.playerSettings;
    final minMs = (settings.bufferMinSec * 1000)
        .round()
        .clamp(200, 30000)
        .toInt();
    final maxMs = (settings.bufferMaxSec * 1000)
        .round()
        .clamp(minMs + 500, 120000)
        .toInt();
    try {
      controller.setBufferRange(min: minMs, max: maxMs);
    } catch (_) {
      // 内核未接管时扩展会抛 StateError，退化为内核默认缓冲
    }
  }

  /// 音量标准化：只在支持音频滤镜图的内核下发，开关变化立即作用于当前集。
  void _applyAudioNormalize(VideoPlayerController controller) {
    if (!_mdkEnabled || !AudioLoudnessProcessor.supported) return;
    final enabled = _app.playerSettings.audioNormalize;
    final ok = AudioLoudnessProcessor.apply(controller, enabled: enabled);
    AppLog.i(
      'player',
      '音量标准化${enabled ? '启用' : '关闭'}${ok ? '' : '（内核未接受）'} '
          'graph=${enabled ? AudioLoudnessProcessor.filterGraph : 'off'}',
    );
    if (enabled && !ok) {
      _toast('当前内核未接受音量标准化，输出保持原样');
    }
  }

  void _onAssistSettingsChanged() {
    if (!mounted) return;
    final value = _app.playerSettings.audioNormalize;
    if (value == _lastAudioNormalize) return;
    _lastAudioNormalize = value;
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (!AudioLoudnessProcessor.supported) return;
    final ok = AudioLoudnessProcessor.apply(controller, enabled: value);
    AppLog.i(
      'player',
      '音量标准化${value ? '启用' : '关闭'}（设置变更）${ok ? '' : '（内核未接受）'} '
          'graph=${value ? AudioLoudnessProcessor.filterGraph : 'off'}',
    );
    if (!ok) {
      if (value) {
        _lastAudioNormalize = false;
        unawaited(
          _app.setPlayerSettings(
            _app.playerSettings.copyWith(audioNormalize: false),
          ),
        );
        _toast('当前内核未接受音量标准化，已保持关闭');
      } else {
        _toast('关闭音量标准化失败，输出保持原样');
      }
      return;
    }
    _toast(
      value
          ? '音量标准化已下发：${AudioLoudnessProcessor.targetLabel}'
          : '音量标准化已关闭，输出恢复原音量',
    );
  }

  /// 读 fvp 的 MediaInfo：分辨率、帧率、编码、容器与实时码率（当作网速）。
  ///
  /// fvp 未接管时扩展会抛 StateError，读不到就退化为 VideoPlayerValue。
  _MediaStats? _readMediaStats() {
    if (!_mdkEnabled) return null;
    final controller = _controller;
    if (controller == null) return null;
    try {
      final info = compatMediaInfo(controller.getMediaInfo());
      if (info == null) return null;
      final video = info.video.isNotEmpty ? info.video.first : null;
      final audio = info.audio.isNotEmpty ? info.audio.first : null;
      final result = _MediaStats(
        width: video?.width ?? 0,
        height: video?.height ?? 0,
        fps: video?.frameRate ?? 0,
        bitRate: info.bitRate,
        videoCodec: video?.codec ?? '',
        audioCodec: audio?.codec ?? '',
        audioChannels: audio?.channels ?? 0,
        format: info.format,
      );
      final diag = _diag;
      if (diag != null) {
        PlayDiagnosisRecorder.instance.setMediaBitrate(
          diag.requestId,
          result.bitRate > 0 ? result.bitRate : null,
        );
      }
      return result;
    } catch (_) {
      return null;
    }
  }

  Future<void> _openWithMpv() async {
    if (_openingMpv) return;
    _openingMpv = true;
    try {
      final cached = _cachedCurrentPlay;
      final play = cached ?? await _resolve(_index);
      if (play == null || !play.playable) {
        _toast(
          play?.message.isNotEmpty == true ? play!.message : '当前地址无法交给 MPV 播放',
        );
        return;
      }
      if (!await _warmUpExternalPlay(play)) return;
      await _saveProgress();
      final source = _app.preparePlay(play, forceRelay: true);
      AppLog.i(
        'player',
        '交给 Yaozhi MPV 前${cached != null ? '复用当前播放地址' : '重新取链'} '
            'index=$_index 原地址=${redactUrl(play.url)} '
            'MPV地址=${redactUrl(source.url)} len=${source.url.length}',
      );
      if (_detail.sourceKey.startsWith('media:') && source.headers.isNotEmpty) {
        _toast('本机中继未就绪，请继续使用内置播放器');
        return;
      }
      final playlist = source.headers.isEmpty
          ? await _externalPlaylistPath(currentUrl: source.url)
          : null;
      await MpvExtension.instance.open(
        playlist ?? source.url,
        playlist: playlist != null,
        headers: playlist == null ? source.headers : const {},
        startSeconds: playlist == null ? _position.inSeconds : 0,
      );
      // MPV 已在读本机 /chunk：页面 dispose 时保留取流 JVM，否则外部播放器 404。
      _handedToExternalPlayer = true;
      _app.sourceService.jar.holdPlaybackForExternal();
      if (!mounted) return;
      _toast(
        playlist == null
            ? '已在 Yaozhi MPV 中打开'
            : '已在 Yaozhi MPV 中打开（共 ${_episodes.length} 集选集）',
      );
      // 已经交给外部播放器：退掉内置播放器页，控制器、置顶/小窗状态都随
      // dispose 释放；取流 JVM 由上面的 holdPlaybackForExternal 保活。
      unawaited(_exitPage());
    } catch (e, s) {
      AppLog.e('player', 'Yaozhi MPV 启动失败', e, s);
      _toast('$e');
    } finally {
      _openingMpv = false;
    }
  }

  /// 识别直播流：fvp 的 isLive() 优先；拿不到时用时长上限哨兵兜底。
  bool _detectLive(VideoPlayerController controller) {
    if (_mdkEnabled) {
      try {
        if (controller.isLive()) return true;
      } catch (_) {
        // 非 fvp 内核没有 isLive
      }
    }
    // libmdk 对未知时长的直播会返回接近 Duration 上限的时长。
    return controller.value.duration > const Duration(hours: 24);
  }

  Widget _videoView() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const SizedBox.expand();
    }
    final value = controller.value;
    final video = VideoPlayer(
      controller,
      key: _isAndroid ? ObjectKey(controller) : null,
    );
    final aspect = value.aspectRatio <= 0 ? 16 / 9 : value.aspectRatio;
    final width = value.size.width <= 0 ? 1280.0 : value.size.width;
    final height = value.size.height <= 0 ? 720.0 : value.size.height;
    return switch (_fit) {
      PlayerFit.contain => Center(
        child: AspectRatio(aspectRatio: aspect, child: video),
      ),
      PlayerFit.fill => SizedBox.expand(
        child: FittedBox(
          fit: BoxFit.fill,
          child: SizedBox(width: width, height: height, child: video),
        ),
      ),
      PlayerFit.cover => ClipRect(
        child: SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.cover,
            child: SizedBox(width: width, height: height, child: video),
          ),
        ),
      ),
      PlayerFit.ratio169 => Center(
        child: AspectRatio(aspectRatio: 16 / 9, child: video),
      ),
      PlayerFit.ratio43 => Center(
        child: AspectRatio(aspectRatio: 4 / 3, child: video),
      ),
      PlayerFit.original => ClipRect(
        child: Center(
          child: SizedBox(width: width, height: height, child: video),
        ),
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    if (_androidDisplay.closing) return const SizedBox.expand();
    final dragMini =
        !_gestureLocked && _mini && _app.playerSettings.miniWindowDragAnywhere;
    // 加载提示独立于控制栏的淡入淡出，不能与中央按键或错误面板叠放。
    final showError = _error.isNotEmpty && !_buffering;
    final showLoading =
        !showError && (_controller == null || _resolving || _bufferingHint);
    final page = Scaffold(
      backgroundColor: Colors.black,
      body: AnimatedBuilder(
        animation: _fsAnim,
        builder: (context, child) {
          // 只做合成层过渡，不对整页做 Opacity/saveLayer，
          // 4K 视频全屏时也不会掉帧。
          final t = Curves.easeOutCubic.transform(_fsAnim.value);
          // Windows：瞬切，不压黑也不缩放 —— 画面全程可见，与 PotPlayer / VLC
          // 等主流播放器一致。全屏窗口铺满屏幕时，一帧纯黑就是「屏幕黑一下」，
          // 比窗口尺寸跳变本身更突兀，所以这里不再盖黑场。
          final dim = _fsInstant ? 0.0 : 1 - t;
          // 过渡动画静止时 scale 恒为 1.0，不必再包一层 Transform：省掉视频上
          // 的变换层（安卓 SurfaceView 平台视图被套变换会多一层 mutator）。
          final animating = _fsAnim.value < 1;
          final content = _fsInstant || !animating
              ? (child ?? const SizedBox.expand())
              : Transform.scale(
                  scale: _fullscreen ? 1.045 - 0.045 * t : 0.955 + 0.045 * t,
                  alignment: Alignment.center,
                  child: child,
                );
          return Stack(
            fit: StackFit.expand,
            children: [
              content,
              if (dim > 0)
                IgnorePointer(
                  child: ColoredBox(color: Colors.black.withValues(alpha: dim)),
                ),
              // 一起看：聊天悬浮窗放在最上层（控制栏也盖不住它），
              // 控制栏隐藏时自动压暗。
              if (_app.watchParty.active && !_live)
                PartyChatFab(app: _app, controlsVisible: _controls),
            ],
          );
        },
        child: Focus(
          focusNode: _rootFocus,
          autofocus: true,
          onKeyEvent: _onKey,
          child: Listener(
            // 长按被识别后系统取消触点时，Flutter 不一定再派发 onLongPressCancel。
            onPointerCancel: (_) => unawaited(_endHoldRate()),
            onPointerSignal: (event) {
              if (event is! PointerScrollEvent) return;
              _onWheelVolume(event.scrollDelta.dy);
            },
            child: MouseRegion(
              cursor: _cursorVisible
                  ? MouseCursor.defer
                  : SystemMouseCursors.none,
              onEnter: (_) => _chromeAutoHide.setPointerOutside(false),
              onExit: (_) {
                // 普通桌面播放器里鼠标点击会使按钮获得焦点；离开画面时
                // 将焦点交还画面，否则控制栏会因焦点保持而一直不收起。
                if (_isDesktop && !_tvSemantics) _releaseChromeFocus();
                _chromeAutoHide.setPointerOutside(true);
              },
              onHover: (_) => _onPointerMove(),
              child: GestureDetector(
                // 单击切换控制栏；双击执行设定动作。二者由 Flutter 手势仲裁区分：
                // 双击判定窗口内的第二次点击会取消 onTap，因此快速双击不会
                // 顺带把控制栏切一下。
                // opaque：加载中/无控制栏时子级（进度圈、弹幕层）不吸收点击，
                // 默认的 deferToChild 会导致单击落空、无法唤出控制栏返回。
                behavior: HitTestBehavior.opaque,
                onTap: _gestureLocked ? null : _toggleControls,
                onDoubleTap: _gestureLocked
                    ? null
                    : (!_live && _app.playerSettings.doubleTapPlayback
                          ? _togglePlay
                          : () => unawaited(_toggleFullscreen())),
                // 手机：画面任意位置左右滑动 = 拖动进度（松手后 seek）。
                // 锁定后禁用手势，避免误触切集 / 拖动 / 双击 / 音量亮度。
                onHorizontalDragStart: _gestureLocked || !_isMobile
                    ? null
                    : _onSeekDragStart,
                onHorizontalDragUpdate: _gestureLocked || !_isMobile
                    ? null
                    : _onSeekDragUpdate,
                onHorizontalDragEnd: _gestureLocked || !_isMobile
                    ? null
                    : _onSeekDragEnd,
                onHorizontalDragCancel: _gestureLocked || !_isMobile
                    ? null
                    : _onSeekDragCancel,
                onVerticalDragStart: _gestureLocked || !_isAndroid
                    ? null
                    : _onVerticalDragStart,
                onVerticalDragUpdate: _gestureLocked || !_isAndroid
                    ? null
                    : _onVerticalDragUpdate,
                onVerticalDragEnd: _gestureLocked || !_isAndroid
                    ? null
                    : _onVerticalDragEnd,
                onVerticalDragCancel: _gestureLocked || !_isAndroid
                    ? null
                    : _onVerticalDragCancel,
                onLongPressStart: _gestureLocked || dragMini
                    ? null
                    : (_) => _startHoldRate(),
                onLongPressEnd: _gestureLocked || dragMini
                    ? null
                    : (_) => _endHoldRate(),
                onLongPressCancel: _gestureLocked || dragMini
                    ? null
                    : _endHoldRate,
                // 小窗 + 「允许拖动小窗」开关打开：按住画面直接拖窗口。
                // 禁止长按倍速抢占拖动手势，按住后再移动也能拖动。
                onPanStart: dragMini ? (_) => startWindowDrag() : null,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (!kIsWeb &&
                        defaultTargetPlatform == TargetPlatform.windows)
                      RepaintBoundary(child: _videoView())
                    else
                      _videoView(),
                    ListenableBuilder(
                      listenable: _danmakuTick,
                      builder: (context, _) => DanmakuOverlay(
                        items: _danmaku,
                        position:
                            _position +
                            Duration(
                              milliseconds: (_app.danmakuSettings.offset * 1000)
                                  .round(),
                            ),
                        enabled: _danmakuEnabled && !_live && !_mini,
                        playing: _playing && !_buffering && !_resolving,
                        rate: _rate,
                        fontSize: _app.danmakuSettings.fontSize,
                        opacity: _app.danmakuSettings.opacity,
                        speed: _app.danmakuSettings.speed,
                        density: _app.danmakuSettings.density,
                        regionRatio: _app.danmakuSettings.regionRatio,
                      ),
                    ),
                    // 一起看：聊天消息像弹幕一样滚过（独立泳道 + 胶囊底，
                    // 与弹幕区分开）。
                    if (_app.watchParty.active && !_live && !_mini)
                      PartyChatDanmaku(app: _app),
                    if (showLoading)
                      const IgnorePointer(
                        child: Center(
                          child: DecoratedBox(
                            key: ValueKey('player-loading'),
                            decoration: BoxDecoration(
                              color: Colors.black54,
                              shape: BoxShape.circle,
                            ),
                            child: Padding(
                              padding: EdgeInsets.all(14),
                              child: SizedBox.square(
                                dimension: 32,
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 3,
                                  strokeCap: StrokeCap.round,
                                  semanticsLabel: '正在加载视频',
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (showError)
                      Center(
                        child: Container(
                          margin: const EdgeInsets.all(28),
                          padding: const EdgeInsets.all(22),
                          constraints: const BoxConstraints(maxWidth: 520),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.error_outline_rounded,
                                color: Colors.white70,
                                size: 36,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                _error,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  height: 1.5,
                                ),
                              ),
                              const SizedBox(height: 16),
                              Wrap(
                                spacing: 10,
                                alignment: WrapAlignment.center,
                                children: [
                                  FilledButton.tonalIcon(
                                    onPressed: () => _openEpisode(
                                      index: _index,
                                      startMs: _position.inMilliseconds,
                                    ),
                                    icon: const Icon(Icons.refresh_rounded),
                                    label: const Text('重试'),
                                  ),
                                  if (!_ephemeral &&
                                      _index >= 0 &&
                                      _index < _episodes.length)
                                    if (sourceWebPage(
                                          _site,
                                          episode: _episodes[_index].url,
                                        )
                                        case final page?)
                                      SourceWebButton(
                                        page: page,
                                        title: '打开本集网页',
                                      ),
                                  if (!_ephemeral)
                                    FilledButton.tonalIcon(
                                      onPressed: _switchSource,
                                      icon: const Icon(
                                        Icons.swap_horiz_rounded,
                                      ),
                                      label: const Text('换源'),
                                    ),
                                  FilledButton.tonalIcon(
                                    key: const Key('player-error-diagnosis'),
                                    onPressed: _showPlayDiagnosis,
                                    icon: const Icon(
                                      Icons.monitor_heart_outlined,
                                    ),
                                    label: const Text('本次播放诊断'),
                                  ),
                                  if (_mpvReady)
                                    FilledButton.tonalIcon(
                                      onPressed: _openWithMpv,
                                      icon: const Icon(
                                        Icons.open_in_new_rounded,
                                      ),
                                      label: const Text('用 MPV 播放'),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    PlayerChromeVisibility(
                      visible: _controls && !(_androidPhone && _gestureLocked),
                      // 哨兵：只用来判断焦点是否落在控制栏子树里（方向键据此
                      // 交回焦点遍历），自己不参与焦点遍历。
                      child: Focus(
                        focusNode: _chromeFocus,
                        canRequestFocus: false,
                        descendantsAreFocusable: !kMisaTv || _controls,
                        skipTraversal: true,
                        child: Stack(
                          children: [
                            _topBar(context),
                            if (_useCenterControls &&
                                !_mini &&
                                !showLoading &&
                                !showError)
                              Center(
                                child: Row(
                                  key: const ValueKey('player-center-controls'),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (!_live)
                                      _roundButton(
                                        icon: Icons.skip_previous_rounded,
                                        onTap: _index > 0
                                            ? () => _switchTo(_index - 1)
                                            : null,
                                      ),
                                    if (!_live) const SizedBox(width: 22),
                                    _roundButton(
                                      icon: _playing
                                          ? Icons.pause_rounded
                                          : Icons.play_arrow_rounded,
                                      size: 72,
                                      focusNode: _chromeEntry,
                                      onTap: _togglePlay,
                                    ),
                                    if (!_live) const SizedBox(width: 22),
                                    if (!_live)
                                      _roundButton(
                                        icon: Icons.skip_next_rounded,
                                        onTap: _index + 1 < _episodes.length
                                            ? () => _switchTo(_index + 1)
                                            : null,
                                      ),
                                  ],
                                ),
                              ),
                            _bottomBar(context),
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 110,
                      child: Center(
                        child: VolumeHud(
                          volume: _volume,
                          visible: _volumeHudVisible,
                        ),
                      ),
                    ),
                    if (!_controls &&
                        !_gestureLocked &&
                        _holdAppliedRate != null)
                      Positioned(
                        top: MediaQuery.paddingOf(context).top + 6,
                        right: MediaQuery.paddingOf(context).right + 12,
                        child: _holdRateHint(),
                      ),
                    _seekDragHud(),
                    _androidBrightnessHud(),
                    if (!_mini) _nextCountdownOverlay(context),
                    if (!_mini) _pauseIntroOverlay(context),
                    if (_detailsVisible && !_mini)
                      ListenableBuilder(
                        listenable: _detailsTick,
                        builder: (context, _) => _detailsOverlay(context),
                      ),
                    if (_gestureLocked) _gestureLockOverlay(context),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (!_isAndroid) return page;
    Widget androidBack(BuildContext context, Widget? child) =>
        PopScope<Object?>(
          canPop:
              !_phoneFullscreenRoute && (!kMisaTv || !_chromeFocus.hasFocus),
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) {
              if (_phoneFullscreenRoute) {
                _requestExit();
              } else if (kMisaTv && _controls && _chromeFocus.hasFocus) {
                _toggleControls();
              }
              return;
            }
            // 包括系统手势返回。趁 Surface 还在，停止送帧，并作废正在初始化的旧请求。
            _exiting = true;
            _openSeq++;
            final controller = _controller;
            if (controller != null && controller.value.isInitialized) {
              unawaited(controller.pause().catchError((_) {}));
            }
          },
          child: child!,
        );
    if (!kMisaTv) return androidBack(context, page);
    return ListenableBuilder(
      listenable: _chromeFocus,
      builder: androidBack,
      child: page,
    );
  }

  Widget _topBar(BuildContext context) {
    final mini = _mini;
    final safe = MediaQuery.paddingOf(context);
    final size = MediaQuery.sizeOf(context);
    final compact = mini || size.width < 600 || size.height < 400;
    // 宽屏底栏已标出清晰度时，标题只保留剧集和来源。
    final qualityInBar =
        !mini &&
        !_tvSemantics &&
        size.width - safe.horizontal - 48 >= 1000 &&
        MediaQuery.textScalerOf(context).scale(13) <= 16 &&
        _chromePrefs.isVisible(ChromeActionId.quality) &&
        _chromeActionAvailable(ChromeActionId.quality) &&
        _qualitySummary == _resolutionLabel;
    final subtitle = [
      _live
          ? '直播'
          : _episodeName.isEmpty
          ? '正片'
          : _episodeName,
      if (_site.displayName.isNotEmpty) _site.displayName,
      if (_flag.isNotEmpty && _flag != _site.displayName) _flag,
      if (!qualityInBar && _resolutionLabel.isNotEmpty) _resolutionLabel,
    ].join(' · ');
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      // 鼠标停在这条栏上时保持显示，移开后再倒计时收起（见 _onChromeHover）。
      child: MouseRegion(
        onEnter: (_) => _onChromeHover(true),
        onExit: (_) => _onChromeHover(false),
        child: Container(
          padding: EdgeInsets.fromLTRB(
            safe.left + (compact ? 4 : 12),
            safe.top + (compact ? 4 : 12),
            safe.right + (compact ? 4 : 12),
            compact ? 12 : 24,
          ),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0xCC000000),
                Color(0x93000000),
                Colors.transparent,
              ],
              stops: [0, 0.64, 1],
            ),
          ),
          // 播放器页没有自绘标题栏，顶栏这一行同时作为窗口拖拽区。
          // 沉浸观影与全屏都是独占屏幕，拖动没有意义（会把全屏窗口拽成普通窗口）。
          child: windowDragArea(
            Row(
              children: [
                if (!mini)
                  IconButton(
                    tooltip: '返回',
                    onPressed: _requestExit,
                    icon: const Icon(
                      Icons.arrow_back_rounded,
                      color: Colors.white,
                    ),
                  ),
                if (!compact) const SizedBox(width: 8),
                Expanded(
                  child: _holdRateHint(
                    title: Column(
                      // 标题和副标题占满返回键右侧的可用宽度，不随文字长度居中。
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        HoverMarqueeText(
                          _detail.name,
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            height: 1.25,
                            fontSize: compact
                                ? 16
                                : _tvSemantics
                                ? 24
                                : 20,
                          ),
                        ),
                        const SizedBox(height: 4),
                        HoverMarqueeText(
                          subtitle,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.8),
                            fontSize: compact
                                ? 12
                                : _tvSemantics
                                ? 16
                                : 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (!mini && _isMobile && !kMisaTv && !_gestureLocked)
                  IconButton(
                    key: const Key('player-lock-button'),
                    tooltip: '锁定手势',
                    onPressed: _lockGestures,
                    icon: const Icon(
                      Icons.lock_outline_rounded,
                      color: Colors.white,
                    ),
                  ),
                if (_mini && _gestureLocked)
                  IconButton(
                    key: const Key('player-unlock-button-top'),
                    tooltip: '解锁',
                    onPressed: _unlockGestures,
                    icon: const Icon(
                      Icons.lock_open_rounded,
                      color: Colors.white,
                    ),
                  ),
                if (_isDesktop)
                  IconButton(
                    tooltip: _alwaysOnTop ? '取消窗口置顶' : '窗口置顶（仅本次播放）',
                    onPressed: _toggleAlwaysOnTop,
                    icon: Icon(
                      _alwaysOnTop
                          ? Icons.push_pin_rounded
                          : Icons.push_pin_outlined,
                      color: Colors.white,
                    ),
                  ),
                if (_isDesktop)
                  IconButton(
                    tooltip: _mini ? '回归正常窗口' : '小窗播放（始终置顶）',
                    onPressed: _toggleMini,
                    icon: _mini
                        ? const Icon(
                            Icons.open_in_full_rounded,
                            color: Colors.white,
                          )
                        : const Icon(
                            Icons.picture_in_picture_alt_outlined,
                            color: Colors.white,
                          ),
                  ),
                if (!mini &&
                    !kMisaTv &&
                    defaultTargetPlatform == TargetPlatform.android)
                  IconButton(
                    tooltip: _sleepTimer.active
                        ? '睡眠定时：${sleepTimerBadge(_sleepTimer.state, DateTime.now().millisecondsSinceEpoch)}'
                        : '睡眠定时',
                    onPressed: _openSleepTimer,
                    icon: Icon(
                      _sleepTimer.active
                          ? Icons.bedtime_rounded
                          : Icons.bedtime_outlined,
                      color: _sleepTimer.active
                          ? Theme.of(context).colorScheme.primary
                          : Colors.white,
                    ),
                  ),
                // 播放列表/选集已移到「更多」与底栏，避免顶栏重复入口。
                // 最小化到任务栏：只在桌面窗口有意义（移动端没有窗口，
                // 全屏时缩下去会让人以为播放器崩了）。
                if (!mini &&
                    _isDesktop &&
                    hasCustomWindowChrome &&
                    !_fullscreen)
                  IconButton(
                    tooltip: '最小化',
                    onPressed: () => unawaited(minimizeAppWindow()),
                    icon: const Icon(Icons.remove_rounded, color: Colors.white),
                  ),
                if (!mini && _isDesktop && hasCustomWindowChrome)
                  IconButton(
                    tooltip: '退出软件',
                    onPressed: closeAppWindow,
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                  ),
              ],
            ),
            enabled: !_fullscreen && !_app.playerSettings.immersiveMode,
          ),
        ),
      ),
    );
  }

  /// 直播时替代进度条的一行：红点 + 直播 + 实时。
  Widget _liveHeadline() {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(
              color: Colors.redAccent,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          const Text(
            '直播',
            style: TextStyle(
              color: Colors.white70,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          Text(
            '实时',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.38),
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }

  /// 进度条悬停提示：指针处一条细竖线 + 上方的时间气泡。
  ///
  /// 桌面端没有遥控器，用户指着某一处得知道那是第几秒，才好决定要不要点。
  /// 位置按轨道内缩（[_progressInset]）换算，和 Slider 的可见轨道对齐；
  /// 气泡宽度固定并夹在轨道范围内，贴边时不会溢出屏幕。
  List<Widget> _progressHoverOverlay(
    double hoverX,
    double width, {
    bool showTimeBubble = true,
  }) {
    if (width <= 0 || _duration.inMilliseconds <= 0) return const [];
    final x = hoverX.clamp(0.0, width);
    final bubbleWidth = width.clamp(0.0, 90.0);
    final left = (x - bubbleWidth / 2).clamp(
      0.0,
      (width - bubbleWidth).clamp(0.0, double.infinity),
    );
    return [
      // 指示线只画在轨道带内：不穿过预览时间文字、底栏按钮与操作行。
      Positioned(
        key: const ValueKey('player-progress-hover-line'),
        left: (x - 1).clamp(0.0, (width - 2).clamp(0.0, double.infinity)),
        width: 2,
        top: 88,
        height: 16,
        child: IgnorePointer(
          child: ColoredBox(color: Colors.white.withValues(alpha: 0.55)),
        ),
      ),
      if (showTimeBubble)
        Positioned(
          left: left,
          width: bubbleWidth,
          bottom: 96 + TimelinePreviewLayer.trackClearance,
          child: IgnorePointer(
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.82),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: Text(
                    _fmt(_progressHoverTime(x, width)),
                    key: const ValueKey('player-hover-time-bubble'),
                    maxLines: 1,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
              ),
            ),
          ),
        ),
    ];
  }

  /// 小窗底栏只保留暂停和下一集，避免 480×292 里塞满按钮。
  Widget _miniBottomBar(BuildContext context) {
    final canNext = !_live && _index + 1 < _episodes.length;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        padding: EdgeInsets.fromLTRB(
          14,
          24,
          14,
          MediaQuery.paddingOf(context).bottom + 10,
        ),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Color(0xDD000000), Colors.transparent],
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              tooltip: _playing ? '暂停' : '播放',
              focusNode: _chromeEntry,
              onPressed: _togglePlay,
              iconSize: 34,
              icon: Icon(
                _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 36),
            IconButton(
              tooltip: '下一集',
              onPressed: canNext ? () => _switchTo(_index + 1) : null,
              iconSize: 34,
              icon: Icon(
                Icons.skip_next_rounded,
                color: canNext ? Colors.white : Colors.white24,
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _barGutter(double width) => width < 600
      ? 8
      : width < 1000
      ? 16
      : 24;

  Widget _bottomBar(BuildContext context) {
    if (_mini || _live) _disposeTimelinePreviewSource();
    if (_mini) return _miniBottomBar(context);
    final safe = MediaQuery.paddingOf(context);
    final size = MediaQuery.sizeOf(context);
    final gutter = _barGutter(size.width);
    final timeStyle = TextStyle(
      color: Colors.white,
      fontSize: _tvSemantics ? 16 : 13,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      // 与顶栏一致：鼠标停在这条栏上时不自动收起。
      child: MouseRegion(
        onEnter: (_) => _onChromeHover(true),
        onExit: (_) => _onChromeHover(false),
        child: Container(
          padding: EdgeInsets.fromLTRB(
            safe.left + gutter,
            size.height < 400 ? 12 : 24,
            safe.right + gutter,
            safe.bottom + (size.height < 400 ? 4 : 12),
          ),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [
                Color(0xDE000000),
                Color(0x94000000),
                Colors.transparent,
              ],
              stops: [0, 0.62, 1],
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_live)
                _liveHeadline()
              else
                ListenableBuilder(
                  listenable: _timelineTick,
                  builder: (context, _) => _timelineRow(context, timeStyle),
                ),
              LayoutBuilder(builder: _transportControls),
            ],
          ),
        ),
      ),
    );
  }

  // 进度更新不再同时构建选集、清晰度、语言和播放控制按钮。
  Widget _timelineRow(BuildContext context, TextStyle timeStyle) {
    final total = _duration.inMilliseconds <= 0 ? 1 : _duration.inMilliseconds;
    final shownPosition = _progressDragPreview ?? _position;
    final value = shownPosition.inMilliseconds.clamp(0, total).toDouble();
    return RepaintBoundary(
      child: Row(
        children: [
          Text(
            _fmt(shownPosition),
            key: const ValueKey('player-position-label'),
            style: timeStyle,
          ),
          Expanded(
            // 进度条右键一次点选即生效：开头 5 分钟内取片头、结尾 5 分钟内取片尾；
            // 右键双击则清除本资源的记录。
            child: LayoutBuilder(
              builder: (_, constraints) {
                final previewEnabled =
                    _assistantPrefs.timelinePreview &&
                    !_gestureLocked &&
                    _duration > Duration.zero &&
                    !_live &&
                    !_mini;
                final previewKey = _timelineSessionKeyNow;
                _syncTimelinePreviewSource(
                  sessionKey: previewKey,
                  duration: _duration,
                  localVideoPath: _localVideoPathForTimelinePreview(),
                  enabled: previewEnabled,
                  lowMemory: _timelineLowMemory,
                );
                Duration? previewTarget;
                if (previewEnabled && constraints.maxWidth > 0) {
                  final rawTarget =
                      _progressDragPreview ??
                      _seekDragTarget ??
                      (_progressHoverX == null
                          ? null
                          : _progressHoverTime(
                              _progressHoverX!,
                              constraints.maxWidth,
                            ));
                  if (rawTarget != null) {
                    final ms = rawTarget.inMilliseconds.clamp(
                      0,
                      _duration.inMilliseconds,
                    );
                    previewTarget = Duration(milliseconds: ms);
                  }
                }
                final previewMarks = previewEnabled
                    ? _timelineMarksFor(_duration)
                    : const <TimelineMark>[];
                // 时间轴预览层需要垂直居中于足够高的轨道区域：
                // 轨道条保持 48 逻辑像素视觉高度，层区域上下各借 72 像素
                // （192 高），轨道中心上方 96 像素可用，spaceAbove=90 安全。
                const double previewSpaceAbove = 90;
                TimelinePreviewHooks.debugOnBuild?.call(
                  sessionKey: previewKey,
                  duration: _duration,
                  target: previewTarget,
                  marks: previewMarks,
                  lowMemory: _timelineLowMemory,
                );
                return Listener(
                  onPointerDown: (event) {
                    if (event.kind != PointerDeviceKind.mouse) return;
                    if ((event.buttons & kSecondaryMouseButton) != 0) {
                      _onProgressSecondaryDown(
                        width: constraints.maxWidth,
                        dx: event.localPosition.dx,
                      );
                      return;
                    }
                    // 左键按下（拖动 / 跳转）就放弃还没执行的右键取点。
                    _cancelPendingSkipPick();
                  },
                  child: Focus(
                    focusNode: _progressFocus,
                    onKeyEvent: _onProgressKey,
                    child: MouseRegion(
                      // 悬停时间提示：指针指到哪一段，就显示那一段的时间。
                      onHover: (event) {
                        if (event.kind != PointerDeviceKind.mouse) {
                          return;
                        }
                        _updateProgressHover(event.localPosition.dx);
                      },
                      onExit: (_) => _updateProgressHover(null),
                      child: SizedBox(
                        height: 48,
                        child: OverflowBox(
                          minHeight: 192,
                          maxHeight: 192,
                          alignment: Alignment.center,
                          child: Stack(
                            // 提示要画在轨道上方，不能被 Stack 裁掉。
                            clipBehavior: Clip.none,
                            alignment: Alignment.center,
                            children: [
                              // 已缓冲区间：画在轨道下方，位置与 Slider 可见轨道对齐
                              // （两端各内缩 overlay 半径 12）。
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: CustomPaint(
                                    painter: _BufferedBarPainter(
                                      played: total <= 0
                                          ? 0
                                          : (value / total).clamp(0.0, 1.0),
                                      buffered: total <= 0
                                          ? 0
                                          : (_bufferedEndMs() / total).clamp(
                                              0.0,
                                              1.0,
                                            ),
                                      inset: 12,
                                      thickness: _progressFocused ? 8 : 6,
                                    ),
                                  ),
                                ),
                              ),
                              SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  // 遥控器聚焦时加粗轨道，焦点落在进度条上要一眼可见。
                                  trackHeight: _progressFocused
                                      ? 8
                                      : _tvSemantics
                                      ? 6
                                      : 4,
                                  thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 6,
                                  ),
                                  overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 12,
                                  ),
                                  activeTrackColor:
                                      _progressFocused || !_tvSemantics
                                      ? Theme.of(context).colorScheme.primary
                                      : Colors.white,
                                  inactiveTrackColor: Colors.white24,
                                  thumbColor: Colors.white,
                                ),
                                child: Listener(
                                  onPointerDown: (_) {
                                    _progressDragCancelled = false;
                                  },
                                  onPointerCancel: (_) {
                                    _progressDragCancelled = true;
                                    if (_progressDragPreview == null) {
                                      return;
                                    }
                                    setState(() => _progressDragPreview = null);
                                  },
                                  child: Slider(
                                    focusNode: _sliderFocus,
                                    value: value,
                                    max: total.toDouble(),
                                    onChangeStart: (v) {
                                      _progressDragCancelled = false;
                                      _progressDragGen++;
                                      _progressDragOpenSeq = _openSeq;
                                      _progressDragController = _controller;
                                      setState(
                                        () => _progressDragPreview = Duration(
                                          milliseconds: v.round(),
                                        ),
                                      );
                                    },
                                    onChanged: (v) => setState(
                                      () => _progressDragPreview = Duration(
                                        milliseconds: v.round(),
                                      ),
                                    ),
                                    onChangeEnd: (v) {
                                      final target = Duration(
                                        milliseconds: v.round(),
                                      );
                                      // 键盘/无障碍可能只触发 onChangeEnd（没有
                                      // onChangeStart）：此时按当前打开会话绑定。
                                      final hasDragStart =
                                          _progressDragOpenSeq > 0;
                                      final dragGen = _progressDragGen;
                                      final dragOpenSeq = hasDragStart
                                          ? _progressDragOpenSeq
                                          : _openSeq;
                                      final dragController = hasDragStart
                                          ? _progressDragController
                                          : _controller;
                                      setState(
                                        () => _progressDragPreview = null,
                                      );
                                      // Slider 在指针取消时同样调用
                                      // onChangeEnd；等本次指针事件分发完
                                      // 再判断是否真正提交，取消不 seek。
                                      WidgetsBinding.instance
                                          .addPostFrameCallback((_) {
                                            if (!mounted) return;
                                            if (_progressDragCancelled) {
                                              _progressDragCancelled = false;
                                              return;
                                            }
                                            // 帧末前切集/换源/重新拖动：旧定位作废。
                                            if (dragGen != _progressDragGen ||
                                                dragOpenSeq != _openSeq ||
                                                !identical(
                                                  dragController,
                                                  _controller,
                                                )) {
                                              return;
                                            }
                                            _seekTo(target);
                                          });
                                    },
                                  ),
                                ),
                              ),
                              if (previewEnabled)
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: TimelinePreviewLayer(
                                      key: const ValueKey(
                                        'player-timeline-preview-layer',
                                      ),
                                      sessionKey: previewKey,
                                      duration: _duration,
                                      target: previewTarget,
                                      trackInset: _progressInset,
                                      spaceAbove: previewSpaceAbove,
                                      marks: previewMarks,
                                      source: _timelineSource,
                                      lowMemory: _timelineLowMemory,
                                      onStats: TimelinePreviewHooks.onStats,
                                    ),
                                  ),
                                ),
                              // 指示线只占轨道带，画在预览层之上仍然
                              // 不会穿过上方时间文字与下方按钮。
                              if (_progressHoverX != null)
                                ..._progressHoverOverlay(
                                  _progressHoverX!,
                                  constraints.maxWidth,
                                  showTimeBubble: !previewEnabled,
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          Text(
            _fmt(_duration),
            style: timeStyle.copyWith(color: Colors.white70),
          ),
        ],
      ),
    );
  }

  /// 把播放、声音与内容工具作为两组布局。窄窗整体换行，避免
  /// 右侧仅剩几十像素时让「更多」和全屏键逐个挤到画面中央。
  Widget _transportControls(
    BuildContext context,
    BoxConstraints barConstraints,
  ) {
    final width = barConstraints.maxWidth;
    final compact =
        width < 1000 || MediaQuery.textScalerOf(context).scale(13) > 16;
    final playback = <Widget>[
      if (!_useCenterControls && !_live)
        IconButton(
          tooltip: '上一集',
          onPressed: _index > 0 ? () => _switchTo(_index - 1) : null,
          icon: Icon(
            Icons.skip_previous_rounded,
            color: _index > 0 ? Colors.white : Colors.white24,
          ),
        ),
      if (!_useCenterControls)
        IconButton(
          tooltip: _playing ? '暂停' : '播放',
          focusNode: _chromeEntry,
          onPressed: _togglePlay,
          icon: Icon(
            _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
            color: Colors.white,
          ),
        ),
      if (!_useCenterControls && !_live)
        IconButton(
          tooltip: '下一集',
          onPressed: _index + 1 < _episodes.length
              ? () => _switchTo(_index + 1)
              : null,
          icon: Icon(
            Icons.skip_next_rounded,
            color: _index + 1 < _episodes.length
                ? Colors.white
                : Colors.white24,
          ),
        ),
      for (final id in _chromePrefs.visibleOrder)
        if (id == ChromeActionId.refresh)
          IconButton(
            key: const ValueKey('chrome-action-refresh'),
            tooltip: '刷新（重新取流）',
            onPressed: (_refreshing || _resolving) ? null : _refreshPlayback,
            icon: _refreshing
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                    ),
                  )
                : Icon(
                    Icons.refresh_rounded,
                    color: (_resolving || _index < 0)
                        ? Colors.white24
                        : Colors.white,
                  ),
          )
        else if (id == ChromeActionId.volume)
          IconButton(
            key: const ValueKey('chrome-action-volume'),
            tooltip:
                '音量 ${(_volume * 100).round()}%${kMisaTv ? '' : '（↑/↓ 调节）'}',
            onPressed: _showVolume,
            icon: Icon(_volumeIcon, color: Colors.white),
          ),
    ];
    final shortcuts = <Widget>[
      if (!_live &&
          _isMobile &&
          _chromePrefs.isVisible(ChromeActionId.skip)) ...[
        _barAction(
          icon: Icons.first_page_rounded,
          label: _skipIntro > 0
              ? '片头 ${_fmt(Duration(seconds: _skipIntro))}'
              : '片头',
          active: _skipIntro > 0,
          onTap: _markSkipIntroFromCurrent,
          compact: true,
          onLongPress: _showSkipSettings,
        ),
        _barAction(
          icon: Icons.last_page_rounded,
          label: _skipOutro > 0
              ? '片尾 ${_fmt(Duration(seconds: _skipOutro))}'
              : '片尾',
          active: _skipOutro > 0,
          onTap: _markSkipOutroFromCurrent,
          compact: true,
          onLongPress: _showSkipSettings,
        ),
      ],
    ];
    final tools = <Widget>[
      if (_app.watchParty.active)
        _barAction(
          icon: Icons.sync_rounded,
          label: '同步进度',
          active: true,
          onTap: _requestPartySync,
          compact: compact,
        ),
      // 常用的选集、线路和倍速保留文字，其余工具保留原有入口和悬停提示。
      for (final id in _rowChromeActions(width: barConstraints.maxWidth))
        _buildChromeAction(
          id,
          compact:
              compact ||
              (!_tvSemantics &&
                  id != ChromeActionId.episodes &&
                  id != ChromeActionId.lines &&
                  id != ChromeActionId.quality &&
                  id != ChromeActionId.speed),
        ),
      IconButton(
        key: ValueKey(
          barConstraints.maxWidth < 900
              ? 'narrow-more-button'
              : 'player-more-button',
        ),
        tooltip: '更多',
        onPressed: _showMoreMenu,
        icon: const Icon(Icons.more_horiz_rounded, color: Colors.white),
      ),
      if (_isAndroid && !kMisaTv)
        IconButton(
          tooltip: _portraitFullscreen ? '切换至横屏' : '切换至竖屏',
          onPressed: () {
            unawaited(
              _applyAndroidOrientation(
                portrait: !_portraitFullscreen,
                manual: true,
              ),
            );
          },
          icon: Icon(
            _portraitFullscreen
                ? Icons.stay_current_landscape_rounded
                : Icons.stay_current_portrait_rounded,
            color: Colors.white70,
            size: 20,
          ),
        ),
      if (!_androidImmersive)
        IconButton(
          tooltip: _isAndroid ? (_fullscreen ? '退出全屏' : '全屏') : '全屏（F / Enter）',
          onPressed: _toggleFullscreen,
          icon: Icon(
            _fullscreen
                ? Icons.fullscreen_exit_rounded
                : Icons.fullscreen_rounded,
            color: Colors.white,
          ),
        ),
    ];
    // 手机的片头尾标记与刷新、音量放在同侧，内容选择靠右拇指。
    playback.addAll(shortcuts);
    final spacing = width < 600 ? 0.0 : 4.0;
    final stacked =
        width < (playback.length + tools.length) * (48 + spacing) + 8;
    Widget group(List<Widget> children, WrapAlignment alignment) => Wrap(
      alignment: alignment,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: spacing,
      children: children,
    );
    if (stacked) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          group(playback, WrapAlignment.center),
          group(tools, WrapAlignment.center),
        ],
      );
    }
    return Row(
      children: [
        group(playback, WrapAlignment.start),
        const SizedBox(width: 8),
        Expanded(child: group(tools, WrapAlignment.end)),
      ],
    );
  }

  Widget _roundButton({
    required IconData icon,
    VoidCallback? onTap,
    double size = 52,
    FocusNode? focusNode,
  }) {
    final main = focusNode == _chromeEntry;
    final accent = Theme.of(context).colorScheme.primary;
    final diameter = MediaQuery.sizeOf(context).height < 400
        ? (main ? 56.0 : 48.0)
        : size;
    // 背景、悬停和焦点共用一道圆形抗锯齿边界，避免分别绘制圆边产生毛刺。
    return ClipOval(
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: main ? Colors.white.withValues(alpha: 0.94) : Colors.black45,
        child: InkWell(
          focusNode: focusNode,
          focusColor: accent.withValues(alpha: 0.78),
          hoverColor: main ? Colors.black12 : Colors.white24,
          onTap: onTap,
          child: SizedBox.square(
            dimension: diameter,
            child: Icon(
              icon,
              color: onTap == null
                  ? Colors.white38
                  : main
                  ? Colors.black
                  : Colors.white,
              size: diameter * 0.52,
            ),
          ),
        ),
      ),
    );
  }

  // 设置页和底栏使用同一份顺序。默认布局优先把倍速放在清晰度之后。
  List<ChromeActionId> get _toolOrder {
    final order = _chromePrefs.effectiveOrder;
    if (listEquals(order, kDefaultChromeOrder)) {
      order.remove(ChromeActionId.speed);
      order.insert(
        order.indexOf(ChromeActionId.quality) + 1,
        ChromeActionId.speed,
      );
    }
    return order.where((id) => !id.playbackControl && !id.menuOnly).toList();
  }

  List<ChromeActionId> _rowChromeActions({required double width}) {
    bool show(ChromeActionId id) {
      if (!_chromePrefs.isVisible(id) || !_chromeActionAvailable(id)) {
        return false;
      }
      if (_chromePrefs.pinned.contains(id)) return true;
      if (_tvSemantics &&
          !kMisaTv &&
          (id == ChromeActionId.episodes || id == ChromeActionId.lines)) {
        return false;
      }
      return switch (id) {
        ChromeActionId.episodes ||
        ChromeActionId.quality ||
        ChromeActionId.speed => true,
        ChromeActionId.lines => width >= 760,
        ChromeActionId.danmaku => kMisaTv || width >= 760,
        ChromeActionId.subtitles => kMisaTv || width >= 1120,
        _ => width >= 1120,
      };
    }

    return _toolOrder.where(show).toList();
  }

  Widget _barAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
    bool active = false,
    bool compact = false,
    bool highlight = false,
    FocusNode? focusNode,
    bool autofocus = false,
  }) {
    return _PlayerBarAction(
      tvSemantics: _tvSemantics,
      icon: icon,
      label: label,
      onTap: onTap,
      onLongPress: onLongPress,
      active: active,
      compact: compact,
      highlight: highlight,
      focusNode: focusNode,
      autofocus: autofocus,
    );
  }

  Future<void> _showQuality() async {
    final options = _qualityOptions;
    final current = _currentPlay;
    if (options.length < 2 || current == null) return;
    final seq = _openSeq;
    final index = _index;
    final picked = await showPlayerSheet<PlayResult>(
      context,
      title: '清晰度',
      builder: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final option in options)
              PlayerSheetTile(
                key: ValueKey('quality-${option.qualityLabel}'),
                leading: Icon(
                  option.url == current.url
                      ? Icons.check_circle_rounded
                      : Icons.high_quality_outlined,
                ),
                title: option.qualityLabel,
                subtitle: option.url == current.url ? '当前清晰度' : null,
                onTap: () => Navigator.of(ctx).pop(option),
              ),
          ],
        ),
      ),
    );
    if (!mounted ||
        seq != _openSeq ||
        index != _index ||
        _resolving ||
        picked == null ||
        picked.url == current.url) {
      return;
    }
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    await _openEpisode(
      index: index,
      play: picked,
      startMs: controller.value.position.inMilliseconds,
      stayPaused: !controller.value.isPlaying,
      manualQualityChange: true,
      remainingChoices: [current],
      ignoreQualityPreference: true,
    );
  }

  /// 聚合面板：遥控器菜单键的入口。
  Future<void> _showPlayerMenu() {
    return showPlayerMenuSheet(
      context,
      entries: [
        PlayerMenuEntry(
          icon: Icons.format_list_bulleted_rounded,
          title: '选集',
          subtitle: _episodeName.isEmpty ? '正片' : _episodeName,
          onTap: _showEpisodes,
        ),
        PlayerMenuEntry(
          icon: Icons.swap_horiz_rounded,
          title: '线路',
          subtitle: _flag.isEmpty ? '默认线路' : _flag,
          onTap: _showLines,
        ),
        PlayerMenuEntry(
          icon: Icons.high_quality_outlined,
          title: '清晰度',
          subtitle: _qualityOptions.length > 1
              ? _qualitySummary
              : '$_qualitySummary · 暂无其他清晰度',
          enabled: _qualityOptions.length > 1,
          onTap: _showQuality,
        ),
        PlayerMenuEntry(
          icon: Icons.aspect_ratio_rounded,
          title: '画面比例',
          subtitle: _fit.label,
          onTap: _showFit,
        ),
        PlayerMenuEntry(
          icon: Icons.audiotrack_rounded,
          title: '音轨',
          subtitle: _audioOptions.length > 1
              ? _audioLabelOf(_activeAudio)
              : '当前视频只有一条音轨',
          enabled: _audioOptions.length > 1,
          onTap: _showAudioTracks,
        ),
        PlayerMenuEntry(
          icon: Icons.subtitles_outlined,
          title: '字幕',
          subtitle: _subtitleMuted || _subtitleMode == 'off'
              ? '已关闭'
              : _subtitleStatus.isEmpty
              ? '未载入'
              : _subtitleStatus,
          onTap: _showSubtitlePanel,
        ),
        PlayerMenuEntry(
          icon: Icons.chat_bubble_outline_rounded,
          title: '弹幕',
          subtitle: _danmakuSummary(),
          onTap: _showDanmakuPanel,
        ),
        PlayerMenuEntry(
          icon: Icons.speed_rounded,
          title: '倍速',
          subtitle: '${_rate.toStringAsFixed(_rate % 1 == 0 ? 0 : 2)}x',
          onTap: _showSpeed,
        ),
        PlayerMenuEntry(
          icon: Icons.content_cut_rounded,
          title: '跳过',
          subtitle: _skipSummary(),
          onTap: _showSkipSettings,
        ),
        PlayerMenuEntry(
          icon: Icons.bookmark_outline_rounded,
          title: '视频书签',
          subtitle: _live ? '直播不可用' : '当前时间添加 / 改名 / 跳转 / 删除',
          onTap: _showBookmarks,
        ),
        if (_frameCaptureAvailable)
          PlayerMenuEntry(
            icon: Icons.photo_camera_outlined,
            title: '保存当前画面',
            subtitle: '仅保存当前视频帧（fvp 桌面），不截控件树',
            onTap: _captureCurrentFrame,
          ),
        PlayerMenuEntry(
          icon: Icons.info_outline_rounded,
          title: '暂停时显示简介',
          subtitle: _assistantPrefs.pauseIntro ? '已开启' : '已关闭',
          onTap: _togglePauseIntroPref,
        ),
        PlayerMenuEntry(
          icon: Icons.keyboard_alt_outlined,
          title: '界面与快捷键',
          subtitle: '按钮显隐 / 顺序 / 快捷键 / 恢复默认',
          onTap: _showChromeAndShortcutSettings,
        ),
        PlayerMenuEntry(
          icon: Icons.tune_rounded,
          title: '设置',
          subtitle: '画面比例 / 弹幕 / 外部播放器 / 下载',
          onTap: _showPlaybackSettings,
        ),
      ],
    ).whenComplete(() {
      if (mounted) _showControls();
    });
  }

  /// 聚合面板里的「线路」：单独换线路，不用先进选集再点线路按钮。
  Future<void> _showLines({FocusNode? restoreFocus}) async {
    final flags = <String>[..._detail.flags];
    if (flags.isEmpty) flags.add(_flag);
    await showPlayerSheet<void>(
      context,
      title: '线路',
      rightDrawer: _wideDesktopDrawer,
      restoreFocus: restoreFocus,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              '当前线路：${_flag.isEmpty ? '默认线路' : _flag}',
              key: const ValueKey('lines-current'),
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
          ),
          for (final flag in flags)
            Builder(
              builder: (_) {
                final profile = _matchProfileId;
                final score = SourceQualityScorer.score(
                  siteKey: _site.key,
                  flag: flag,
                  profileId: profile,
                  memberKey: _app.activeMemberKey,
                  recorder: PlayDiagnosisRecorder.instance,
                  prefs: _qualityPrefs,
                  sourceHealthy: _app.searchService.breaker.isAvailable(
                    SearchService.healthKeyOf(_site),
                  ),
                  itemQualityText: '${_detail.name} $_episodeName $flag',
                );
                final blocked = _qualityPrefs.blockedLines.contains(
                  score.lineKey,
                );
                return PlayerSheetTile(
                  leading: Icon(
                    flag == _flag
                        ? Icons.check_circle_rounded
                        : Icons.swap_horiz_rounded,
                    color: flag == _flag
                        ? Theme.of(ctx).colorScheme.primary
                        : null,
                  ),
                  title: flag.isEmpty ? '默认线路' : flag,
                  subtitle: SourceQualityScorer.qualitySummaryText(score),
                  trailing: IconButton(
                    key: ValueKey('line-block-$flag'),
                    tooltip: blocked ? '取消屏蔽该线路' : '屏蔽该线路',
                    icon: Icon(
                      blocked ? Icons.block_rounded : Icons.block_outlined,
                    ),
                    onPressed: () async {
                      await _toggleBlockedLine(score.lineKey);
                      if (ctx.mounted) Navigator.of(ctx).pop();
                    },
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    if (flag == _flag) return;
                    if (blocked) {
                      _toast('该线路已屏蔽，请先取消屏蔽');
                      return;
                    }
                    unawaited(_manualSwitchLine(flag));
                  },
                );
              },
            ),
        ],
      ),
    );
  }

  Future<void> _showEpisodes({FocusNode? restoreFocus}) async {
    String? selectedFlag;
    final lineScroll = ScrollController();
    // 倒序只影响展示顺序，真实下标用 order 映射回去；默认顺序。
    var reversed = false;
    // 用户点过页码后固定；没点过就跟着「当前集所在页」走。
    int? pageOverride;
    final activeKey = GlobalKey();
    var located = false;
    await showPlayerSheet<void>(
      context,
      title: '选集',
      rightDrawer: _wideDesktopDrawer,
      restoreFocus: restoreFocus,
      builder: (ctx) {
        return ListenableBuilder(
          listenable: _episodeSheetRevision,
          builder: (ctx, _) {
            final theme = Theme.of(ctx);
            final flags = <String>[..._detail.flags];
            if (flags.isEmpty) flags.add(_flag);
            final sheetFlag = flags.contains(selectedFlag)
                ? selectedFlag!
                : _flag;
            final episodes = _detail.episodeList(sheetFlag);
            // 当前线路高亮正在播放的集；切到别的线路后按显式同集身份定位，
            // 无法唯一确认时不乱猜高亮（返回 -1）。
            final activeIndex = sheetFlag == _flag
                ? _index
                : (locateSameSiteEpisodeIndex(
                        detail: _detail,
                        sourceFlag: _flag,
                        sourceIndex: _index,
                        targetFlag: sheetFlag,
                        targetEpisodes: episodes,
                        profileId: _matchProfileId.isEmpty
                            ? null
                            : _matchProfileId,
                        siteKey: _site.key,
                      ) ??
                      -1);
            final order = <int>[
              for (var i = 0; i < episodes.length; i++)
                reversed ? episodes.length - 1 - i : i,
            ];
            // 与详情页一致：每页 50 集，长剧不用一次铺几百个按钮。
            const pageSize = 50;
            final pageCount = order.isEmpty
                ? 1
                : (order.length / pageSize).ceil();
            final activePos = activeIndex >= 0 && activeIndex < episodes.length
                ? order.indexOf(activeIndex)
                : 0;
            var page = pageOverride ?? (activePos ~/ pageSize);
            if (page >= pageCount) page = pageCount - 1;
            if (page < 0) page = 0;
            final start = page * pageSize;
            final end = start + pageSize > order.length
                ? order.length
                : start + pageSize;
            final visible = order.sublist(start, end);
            // 打开面板后把当前集滚进可视区（只做一次，切页 / 倒序后不再抢滚动）。
            if (!located) {
              located = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                final target = activeKey.currentContext;
                if (target == null) return;
                unawaited(
                  Scrollable.ensureVisible(
                    target,
                    alignment: 0.5,
                    duration: const Duration(milliseconds: 200),
                  ),
                );
              });
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (flags.length > 1) ...[
                  const SizedBox(height: 4),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text('线路', style: theme.textTheme.bodySmall),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ScrollConfiguration(
                          behavior: const MouseDragScrollBehavior(),
                          child: Scrollbar(
                            controller: lineScroll,
                            thumbVisibility: true,
                            interactive: true,
                            scrollbarOrientation: ScrollbarOrientation.bottom,
                            child: SingleChildScrollView(
                              controller: lineScroll,
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Row(
                                children: [
                                  for (final flag in flags)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: _lineChip(
                                        ctx,
                                        label: flag.isEmpty ? '默认线路' : flag,
                                        selected: flag == sheetFlag,
                                        onTap: () {
                                          if (flag == sheetFlag) return;
                                          selectedFlag = flag;
                                          pageOverride = null;
                                          _episodeSheetRevision.value++;
                                        },
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '${sheetFlag.isEmpty ? '默认线路' : sheetFlag} · '
                            '共 ${episodes.length} 集',
                            style: theme.textTheme.bodySmall,
                          ),
                          Text(
                            '当前：${_episodeName.isEmpty ? '正片' : _episodeName}',
                            key: const ValueKey('episodes-current'),
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    // 右上角顺序切换：几百集的剧不用每次从头往下拖。
                    _lineChip(
                      ctx,
                      label: reversed ? '倒序' : '顺序',
                      selected: reversed,
                      onTap: () {
                        reversed = !reversed;
                        pageOverride = null;
                        _episodeSheetRevision.value++;
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (pageCount > 1) ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var p = 0; p < pageCount; p++)
                        _lineChip(
                          ctx,
                          label:
                              '${p * pageSize + 1}-'
                              '${(p + 1) * pageSize > order.length ? order.length : (p + 1) * pageSize}',
                          selected: p == page,
                          onTap: () {
                            pageOverride = p;
                            _episodeSheetRevision.value++;
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
                Flexible(
                  child: GridView.builder(
                    shrinkWrap: true,
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 132,
                          mainAxisExtent: 56,
                          crossAxisSpacing: 8,
                          mainAxisSpacing: 8,
                        ),
                    itemCount: visible.length,
                    itemBuilder: (_, i) {
                      final index = visible[i];
                      final active = index == activeIndex;
                      return InkWell(
                        key: active ? activeKey : null,
                        borderRadius: BorderRadius.circular(10),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          if (sheetFlag == _flag) {
                            if (index != _index) _switchTo(index);
                          } else {
                            _switchLine(sheetFlag, index);
                          }
                        },
                        child: Container(
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: active
                                ? theme.colorScheme.primary.withValues(
                                    alpha: 0.2,
                                  )
                                : theme.colorScheme.surfaceContainerHighest
                                      .withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: active
                                  ? theme.colorScheme.primary
                                  : Colors.transparent,
                            ),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              HoverMarqueeText(
                                episodes[index].name,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: active
                                      ? FontWeight.w800
                                      : FontWeight.w500,
                                ),
                              ),
                              Builder(
                                builder: (_) {
                                  final status = _episodeWatchStatus(
                                    _detail,
                                    episodes[index],
                                    index,
                                  );
                                  return Text(
                                    _episodeWatchLabel(status),
                                    key: ValueKey('episode-status-$index'),
                                    style: TextStyle(
                                      fontSize: 10,
                                      color:
                                          status == EpisodeWatchStatus.watched
                                          ? theme.colorScheme.primary
                                          : theme.colorScheme.onSurfaceVariant,
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    );
    lineScroll.dispose();
  }

  /// 选集面板上方的线路按钮。
  Widget _lineChip(
    BuildContext ctx, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(ctx);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? theme.colorScheme.primary.withValues(alpha: 0.18)
              : theme.colorScheme.surfaceContainerHighest.withValues(
                  alpha: 0.45,
                ),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? theme.colorScheme.primary : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

/// 底栏的「图标 + 文字」动作：支持长按，遥控器聚焦时画令牌焦点环。
///
/// [compact] 为真时只画图标：窄窗口 / 分屏下把横向空间让出来，
/// 否则这一排固定宽度按钮会把窗口最小宽度顶到 900+，用户就没法分屏。
/// 悬停仍有 tooltip（多数由调用方的 Tooltip 包裹），功能不丢。
class _PlayerBarAction extends StatefulWidget {
  const _PlayerBarAction({
    required this.tvSemantics,
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.active = false,
    this.compact = false,
    this.highlight = false,
    this.focusNode,
    this.autofocus = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool active;
  final bool compact;
  final bool tvSemantics;

  /// 长按加速期间高亮当前的倍速数字（控制栏已显示时不弹额外小标）。
  final bool highlight;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  State<_PlayerBarAction> createState() => _PlayerBarActionState();
}

class _PlayerBarActionState extends State<_PlayerBarAction> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final color = widget.active
        ? Colors.white
        : Colors.white.withValues(alpha: 0.9);
    final accent = Theme.of(context).colorScheme.primary;
    // 普通模式（安卓 / Windows 常规播放器）没有遥控器：焦点环只会碍眼，
    // 只在遥控器语义（TV 版 / 沉浸模式）下画。
    final ring = _focused && widget.tvSemantics;
    final radius = BorderRadius.circular(8);
    return Tooltip(
      message: widget.label,
      triggerMode: widget.onLongPress == null
          ? null
          : TooltipTriggerMode.manual,
      child: AnimatedContainer(
        duration: ImmersiveTokens.focusDuration,
        curve: ImmersiveTokens.focusCurve,
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        decoration: BoxDecoration(
          color: widget.highlight || widget.active
              ? accent.withValues(alpha: 0.28)
              : _focused
              ? Colors.white24
              : Colors.transparent,
          borderRadius: radius,
          border: Border.all(
            color: ring
                ? ImmersiveTokens.focusRing(accent)
                : Colors.transparent,
            width: ImmersiveTokens.ringWidth,
          ),
          boxShadow: ring ? ImmersiveTokens.focusShadow(accent) : null,
        ),
        child: InkWell(
          focusNode: widget.focusNode,
          autofocus: widget.autofocus,
          onFocusChange: (value) {
            if (mounted) setState(() => _focused = value);
          },
          borderRadius: radius,
          hoverColor: Colors.white12,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: widget.compact ? 4 : 8,
              vertical: 8,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  widget.icon,
                  color: color,
                  size: widget.tvSemantics ? 24 : 21,
                ),
                if (!widget.compact) ...[
                  const SizedBox(width: 4),
                  Text(
                    widget.label,
                    style: TextStyle(
                      color: color,
                      fontSize: widget.tvSemantics ? 16 : 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CrossSourceChoice {
  const _CrossSourceChoice({
    required this.site,
    required this.detail,
    required this.flag,
    required this.episodeIndex,
    required this.episodeName,
    required this.workName,
    required this.year,
    required this.type,
    required this.message,
    required this.suggestedStartMs,
    required this.fromStartOnly,
    required this.requiresRuntimeCheck,
    required this.qualityText,
    this.item,
  });

  final SourceBean site;
  final VodDetail detail;
  final String flag;
  final int episodeIndex;
  final String episodeName;
  final String workName;
  final String year;
  final String type;
  final String message;
  final int? suggestedStartMs;
  final bool fromStartOnly;
  final bool requiresRuntimeCheck;
  final String qualityText;
  final VodItem? item;
}

class _ContinuationOrigin {
  const _ContinuationOrigin({
    required this.detail,
    required this.site,
    required this.flag,
    required this.index,
    required this.positionMs,
    required this.durationMs,
    required this.episodeName,
    required this.memberKey,
    required this.profileId,
    required this.subscriptionKey,
    required this.incognito,
  });

  final VodDetail detail;
  final SourceBean site;
  final String flag;
  final int index;
  final int positionMs;
  final int durationMs;
  final String episodeName;
  final String memberKey;
  final String profileId;
  final String subscriptionKey;
  final bool incognito;
}

class _PlayerStateSnapshot {
  const _PlayerStateSnapshot({
    required this.detail,
    required this.site,
    required this.flag,
    required this.episodes,
    required this.index,
    required this.position,
    required this.duration,
    required this.error,
    required this.resolving,
    required this.buffering,
    required this.playing,
    required this.currentPlay,
    required this.currentPlayIndex,
  });

  final VodDetail detail;
  final SourceBean site;
  final String flag;
  final List<Episode> episodes;
  final int index;
  final Duration position;
  final Duration duration;
  final String error;
  final bool resolving;
  final bool buffering;
  final bool playing;
  final PlayResult? currentPlay;
  final int? currentPlayIndex;
}

/// 不可变的请求/尝试句柄：异步任务捕获它后，旧回调无法读写新的尝试。
class _DiagHandle {
  _DiagHandle(this.requestId, this.token);

  final int requestId;
  final PlayAttemptToken token;

  /// 本尝试是否已冻结起播成功（后续异常按播放中断处理）。
  bool startupSucceeded = false;

  PlayDiagnosisRecorder get _r => PlayDiagnosisRecorder.instance;

  void stageStart(PlayStage stage) =>
      _r.markStageStart(requestId, token, stage);

  void stageEnd(PlayStage stage, {bool failed = false}) =>
      _r.markStageEnd(requestId, token, stage, failed: failed);

  void stageUnknown(PlayStage stage) =>
      _r.markStageUnknown(requestId, token, stage);

  void endAttempt(AttemptOutcome outcome, DiagnoseFailure failure) =>
      _r.endAttempt(requestId, token, outcome, failure: failure);

  void setRelayThroughput(ThroughputAvailability availability) =>
      _r.setRelayThroughput(requestId, token, availability);

  void firstFrameUnavailable() =>
      _r.markFirstFrameUnavailable(requestId, token);

  void freezeStartup() {
    if (startupSucceeded) return;
    startupSucceeded = true;
    _r.endAttempt(requestId, token, AttemptOutcome.success);
    _r.freezeStartup(requestId, success: true);
  }
}

class _AudioOption {
  const _AudioOption({
    required this.index,
    required this.codec,
    required this.channels,
    required this.language,
    required this.title,
  });

  /// 封装内的流索引（传给 fvp `setAudioTracks`）。
  final int index;
  final String codec;
  final int channels;
  final String language;
  final String title;
}

/// 桌面端从 fvp（libmdk）读到的媒体信息，供「详情」悬浮层显示。
class _MediaStats {
  const _MediaStats({
    this.width = 0,
    this.height = 0,
    this.fps = 0,
    this.bitRate = 0,
    this.videoCodec = '',
    this.audioCodec = '',
    this.audioChannels = 0,
    this.format = '',
  });

  final int width;
  final int height;
  final double fps;

  /// 实时码率（bit/s），播放中由 libmdk 更新，用作「实时网速」。
  final int bitRate;
  final String videoCodec;
  final String audioCodec;
  final int audioChannels;
  final String format;
}

/// 进度条上的「已缓冲」条：从播放位置画到缓冲区末尾。
///
/// 与 Slider 的可见轨道对齐：轨道两端各内缩 overlay 半径（这里 12），
/// 否则缓冲条会比轨道宽出一截，看起来像错位。
class _BufferedBarPainter extends CustomPainter {
  const _BufferedBarPainter({
    required this.played,
    required this.buffered,
    required this.inset,
    this.thickness = 3,
  });

  /// 已播放比例（0–1）。
  final double played;

  /// 已缓冲比例（0–1）。
  final double buffered;

  /// 轨道两端的缩进（= SliderTheme.overlayShape 的半径）。
  final double inset;

  /// 缓冲条粗细：与 Slider 轨道保持一致，否则加粗轨道后缓冲条会被盖住。
  final double thickness;

  @override
  void paint(Canvas canvas, Size size) {
    final track = size.width - inset * 2;
    if (track <= 0 || buffered <= played) return;
    final left = inset + track * played;
    final right = inset + track * buffered;
    final centerY = size.height / 2;
    final half = thickness / 2;
    final rect = Rect.fromLTRB(left, centerY - half, right, centerY + half);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(2)),
      Paint()..color = Colors.white.withValues(alpha: 0.45),
    );
  }

  @override
  bool shouldRepaint(covariant _BufferedBarPainter oldDelegate) =>
      oldDelegate.played != played ||
      oldDelegate.buffered != buffered ||
      oldDelegate.inset != inset ||
      oldDelegate.thickness != thickness;
}
