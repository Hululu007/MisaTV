import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:fvp/fvp.dart';
import 'package:video_player/video_player.dart';

import '../../app.dart';
import '../../core/app_variant.dart';
import '../../core/logging/app_log.dart';
import '../../core/logging/log_redact.dart';
import '../../core/platform/sleep_inhibitor.dart';
import '../../core/platform/window_service.dart';
import '../../core/utils/text_utils.dart';
import '../../services/player/media_info_compat.dart';
import 'player/android_video_release.dart';
import '../../models/live.dart';
import '../../models/site_config.dart';
import '../../models/user_data.dart';
import '../../models/vod.dart';
import '../../services/live/channel_grid.dart';
import '../../services/live/epg.dart';
import '../../services/live/live_ua_policy.dart';
import '../../services/live/tvbus.dart';
import '../../services/live_service.dart';
import '../../services/boss_key/boss_key_service.dart';
import '../../services/live/live_stream.dart';
import '../widgets/web_sniffer.dart';
import '../../services/diagnostics/play_diagnosis.dart';
import '../widgets/play_diagnosis_panel.dart';
import '../widgets/hover_marquee_text.dart';
import '../widgets/player_overlay_settings.dart';
import '../widgets/volume_hud.dart';
import '../widgets/player_key_help.dart';
import '../widgets/volume_sheet.dart';
import 'player/live_player_key_map.dart';
import 'player/player_sheet.dart';

class LivePlayerPage extends StatefulWidget {
  const LivePlayerPage({
    super.key,
    required this.bean,
    required this.channel,
    required this.initialLine,
    this.epg,
    this.groups = const [],
    this.epgEntries = const {},
    this.initialGroup = '',
    this.onExit,
    this.ephemeral = false,
  });

  final LiveBean bean;
  final LiveChannel channel;
  final LiveLine initialLine;
  final EpgEntry? epg;

  /// 当前直播源的全部分组，换台菜单用；为空时不显示换台入口。
  final List<LiveGroup> groups;

  /// 频道节目单（键与 [epgRefOf] 一致），换台后同步顶栏 EPG。
  final Map<String, EpgEntry> epgEntries;

  /// 打开播放器时所在的分组名，换台菜单默认停在这一组。
  final String initialGroup;

  /// 独立窗口模式下退出播放器（关闭子窗口）；为空 = 普通路由返回。
  final Future<void> Function()? onExit;

  /// 临时 / 无痕直播会话：不归档统计样本，也不生成可复制报告。
  final bool ephemeral;

  @override
  State<LivePlayerPage> createState() => _LivePlayerPageState();
}

class _LivePlayerPageState extends State<LivePlayerPage>
    with SingleTickerProviderStateMixin {
  VideoPlayerController? _controller;
  LiveStreamSession? _streamSession;
  bool _allowPlaylistProxy = false;
  Size? _lastVideoSize;
  late final AnimationController _fsAnim;
  late LiveLine _line = widget.initialLine;
  late LiveChannel _channel = widget.channel;
  late String _groupName = widget.initialGroup;
  late EpgEntry? _epg = widget.epg;
  bool _opened = false;
  bool _controls = true;
  bool _playing = false;
  bool _buffering = true;
  bool _fullscreen = false;
  bool _fsToggling = false;
  bool _mini = false;

  /// 是否因「自动横屏」改过系统方向/系统栏；离开时据此恢复。
  bool _landscapeUiApplied = false;
  final _androidDisplay = AndroidVideoDisplay();
  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 沉浸观影下窗口本来就全屏，离开直播播放器时不要退掉外层全屏。
  bool _immersiveMode = false;

  /// 是否按标准 TV 遥控器语义解释按键：OK = 频道面板、菜单键 = 聚合面板、
  /// 上下键 = 换台。普通版保持桌面键盘语义，行为完全不变。
  bool get _tvSemantics => kMisaTv || _immersiveMode;

  /// 播放器根焦点：按键唯一入口 [_onKey] 挂在它上面。
  final FocusNode _rootFocus = FocusNode(debugLabel: 'live-root');

  /// 控制栏哨兵：用 `hasFocus` 判断焦点是否落在顶栏 / 底栏里。
  final FocusNode _chromeFocus = FocusNode(debugLabel: 'live-chrome');

  bool _alwaysOnTop = false;
  bool _pinnedBeforeMini = false;
  bool _sleepHeld = false;
  String _error = '';
  int _openSeq = 0;

  // 02A 播放诊断（直播）：请求/尝试句柄只记录固定枚举与相对耗时。
  int? _liveDiagReqId;
  _LiveDiagHandle? _liveDiag;
  bool _liveDiagInitialized = false;
  bool _liveDiagHadRequest = false;
  bool _liveDiagBufferingActive = false;
  Timer? _hideTimer;

  /// 打开失败时是否已经自动换过线路：每次换台最多自动切一次，避免循环重切。
  bool _autoSwitchTried = false;

  /// 「详情」悬浮层开关与每秒刷新时钟 / 码率 / EPG 进度的计时器。
  bool _detailsVisible = false;
  Timer? _detailsTimer;

  /// 播放器音量（与点播播放器共用同一份偏好）。
  double _volume = 1.0;

  /// 静音前的音量，取消静音时恢复。
  double _lastVolume = 1.0;

  /// 滚轮调音量的落盘防抖：连续滚动时只在停下后写一次播放设置。
  Timer? _volumeWheelTimer;

  /// 快捷键 / 滚轮调音量时短暂显示的音量条。
  bool _volumeHudVisible = false;
  Timer? _volumeHudTimer;

  /// 数字键换台：连续输入的数字会在停手后一次性提交；
  /// 输入期间在画面中央显示「频道 N」。
  String _channelInput = '';
  Timer? _channelInputTimer;

  static final Map<LogicalKeyboardKey, int> _digitKeys = {
    LogicalKeyboardKey.digit0: 0,
    LogicalKeyboardKey.digit1: 1,
    LogicalKeyboardKey.digit2: 2,
    LogicalKeyboardKey.digit3: 3,
    LogicalKeyboardKey.digit4: 4,
    LogicalKeyboardKey.digit5: 5,
    LogicalKeyboardKey.digit6: 6,
    LogicalKeyboardKey.digit7: 7,
    LogicalKeyboardKey.digit8: 8,
    LogicalKeyboardKey.digit9: 9,
    LogicalKeyboardKey.numpad0: 0,
    LogicalKeyboardKey.numpad1: 1,
    LogicalKeyboardKey.numpad2: 2,
    LogicalKeyboardKey.numpad3: 3,
    LogicalKeyboardKey.numpad4: 4,
    LogicalKeyboardKey.numpad5: 5,
    LogicalKeyboardKey.numpad6: 6,
    LogicalKeyboardKey.numpad7: 7,
    LogicalKeyboardKey.numpad8: 8,
    LogicalKeyboardKey.numpad9: 9,
  };

  bool get _isMobile =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  bool get _isDesktop => !kIsWeb && !_isMobile;

  List<LiveLine> get _lines => channelLines(_channel);

  @override
  void initState() {
    super.initState();
    _chromeFocus.addListener(_onChromeFocusChanged);
    _fsAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      value: 1,
    );
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _controls = false);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_opened) return;
    _opened = true;
    if (_isAndroid) _androidDisplay.claim(context);
    final app = AppScope.of(context);
    _line = app.store.preferredLine(widget.bean, _channel, widget.initialLine);
    _immersiveMode = app.playerSettings.immersiveMode;
    // 移动端播放时自动横屏：进入直播播放器即请求横屏并隐藏系统栏（沉浸模式），
    // 避免白色状态栏/导航条盖住播放器按键。
    if (_isMobile && app.playerSettings.autoLandscape) {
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
    }
    BossKeyService.instance.bindPlayer(
      this,
      pause: _pauseForBossKey,
      resume: _resumeFromBossKey,
    );
    _volume = app.playerSettings.volume.clamp(0.0, 1.0).toDouble();
    if (_volume > 0.001) _lastVolume = _volume;
    // 「详情」开关与点播播放器共用，上次开着就继续开。
    _detailsVisible = app.playerSettings.overlayVisible;
    if (_detailsVisible) _startDetailsTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) => _open(_line));
  }

  bool _lineRecorded = false;

  PlayKernel _diagLiveKernel() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return PlayKernel.exoPlayer;
    }
    if (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS) {
      return PlayKernel.fvpLibmdk;
    }
    return PlayKernel.unknown;
  }

  PlayPlatform _diagLivePlatform() {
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

  void _diagBeginLiveRequest() {
    final recorder = PlayDiagnosisRecorder.instance;
    _liveDiagReqId = recorder.beginRequest(
      kind: PlayKind.live,
      platform: _diagLivePlatform(),
      kernel: _diagLiveKernel(),
      startKind: _liveDiagHadRequest ? PlayStartKind.warm : PlayStartKind.cold,
      ephemeral: widget.ephemeral,
      memberKey: AppScope.of(context).activeMemberKey,
    );
    _liveDiagHadRequest = true;
    _liveDiag = null;
    _liveDiagInitialized = false;
    _liveDiagBufferingActive = false;
  }

  _LiveDiagHandle? _diagBeginLiveAttempt(
    int? requestId, {
    required bool switched,
    required LiveLine line,
  }) {
    if (requestId == null) return null;
    // 稳定线路标识：订阅/分组/频道/线路名与线路序号，不含临时签名地址。
    final lineIndex = _lines.indexWhere((l) => l.url == line.url);
    final stableName = line.name.trim().isNotEmpty
        ? line.name.trim()
        : 'idx:$lineIndex';
    // 用当前频道 `_channel` 而不是打开时的 `widget.channel`：换台后请求归属
    // 必须跟随当前频道，否则归档样本会覆盖到原频道统计上。
    final lineIdentity =
        'live|${widget.bean.name}|$_groupName|${_channel.name}|$lineIndex|$stableName';
    final sourceIdentity = 'live|${widget.bean.name}|${_channel.name}';
    final token = PlayDiagnosisRecorder.instance.beginAttempt(
      requestId,
      isRetry: switched,
      isSwitched: switched,
      lineIdentity: lineIdentity,
      sourceIdentity: sourceIdentity,
    );
    final handle = token == null ? null : _LiveDiagHandle(requestId, token);
    _liveDiag = handle;
    _liveDiagInitialized = false;
    _liveDiagBufferingActive = false;
    return handle;
  }

  void _diagLiveFail(
    _LiveDiagHandle? diag,
    AttemptOutcome outcome,
    DiagnoseFailure failure,
  ) {
    diag?.endAttempt(outcome, failure);
  }

  void _diagTrackLiveBuffering(VideoPlayerValue value) {
    final diag = _liveDiag;
    if (diag == null || !_liveDiagInitialized) return;
    final recorder = PlayDiagnosisRecorder.instance;
    final active =
        value.isBuffering &&
        value.isPlaying &&
        _error.isEmpty &&
        !_resolvingLive;
    if (active && !_liveDiagBufferingActive) {
      _liveDiagBufferingActive = true;
      recorder.markBufferingStart(
        diag.requestId,
        userPaused: !value.isPlaying,
        started: true,
      );
    } else if (!active && _liveDiagBufferingActive) {
      _liveDiagBufferingActive = false;
      recorder.markBufferingEnd(diag.requestId);
    }
  }

  void _diagLiveClosePlayback() {
    final diag = _liveDiag;
    if (diag == null) return;
    PlayDiagnosisRecorder.instance.closePlayback(diag.requestId);
    _liveDiagInitialized = false;
    _liveDiagBufferingActive = false;
  }

  bool get _resolvingLive => _controller == null;

  Future<void> _showLiveDiagnosis() async {
    await showPlayDiagnosisSheet(
      context,
      recorder: PlayDiagnosisRecorder.instance,
      memberKey: AppScope.of(context).activeMemberKey,
    );
  }

  void _onPlayerValue() {
    final controller = _controller;
    if (controller == null || !mounted) return;
    final value = controller.value;
    if (!_lineRecorded &&
        !value.hasError &&
        value.isPlaying &&
        !value.isBuffering &&
        value.position > Duration.zero &&
        _lines.length > 1) {
      _lineRecorded = true;
      unawaited(
        AppScope.of(context).store.rememberLine(widget.bean, _channel, _line),
      );
    }
    // TV 直播不显示逐帧进度，避免每次回调都重建 SurfaceView 外层布局。
    if (!kMisaTv ||
        value.hasError ||
        _playing != value.isPlaying ||
        _buffering != value.isBuffering ||
        _lastVideoSize != value.size) {
      setState(() {
        _lastVideoSize = value.size;
        _playing = value.isPlaying;
        _buffering = value.isBuffering;
        if (value.hasError) {
          _error = value.errorDescription ?? '直播播放失败';
          _buffering = false;
          _controls = true;
        }
      });
    }
    _syncSleepInhibitor();
    if (value.hasError) {
      final diag = _liveDiag;
      if (diag != null) {
        if (diag.startupSucceeded) {
          PlayDiagnosisRecorder.instance.notePlaybackFailure(diag.requestId);
        } else {
          PlayDiagnosisRecorder.instance.endRequest(
            diag.requestId,
            outcome: RequestOutcome.failed,
            failure: DiagnoseFailure.playbackError,
          );
        }
        _liveDiagInitialized = false;
        _liveDiagBufferingActive = false;
      }
    } else {
      _diagTrackLiveBuffering(value);
    }
  }

  /// 直播播放中同样阻止系统自动休眠 / 关屏；暂停、出错时恢复默认策略。
  /// 直播是长时间挂着的场景，笔记本息屏会比点播更频繁。
  void _syncSleepInhibitor() {
    final active =
        _error.isEmpty && _controller != null && (_playing || _buffering);
    if (active && !_sleepHeld) {
      _sleepHeld = true;
      SleepInhibitor.acquire();
    } else if (!active && _sleepHeld) {
      _sleepHeld = false;
      SleepInhibitor.release();
    }
  }

  Future<bool> _confirmLiveProxy() async {
    if (_allowPlaylistProxy) return true;
    final allow = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('使用直播单提供的代理？'),
        content: const Text(
          '此直播单的部分线路需要通过第三方 SOCKS5 代理播放。代理可看到访问目标及未加密的直播内容。仅在信任该直播单时允许。本次退出播放器后失效。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('本次允许'),
          ),
        ],
      ),
    );
    return _allowPlaylistProxy = allow == true;
  }

  /// 原生播放器的异常信息是英文且不可操作，转成能直接照做的中文提示。
  String _friendlyError(Object error) {
    if (error is SourceException) return error.message;
    if (error is TimeoutException) return '直播线路连接超时，请换一条线路重试';
    final raw = redactQueryValues(error.toString());
    if (raw.contains('Source error') || raw.contains('VideoError')) {
      return '该线路无法播放：源已失效，或地址格式不被播放器识别。\n'
          '可点「线路」换一条，或检查该直播源的 UA / Referer 设置。';
    }
    return '打开直播失败：$raw';
  }

  /// 当前线路打不开时自动换下一条（每次换台最多一次，避免循环重切）。
  bool _scheduleNextLine(int seq) {
    if (_autoSwitchTried || _lines.length < 2) return false;
    final idx = _lines.indexWhere((l) => l.url == _line.url);
    if (idx < 0) return false;
    final next = _lines[(idx + 1) % _lines.length];
    _autoSwitchTried = true;
    AppLog.i('live', '线路失败自动切换 ${_channel.name} -> ${redactUrl(next.url)}');
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (!mounted || seq != _openSeq) return;
      unawaited(_open(next, autoSwitch: true));
    });
    return true;
  }

  Future<void> _open(LiveLine line, {bool autoSwitch = false}) async {
    if (!mounted || _androidDisplay.closing) return;
    // 频道地址可能带 `@referer=...@user-agent=...` 形式的头（TVBox 常见写法）：
    // 直接丢给 Uri.parse 会得到一个无效地址，播放器只能报 invalid media。
    var cleanUrl = splitUrlHeadersClean(line.url);
    final inline = splitUrlHeaders(line.url);
    final headers = <String, String>{
      ...?_channel.header,
      ...inline,
      // 频道自己的 ua 只在还没有 UA 时补上：订阅 header 里可能已经用小写
      // `user-agent` 写过，两个键并存时发包用哪个取决于遍历顺序。
      if (_channel.ua.isNotEmpty &&
          liveHeaderValue(_channel.header ?? const {}, 'user-agent').isEmpty &&
          liveHeaderValue(inline, 'user-agent').isEmpty)
        'User-Agent': _channel.ua,
      if (_channel.referer.isNotEmpty) 'Referer': _channel.referer,
      if (_channel.origin.isNotEmpty) 'Origin': _channel.origin,
    };
    // 自定义直播 UA（设置 → 直播源）按**实际取流地址**再解一次：直播单地址与
    // 频道流地址常常不在同一个 host（CDN 线路），只信列表阶段的结果会漏。
    // 头名大小写不敏感：订阅里常写小写 `user-agent`，直接读 `User-Agent`
    // 会当成「没有 UA」，再写一个同名不同大小写的键。
    applyLiveStreamUa(headers, cleanUrl);
    AppLog.i(
      'live',
      '打开直播 ${_channel.name} scheme=${Uri.tryParse(cleanUrl)?.scheme} '
          'headers=${headers.keys.join(',')}',
    );
    _lineRecorded = false;
    final seq = ++_openSeq;
    if (!autoSwitch ||
        _liveDiagReqId == null ||
        !PlayDiagnosisRecorder.instance.isRequestOpen(_liveDiagReqId!)) {
      _diagBeginLiveRequest();
    }
    final diagReq = _liveDiagReqId;
    final diag = _diagBeginLiveAttempt(
      diagReq,
      switched: autoSwitch,
      line: line,
    );
    diag?.stageStart(PlayStage.link);
    void cancelStale() {
      diag?.endAttempt(AttemptOutcome.cancelled, DiagnoseFailure.cancelled);
      if (diagReq != null) {
        PlayDiagnosisRecorder.instance.endRequest(
          diagReq,
          outcome: RequestOutcome.cancelled,
          failure: DiagnoseFailure.cancelled,
        );
      }
    }

    setState(() {
      _line = line;
      _error = '';
      _buffering = true;
    });
    _syncSleepInhibitor();
    final old = _controller;
    _controller = null;
    old?.removeListener(_onPlayerValue);
    _retireVideo(old);
    unawaited(_streamSession?.close());
    final session = _streamSession = LiveStreamSession();
    var attemptInitialized = false;
    try {
      // TVBus P2P：频道地址是 tvbus://，交给 Go 引擎换成它自己起的本地 HLS。
      if (cleanUrl.startsWith('tvbus://')) {
        if (!TvBusService.instance.supported) {
          throw SourceException('TVBus 需要 ARM64 安卓设备和匹配的引擎，当前设备可改用 HTTP 线路');
        }
        final core = widget.bean.core;
        if (core == null || !core.hasEngine) {
          throw SourceException('该直播源没有配置 TVBus 引擎（core.so）');
        }
        cleanUrl = await TvBusService.instance.resolve(
          url: cleanUrl,
          core: core,
          headers: headers,
          baseUrl: widget.bean.url,
        );
        if (seq != _openSeq || !mounted) return;
        AppLog.i('live', 'TVBus 播放地址 ${redactUrl(cleanUrl)}');
      }
      // 蜘蛛直播的频道地址是本机 `/proxy?do=py`：点击时才向蜘蛛取动态地址。
      if (LiveService.isSpiderProxyUrl(cleanUrl)) {
        final app = AppScope.of(context);
        cleanUrl = await app.liveService.resolveProxyPlay(
          widget.bean,
          cleanUrl,
        );
        if (seq != _openSeq || !mounted) return;
        AppLog.i('live', '蜘蛛直播取址 ${redactUrl(cleanUrl)}');
      }
      final prepared = await session.prepare(
        cleanUrl,
        headers: headers,
        sniff: (page) => sniffWebMedia(
          context,
          page,
          click: _channel.click,
          headers: headers,
        ),
        allowProxy: (_) => _confirmLiveProxy(),
        hlsHint:
            _channel.format.toLowerCase().contains('mpegurl') ||
            const {'m3u8', 'hls'}.contains(_channel.format.toLowerCase()),
      );
      if (seq != _openSeq || !mounted) {
        cancelStale();
        return;
      }
      final viaRelay = session.relaying;
      if (diag != null) {
        diag.stageEnd(PlayStage.link);
        if (viaRelay) {
          diag.stageStart(PlayStage.relay);
          diag.stageEnd(PlayStage.relay);
          diag.setRelayThroughput(
            ThroughputAvailability.unattributedSharedCounter,
          );
        } else {
          diag.stageUnknown(PlayStage.relay);
          diag.setRelayThroughput(ThroughputAvailability.directNoRelay);
        }
        diag.stageUnknown(PlayStage.resolve);
      }
      final controller = VideoPlayerController.networkUrl(
        Uri.parse(prepared.url),
        httpHeaders: prepared.headers,
        formatHint: prepared.hls ? VideoFormat.hls : null,
        // 安卓走 SurfaceView（平台视图）：独立显示层，由 SurfaceFlinger 直接
        // 合成，帧率与屏幕刷新同步、不撕裂；纹理模式既掉帧又会撕裂。
        viewType: defaultTargetPlatform == TargetPlatform.android
            ? VideoViewType.platformView
            : VideoViewType.textureView,
      );
      _controller = controller;
      controller.addListener(_onPlayerValue);
      diag?.stageStart(PlayStage.init);
      await controller.initialize().timeout(
        Duration(seconds: widget.bean.timeout.clamp(5, 30)),
      );
      if (seq != _openSeq || !mounted) {
        cancelStale();
        return;
      }
      diag?.stageEnd(PlayStage.init);
      diag?.firstFrameUnavailable();
      attemptInitialized = true;
      await controller.setVolume(_volume);
      await controller.play();
      if (seq != _openSeq || !mounted) {
        cancelStale();
        return;
      }
      final wasCurrent = identical(diag, _liveDiag);
      diag?.freezeStartup();
      if (wasCurrent) _liveDiagInitialized = true;
      setState(() {
        _buffering = false;
        _playing = controller.value.isPlaying;
      });
      _syncSleepInhibitor();
      _showControls();
    } catch (e) {
      if (seq != _openSeq || !mounted) {
        cancelStale();
        return;
      }
      unawaited(session.close());
      _streamSession = null;
      AppLog.e(
        'live',
        '打开直播失败 ${_channel.name} scheme=${Uri.tryParse(cleanUrl)?.scheme}',
        e,
      );
      final failure = e is TimeoutException
          ? DiagnoseFailure.initTimeout
          : PlayDiagnosisRecorder.classifyFailure(
              kind: '$e'.contains('Source error') || '$e'.contains('VideoError')
                  ? 'format'
                  : 'init',
              message: '$e',
            );
      if (diag != null && diag.startupSucceeded) {
        PlayDiagnosisRecorder.instance.notePlaybackFailure(diag.requestId);
      } else {
        if (!attemptInitialized) {
          diag?.stageEnd(PlayStage.init, failed: true);
        }
        _diagLiveFail(diag, AttemptOutcome.failed, failure);
      }
      final controller = _controller;
      _controller = null;
      controller?.removeListener(_onPlayerValue);
      _retireVideo(controller);
      final switching = _scheduleNextLine(seq);
      if (!switching && diagReq != null) {
        PlayDiagnosisRecorder.instance.endRequest(
          diagReq,
          outcome: RequestOutcome.failed,
          failure: failure,
        );
      }
      _liveDiagInitialized = false;
      _liveDiagBufferingActive = false;
      setState(() {
        _buffering = false;
        _controls = true;
        _error = switching ? '当前线路无法播放，正在自动切换下一条线路…' : _friendlyError(e);
      });
      _syncSleepInhibitor();
    }
  }

  void _togglePlay() {
    final controller = _controller;
    if (controller == null) return;
    if (controller.value.isPlaying) {
      controller.pause();
    } else {
      controller.play();
    }
    _syncSleepInhibitor();
    _showControls();
  }

  /// 老板键：暂停直播；返回是否真的从播放中暂停。
  bool _pauseForBossKey() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return false;
    if (!controller.value.isPlaying) return false;
    controller.pause();
    _syncSleepInhibitor();
    return true;
  }

  /// 老板键恢复：按下前正在播才继续。
  void _resumeFromBossKey() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (!controller.value.isPlaying) controller.play();
    _syncSleepInhibitor();
  }

  IconData get _volumeIcon {
    if (_volume <= 0.001) return Icons.volume_off_rounded;
    if (_volume < 0.5) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  Future<void> _setVolume(double value, {bool persist = false}) async {
    final volume = value.clamp(0.0, 1.0).toDouble();
    if (_volume > 0.001) _lastVolume = _volume;
    if (mounted) setState(() => _volume = volume);
    await _controller?.setVolume(volume);
    if (!persist || !mounted) return;
    final app = AppScope.of(context);
    await app.setPlayerSettings(app.playerSettings.copyWith(volume: volume));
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

  Future<void> _showVolume() async {
    _showControls();
    await showVolumeSheet(
      context: context,
      volume: _volume,
      onChanged: (v) => _setVolume(v),
      onCommit: (v) => _setVolume(v, persist: true),
      onToggleMute: _toggleMute,
    );
    _showControls();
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

  void _showControls() {
    if (!mounted) return;
    setState(() => _controls = true);
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _playing) {
        setState(() => _controls = false);
        _releaseChromeFocus();
      }
    });
  }

  /// 鼠标移动的处理：开了「鼠标移动唤出控制栏」时移动即唤出并重置倒计时。
  ///
  /// 关掉时什么都不做——直播播放器没有光标隐藏逻辑，控制栏只能单击切换。
  void _onPointerMove() {
    if (!mounted) return;
    if (!AppScope.of(context).playerSettings.chromeOnMouseMove) return;
    _showControls();
  }

  bool get _mdkEnabled =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  /// 详情开关与点播播放器共用 `overlayVisible`，指标和字号各自独立。
  void _toggleDetails() {
    setState(() => _detailsVisible = !_detailsVisible);
    _startDetailsTimer();
    if (_detailsVisible) _showControls();
    final app = AppScope.of(context);
    unawaited(
      app.setPlayerSettings(
        app.playerSettings.copyWith(overlayVisible: _detailsVisible),
      ),
    );
  }

  void _startDetailsTimer() {
    _detailsTimer?.cancel();
    _detailsTimer = null;
    if (!_detailsVisible) return;
    _detailsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _showDetailsSettings() async {
    final app = AppScope.of(context);
    final result = await showPlayerOverlaySettings(
      context: context,
      title: '直播详情显示',
      metrics: kLivePlayerOverlayMetrics,
      defaultMetrics: kDefaultLivePlayerOverlayMetrics,
      selectedMetrics: app.playerSettings.liveOverlayMetrics,
      fontSize: app.playerSettings.overlayFontSize,
    );
    if (result == null) return;
    await app.setPlayerSettings(
      app.playerSettings.copyWith(
        liveOverlayMetrics: result.metrics,
        overlayFontSize: result.fontSize,
      ),
    );
    if (mounted) setState(() {});
  }

  Widget _detailsOverlay(BuildContext context) {
    final settings = AppScope.of(context).playerSettings;
    final fontSize = settings.overlayFontSize.clamp(10.0, 28.0).toDouble();
    final enabled = settings.liveOverlayMetrics.toSet();
    final media = _readMediaStats();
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
      // 直播顶栏比点播多一行 EPG，控制栏显示时详情层再往下让一点。
      MediaQuery.paddingOf(context).top + (_controls ? 104 : 16),
      18,
      MediaQuery.paddingOf(context).bottom + (_controls ? 96 : 16),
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
    _LiveMediaStats? media,
  ) {
    final lines = <Widget>[];
    for (final metric in kLivePlayerOverlayMetrics) {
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

  String? _metricText(String id, _LiveMediaStats? media) {
    final value = _controller?.value;
    switch (id) {
      case 'title':
        return _channel.name;
      case 'group':
        final group = _groupName.isEmpty ? _groupOf(_channel) : _groupName;
        return group.isEmpty ? null : group;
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
        return widget.bean.displayName;
      case 'line':
        return _line.name.isEmpty ? null : _line.name;
      case 'clock':
        final now = DateTime.now();
        final h = now.hour.toString().padLeft(2, '0');
        final m = now.minute.toString().padLeft(2, '0');
        final s = now.second.toString().padLeft(2, '0');
        return '$h:$m:$s';
      case 'status':
        if (_error.isNotEmpty) return '出错';
        if (_buffering) return '缓冲中';
        return _playing ? '直播中' : '已暂停';
      case 'epg':
        final current = _epg?.current;
        return current == null ? null : '${current.range} ${current.title}';
      case 'epg_next':
        final next = _epg?.next;
        return next == null ? null : '下一档 ${next.start} ${next.title}';
      case 'epg_progress':
        final current = _epg?.current;
        if (current == null) return null;
        final total = current.endTime - current.startTime;
        if (total <= 0) return null;
        final passed =
            DateTime.now().millisecondsSinceEpoch - current.startTime;
        final percent = (passed / total * 100).clamp(0, 100).round();
        return '节目 $percent%';
      case 'net':
        final bits = media?.bitRate ?? 0;
        if (bits <= 0) return null;
        return bits >= 1000000
            ? '${(bits / 1000000).toStringAsFixed(1)} Mb/s'
            : '${(bits / 1000).round()} kb/s';
      case 'buffer':
        final ahead = _bufferedAhead(value);
        return ahead == null ? null : '缓冲 ${ahead.toStringAsFixed(1)}s';
      case 'audio':
        final codec = media?.audioCodec ?? '';
        if (codec.isEmpty) return null;
        final channels = media?.audioChannels ?? 0;
        return channels > 0 ? '$codec ${channels}ch' : codec;
      case 'volume':
        return value == null ? null : '音量 ${(value.volume * 100).round()}%';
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

  /// 读 fvp 的 MediaInfo；移动端 / 未启用 fvp 时返回 null。
  _LiveMediaStats? _readMediaStats() {
    if (!_mdkEnabled) return null;
    final controller = _controller;
    if (controller == null) return null;
    try {
      final info = compatMediaInfo(controller.getMediaInfo());
      if (info == null) return null;
      final video = info.video.isNotEmpty ? info.video.first : null;
      final audio = info.audio.isNotEmpty ? info.audio.first : null;
      return _LiveMediaStats(
        width: video?.width ?? 0,
        height: video?.height ?? 0,
        fps: video?.frameRate ?? 0,
        bitRate: info.bitRate,
        videoCodec: video?.codec ?? '',
        audioCodec: audio?.codec ?? '',
        audioChannels: audio?.channels ?? 0,
        format: info.format,
      );
    } catch (_) {
      return null;
    }
  }

  Widget _barAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
    bool active = false,
  }) {
    final color = active ? Colors.white : Colors.white70;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 18),
            const SizedBox(width: 4),
            Text(label, style: TextStyle(color: color, fontSize: 12)),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleFullscreen() async {
    // 小窗是独立的置顶小窗口，不参与全屏切换。
    if (_mini || _fsToggling) return;
    _fsToggling = true;
    final next = !_fullscreen;
    try {
      setState(() {
        _fullscreen = next;
        _fsAnim.value = 0;
      });
      if (!_isMobile) await setWindowFullscreen(next);
    } catch (e, s) {
      AppLog.e('live', '切换全屏失败', e, s);
      if (mounted) _toast('全屏切换未完成，请重试');
    } finally {
      // 与点播播放器一致：原生调用失败也必须完成淡入，不能停在黑场。
      if (mounted) {
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) _fsAnim.forward();
      }
      _fsToggling = false;
    }
  }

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
      _isAndroid &&
      !_tvSemantics &&
      _landscapeUiApplied &&
      widget.onExit == null;

  Future<void> _exitPage() async {
    if (!mounted || _androidDisplay.closing) return;
    _diagLiveClosePlayback();
    final exit = widget.onExit;
    if (exit != null) {
      await exit();
      return;
    }
    if (_phoneFullscreenRoute) {
      final controller = _controller;
      controller?.removeListener(_onPlayerValue);
      setState(() {
        _openSeq++;
        _controller = null;
      });
      _androidDisplay.popAndClose(context, controller);
      return;
    }
    Navigator.of(context).pop();
  }

  void _requestExit() => unawaited(_exitPage());

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// 点击画面：出错时始终显示控制栏（保证返回按钮可用），正常时切换显隐。
  void _handleTap() {
    if (!mounted) return;
    if (_error.isNotEmpty) {
      _showControls();
      return;
    }
    if (_controls) {
      setState(() => _controls = false);
      _releaseChromeFocus();
    } else {
      _showControls();
    }
  }

  /// 直播按键入口：面板优先 → 控制栏焦点优先 → 根焦点。
  ///
  /// 映射抽在 `player/live_player_key_map.dart`，桌面语义逐条复刻旧行为并有单测。
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final layer = playerSheetDepth.value > 0
        ? LiveKeyLayer.panel
        : (_controls && _chromeFocus.hasFocus
              ? LiveKeyLayer.chrome
              : LiveKeyLayer.root);
    final action = liveKeyActionOf(
      event.logicalKey,
      tvSemantics: _tvSemantics,
      layer: layer,
    );
    switch (action) {
      case LiveKeyAction.none:
        return KeyEventResult.ignored;
      case LiveKeyAction.closePanel:
        Navigator.of(context).maybePop();
        return KeyEventResult.handled;
      case LiveKeyAction.digit:
        // 数字键换台逻辑原样保留：连续输入、停手 1.2 秒后提交。
        final digit = _digitKeys[event.logicalKey];
        if (digit == null) return KeyEventResult.ignored;
        _typeChannelDigit(digit);
        return KeyEventResult.handled;
      case LiveKeyAction.openChannels:
        unawaited(_showChannelPicker());
        return KeyEventResult.handled;
      case LiveKeyAction.openMenu:
        unawaited(_showLiveMenu());
        return KeyEventResult.handled;
      case LiveKeyAction.channelUp:
        _stepChannel(-1);
        return KeyEventResult.handled;
      case LiveKeyAction.channelDown:
        _stepChannel(1);
        return KeyEventResult.handled;
      case LiveKeyAction.volumeUp:
        unawaited(_setVolume(_volume + 0.05, persist: true));
        _flashVolumeHud();
        _showControls();
        return KeyEventResult.handled;
      case LiveKeyAction.volumeDown:
        unawaited(_setVolume(_volume - 0.05, persist: true));
        _flashVolumeHud();
        _showControls();
        return KeyEventResult.handled;
      case LiveKeyAction.toggleMute:
        _toggleMute();
        _flashVolumeHud();
        _showControls();
        return KeyEventResult.handled;
      case LiveKeyAction.toggleFullscreen:
        unawaited(_toggleFullscreen());
        return KeyEventResult.handled;
      case LiveKeyAction.back:
        if (_fullscreen) {
          unawaited(_toggleFullscreen());
        } else {
          _requestExit();
        }
        return KeyEventResult.handled;
      case LiveKeyAction.showHelp:
        unawaited(showPlayerKeyHelp(context, live: true, tv: _tvSemantics));
        return KeyEventResult.handled;
      case LiveKeyAction.togglePlay:
        _togglePlay();
        return KeyEventResult.handled;
      case LiveKeyAction.stop:
        _controller?.pause();
        _syncSleepInhibitor();
        _showControls();
        return KeyEventResult.handled;
    }
  }

  /// 遥控器上 / 下：在当前分组里切到上一台 / 下一台（到头不循环）。
  void _stepChannel(int delta) {
    final channels = _channelsOfCurrentGroup();
    if (channels.isEmpty) return;
    final current = channels.indexWhere(
      (c) =>
          c.name == _channel.name &&
          c.urls.join('|') == _channel.urls.join('|'),
    );
    if (current < 0) return;
    final next = current + delta;
    if (next < 0 || next >= channels.length) return;
    _switchChannel(channels[next]);
  }

  /// 焦点进入控制栏时不让它自动收起，离开后重新开始倒计时。
  void _onChromeFocusChanged() {
    if (!mounted) return;
    if (_chromeFocus.hasFocus) {
      _hideTimer?.cancel();
      return;
    }
    _showControls();
  }

  /// 收起控制栏时焦点一并回到根节点，否则方向键会打在看不见的按钮上。
  void _releaseChromeFocus() {
    if (_chromeFocus.hasFocus) _rootFocus.requestFocus();
  }

  /// 数字键换台：连续输入时暂不切换，停手 1.2 秒后按当前分组的频道号定位。
  void _typeChannelDigit(int digit) {
    _channelInputTimer?.cancel();
    final next = '$_channelInput$digit';
    _channelInput = next.length > 3 ? '$digit' : next;
    setState(() {});
    _showControls();
    _channelInputTimer = Timer(
      const Duration(milliseconds: 1200),
      _commitChannelInput,
    );
  }

  void _commitChannelInput() {
    final raw = _channelInput;
    if (!mounted || raw.isEmpty) return;
    final number = int.tryParse(raw) ?? 0;
    final channels = _channelsOfCurrentGroup();
    setState(() => _channelInput = '');
    final channel = number >= 1 && number <= channels.length
        ? channels[number - 1]
        : null;
    if (channel == null) {
      _toast('没有第 $number 个频道');
      return;
    }
    if (channel.name == _channel.name &&
        channel.urls.join('|') == _channel.urls.join('|')) {
      return;
    }
    _switchChannel(channel);
  }

  List<LiveChannel> _channelsOfCurrentGroup() {
    if (widget.groups.isEmpty) return const [];
    final name = _groupName.isEmpty ? _groupOf(_channel) : _groupName;
    for (final group in widget.groups) {
      if (group.group == name) return group.channels;
    }
    return widget.groups.first.channels;
  }

  // 点播启用 FVP 后，直播也会使用同一全局内核。
  void _retireVideo(VideoPlayerController? controller) {
    if (controller == null) return;
    final release = _isAndroid
        ? releaseAndroidVideo(controller)
        : controller.dispose();
    unawaited(
      release.catchError((Object error, StackTrace stack) {
        AppLog.w('live', '释放直播控制器失败', error, stack);
      }),
    );
  }

  @override
  void dispose() {
    unawaited(_streamSession?.close());
    _diagLiveClosePlayback();
    if (_channel.urls.any((url) => url.startsWith('tvbus://'))) {
      unawaited(TvBusService.instance.stop());
    }
    BossKeyService.instance.unbindPlayer(this);
    _hideTimer?.cancel();
    _detailsTimer?.cancel();
    _volumeWheelTimer?.cancel();
    _volumeHudTimer?.cancel();
    _channelInputTimer?.cancel();
    _fsAnim.dispose();
    _chromeFocus.removeListener(_onChromeFocusChanged);
    _rootFocus.dispose();
    _chromeFocus.dispose();
    if (_sleepHeld) {
      _sleepHeld = false;
      SleepInhibitor.releaseAll();
    }
    _controller?.removeListener(_onPlayerValue);
    if (_isAndroid) {
      unawaited(
        _androidDisplay.close(
          _controller,
          restoreBars: _landscapeUiApplied,
          keepLandscape: _tvSemantics,
          restoreOrientation: true,
        ),
      );
    } else {
      _retireVideo(_controller);
    }
    if (_mini) unawaited(exitMiniPlayerWindow());
    // 置顶只在本次播放会话内有效：离开直播播放器时无论如何都复位。
    unawaited(setAppWindowAlwaysOnTop(false));
    if (_isMobile && !_isAndroid) {
      if (_landscapeUiApplied) {
        unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      }
      unawaited(
        SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]),
      );
    }
    if (_fullscreen &&
        !_immersiveMode &&
        (kIsWeb ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.macOS)) {
      setWindowFullscreen(false);
    }
    super.dispose();
  }

  Widget _videoView() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const SizedBox.expand();
    }
    return Center(
      child: AspectRatio(
        aspectRatio: controller.value.aspectRatio <= 0
            ? 16 / 9
            : controller.value.aspectRatio,
        child: VideoPlayer(
          controller,
          key: _isAndroid ? ObjectKey(controller) : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_phoneFullscreenRoute) return _buildPlayer(context);
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _requestExit();
      },
      child: _androidDisplay.closing
          ? const SizedBox.expand()
          : _buildPlayer(context),
    );
  }

  Widget _buildPlayer(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: AnimatedBuilder(
        animation: _fsAnim,
        builder: (context, child) {
          final t = Curves.easeOutCubic.transform(_fsAnim.value);
          final dim = 1 - t;
          // Windows 不缩放视频，避免无边框全屏异常时一直放大；其他平台保留
          // 原有过渡。动画静止时 scale 恒为 1.0，不必再包一层 Transform
          // （安卓 SurfaceView 平台视图被套变换会多一层 mutator）。
          final animating = _fsAnim.value < 1;
          final content =
              defaultTargetPlatform == TargetPlatform.windows || !animating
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
            ],
          );
        },
        child: Listener(
          onPointerSignal: (event) {
            if (event is! PointerScrollEvent) return;
            _onWheelVolume(event.scrollDelta.dy);
          },
          child: Focus(
            focusNode: _rootFocus,
            autofocus: true,
            onKeyEvent: _onKey,
            child: MouseRegion(
              // 开了「鼠标移动唤出控制栏」（默认）时移动即唤出；关掉则与点播播放器
              // 一致，改为单击切换（_handleTap）。移开期间仍由 4 秒计时器自动收缩。
              onHover: (_) => _onPointerMove(),
              child: GestureDetector(
                // 画面为空时（加载中 / 出错）整块区域没有可命中的子组件，
                // 必须用 opaque 才能让点击回到控制栏显隐逻辑。
                behavior: HitTestBehavior.opaque,
                onTap: _handleTap,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _videoView(),
                    if (_buffering)
                      const Center(
                        child: CircularProgressIndicator(color: Colors.white),
                      ),
                    if (_error.isNotEmpty)
                      Center(
                        child: Container(
                          padding: const EdgeInsets.all(20),
                          margin: const EdgeInsets.all(28),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.75),
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.error_outline_rounded,
                                color: Colors.white70,
                                size: 34,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                _error,
                                style: const TextStyle(color: Colors.white70),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 12),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (widget.groups.isNotEmpty) ...[
                                    TextButton(
                                      onPressed: _showChannelPicker,
                                      child: const Text('换台'),
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  TextButton(
                                    key: const Key('live-error-diagnosis'),
                                    onPressed: _showLiveDiagnosis,
                                    child: const Text('本次播放诊断'),
                                  ),
                                  const SizedBox(width: 8),
                                  TextButton(
                                    onPressed: _requestExit,
                                    child: const Text('返回'),
                                  ),
                                  const SizedBox(width: 8),
                                  FilledButton.tonal(
                                    onPressed: () => _open(_line),
                                    child: const Text('重试'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    AnimatedOpacity(
                      opacity: _controls ? 1 : 0,
                      duration: const Duration(milliseconds: 200),
                      child: IgnorePointer(
                        ignoring: !_controls,
                        // 哨兵：只用来判断焦点是否落在控制栏子树里（方向键据此
                        // 交回焦点遍历），自己不参与焦点遍历。
                        child: Focus(
                          focusNode: _chromeFocus,
                          canRequestFocus: false,
                          skipTraversal: true,
                          child: Stack(
                            children: [
                              Positioned(
                                left: 0,
                                right: 0,
                                top: 0,
                                child: Container(
                                  padding: EdgeInsets.fromLTRB(
                                    8,
                                    MediaQuery.paddingOf(context).top + 8,
                                    12,
                                    24,
                                  ),
                                  decoration: const BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [
                                        Color(0xCC000000),
                                        Colors.transparent,
                                      ],
                                    ),
                                  ),
                                  // 直播页没有自绘标题栏，顶栏这一行同时作为窗口拖拽区。
                                  child: windowDragArea(
                                    Row(
                                      children: [
                                        IconButton(
                                          onPressed: _requestExit,
                                          icon: const Icon(
                                            Icons.arrow_back_rounded,
                                            color: Colors.white,
                                          ),
                                        ),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              HoverMarqueeText(
                                                _channel.name,
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              HoverMarqueeText(
                                                '${_line.name} · ${widget.bean.displayName}',
                                                style: const TextStyle(
                                                  color: Colors.white70,
                                                  fontSize: 12,
                                                ),
                                              ),
                                              if (_epg?.current != null)
                                                HoverMarqueeText(
                                                  '正在播 ${_epg!.current!.range} '
                                                  '${_epg!.current!.title}',
                                                  style: const TextStyle(
                                                    color: Colors.white54,
                                                    fontSize: 11,
                                                  ),
                                                ),
                                              if (_epg?.next != null)
                                                HoverMarqueeText(
                                                  '下一档 ${_epg!.next!.start} ${_epg!.next!.title}',
                                                  style: const TextStyle(
                                                    color: Colors.white38,
                                                    fontSize: 11,
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                        if (_isDesktop)
                                          IconButton(
                                            tooltip: _alwaysOnTop
                                                ? '取消窗口置顶'
                                                : '窗口置顶（仅本次播放）',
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
                                            tooltip: _mini
                                                ? '退出小窗'
                                                : '小窗播放（始终置顶）',
                                            onPressed: _toggleMini,
                                            icon: Icon(
                                              _mini
                                                  ? Icons
                                                        .picture_in_picture_alt_rounded
                                                  : Icons
                                                        .picture_in_picture_alt_outlined,
                                              color: Colors.white,
                                            ),
                                          ),
                                        if (_lines.length > 1)
                                          TextButton.icon(
                                            onPressed: _showLines,
                                            icon: const Icon(
                                              Icons.list_rounded,
                                              color: Colors.white,
                                            ),
                                            label: Text(
                                              '${_lines.length} 条线路',
                                              style: const TextStyle(
                                                color: Colors.white,
                                              ),
                                            ),
                                          ),
                                        if (hasCustomWindowChrome)
                                          IconButton(
                                            tooltip: '退出软件',
                                            onPressed: closeAppWindow,
                                            icon: const Icon(
                                              Icons.close_rounded,
                                              color: Colors.white,
                                            ),
                                          ),
                                      ],
                                    ),
                                    enabled: !_fullscreen && !_immersiveMode,
                                  ),
                                ),
                              ),
                              Positioned(
                                left: 0,
                                right: 0,
                                bottom: 0,
                                child: Container(
                                  padding: EdgeInsets.fromLTRB(
                                    14,
                                    30,
                                    14,
                                    MediaQuery.paddingOf(context).bottom + 12,
                                  ),
                                  decoration: const BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.bottomCenter,
                                      end: Alignment.topCenter,
                                      colors: [
                                        Color(0xDD000000),
                                        Colors.transparent,
                                      ],
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      IconButton(
                                        onPressed: _togglePlay,
                                        icon: Icon(
                                          _playing
                                              ? Icons.pause_rounded
                                              : Icons.play_arrow_rounded,
                                          color: Colors.white,
                                        ),
                                      ),
                                      IconButton(
                                        tooltip:
                                            '音量 ${(_volume * 100).round()}%',
                                        onPressed: _showVolume,
                                        icon: Icon(
                                          _volumeIcon,
                                          color: Colors.white,
                                        ),
                                      ),
                                      if (widget.groups.isNotEmpty)
                                        TextButton.icon(
                                          onPressed: _showChannelPicker,
                                          icon: const Icon(
                                            Icons.grid_view_rounded,
                                            color: Colors.white,
                                            size: 19,
                                          ),
                                          label: const Text(
                                            '换台',
                                            style: TextStyle(
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      Expanded(
                                        child: Wrap(
                                          alignment: WrapAlignment.end,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          spacing: 2,
                                          children: [
                                            _barAction(
                                              icon: Icons.analytics_outlined,
                                              label: '详情',
                                              active: _detailsVisible,
                                              onTap: _toggleDetails,
                                              onLongPress: _showDetailsSettings,
                                            ),
                                            _barAction(
                                              icon:
                                                  Icons.monitor_heart_outlined,
                                              label: '诊断',
                                              onTap: _showLiveDiagnosis,
                                            ),
                                            IconButton(
                                              tooltip: '刷新',
                                              onPressed: () => _open(_line),
                                              icon: const Icon(
                                                Icons.refresh_rounded,
                                                color: Colors.white,
                                              ),
                                            ),
                                            IconButton(
                                              tooltip: '全屏（Enter）',
                                              onPressed: _toggleFullscreen,
                                              icon: Icon(
                                                _fullscreen
                                                    ? Icons
                                                          .fullscreen_exit_rounded
                                                    : Icons.fullscreen_rounded,
                                                color: Colors.white,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 100,
                      child: Center(
                        child: VolumeHud(
                          volume: _volume,
                          visible: _volumeHudVisible,
                        ),
                      ),
                    ),
                    if (_channelInput.isNotEmpty)
                      Center(
                        child: IgnorePointer(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 30,
                              vertical: 18,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.68),
                              borderRadius: BorderRadius.circular(18),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Text(
                                  '切换频道',
                                  style: TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  _channelInput,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 44,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    if (_detailsVisible) _detailsOverlay(context),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _groupOf(LiveChannel channel) {
    for (final group in widget.groups) {
      for (final item in group.channels) {
        if (item.name == channel.name &&
            item.urls.join('|') == channel.urls.join('|')) {
          return group.group;
        }
      }
    }
    return widget.groups.isEmpty ? '' : widget.groups.first.group;
  }

  Future<void> _showChannelPicker() async {
    if (widget.groups.isEmpty) return;
    final picked = await showPlayerSheet<({LiveChannel channel, String group})>(
      context,
      title: '换台',
      builder: (ctx) => _ChannelPickerSheet(
        groups: widget.groups,
        current: _channel,
        initialGroup: _groupName.isEmpty ? _groupOf(_channel) : _groupName,
      ),
    );
    if (picked == null || !mounted) return;
    _groupName = picked.group;
    final same =
        picked.channel.name == _channel.name &&
        picked.channel.urls.join('|') == _channel.urls.join('|');
    if (same) return;
    _switchChannel(picked.channel);
  }

  /// 聚合面板：遥控器菜单键的入口。
  Future<void> _showLiveMenu() {
    return showPlayerMenuSheet(
      context,
      entries: [
        PlayerMenuEntry(
          icon: Icons.grid_view_rounded,
          title: '频道',
          subtitle: _channel.name,
          enabled: widget.groups.isNotEmpty,
          onTap: _showChannelPicker,
        ),
        PlayerMenuEntry(
          icon: Icons.list_rounded,
          title: '线路',
          subtitle: _line.name,
          enabled: _lines.length > 1,
          onTap: _showLines,
        ),
        PlayerMenuEntry(
          icon: _volumeIcon,
          title: '音量',
          subtitle: '${(_volume * 100).round()}%',
          onTap: _showVolume,
        ),
        PlayerMenuEntry(
          icon: _volume > 0.001
              ? Icons.volume_off_rounded
              : Icons.volume_up_rounded,
          title: _volume > 0.001 ? '静音' : '取消静音',
          onTap: () {
            _toggleMute();
            _flashVolumeHud();
          },
        ),
        PlayerMenuEntry(
          icon: Icons.help_outline_rounded,
          title: '按键提示',
          onTap: () => showPlayerKeyHelp(context, live: true, tv: _tvSemantics),
        ),
      ],
    );
  }

  void _switchChannel(LiveChannel channel) {
    final lines = channelLines(channel);
    if (lines.isEmpty) return;
    setState(() {
      _channel = channel;
      _epg = entryOf(widget.epgEntries, epgRefOf(channel));
      _error = '';
      _controls = true;
    });
    _autoSwitchTried = false;
    final store = AppScope.of(context).store;
    unawaited(_open(store.preferredLine(widget.bean, channel, lines.first)));
  }

  Future<void> _showLines() async {
    await showPlayerSheet<void>(
      context,
      title: '选择线路',
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final line in _lines)
            PlayerSheetTile(
              leading: Icon(
                line.url == _line.url
                    ? Icons.check_circle_rounded
                    : Icons.play_circle_outline_rounded,
                color: line.url == _line.url
                    ? Theme.of(ctx).colorScheme.primary
                    : null,
              ),
              title: line.name,
              onTap: () {
                Navigator.of(ctx).pop();
                if (line.url != _line.url) _open(line);
              },
            ),
        ],
      ),
    );
  }
}

/// 换台菜单：左侧分类（分组）、右侧该分类下的频道，在一个界面内完成两级选择。
class _ChannelPickerSheet extends StatefulWidget {
  const _ChannelPickerSheet({
    required this.groups,
    required this.current,
    required this.initialGroup,
  });

  final List<LiveGroup> groups;
  final LiveChannel current;
  final String initialGroup;

  @override
  State<_ChannelPickerSheet> createState() => _ChannelPickerSheetState();
}

class _ChannelPickerSheetState extends State<_ChannelPickerSheet> {
  late int _groupIndex = _initialIndex();
  int? _hoveredGroupIndex;
  String? _hoveredChannelKey;

  /// 分组列表与频道网格的滚动控制器：打开菜单时用来定位到当前分组 / 当前频道，
  /// 而不是每次都停在第一个分组的第一条。
  final ScrollController _groupScroll = ScrollController();
  final ScrollController _channelScroll = ScrollController();

  /// 频道网格本体，用来取实际列宽换算「当前频道落在第几行」。
  final GlobalKey _gridKey = GlobalKey();

  /// 当前频道的格子。它在一个弹层生命周期内不会变化（`widget.current` 固定），
  /// 所以这把 key 不会在列表项之间迁移，可以安全地用 [Scrollable.ensureVisible]
  /// 做第二段精确定位。
  ///
  /// 分组行**不放** key：用户点分组时「当前分组」会换行，GlobalKey 跟着迁移
  /// 会冒重复 key / 元素重挂的风险，而分组行高实测后纯算术已经够准。
  final GlobalKey _currentChannelKey = GlobalKey();

  /// 分组列表第一行。首帧它必然被建出来，用它量真实行高——
  /// 字号 / 缩放一变，按常量估算的误差会随行数累积，滚远一点就定位不到。
  final GlobalKey _firstGroupKey = GlobalKey();

  /// 实测的分组行高（含下方 6px 间距）；还没量到时用常量兜底。
  double? _measuredGroupExtent;

  /// 分组行的固定高度（含下面 6px 间距）与频道格子的尺寸。
  /// 定位偏移靠它们精确换算，必须与 [ListView] / [GridView] 的布局参数保持一致。
  static const double _groupItemExtent = 48;
  static const double _groupGap = 6;
  static const double _channelCellMaxWidth = 170;
  static const double _channelCellHeight = 54;
  static const double _channelGap = 8;

  @override
  void initState() {
    super.initState();
    // 首帧时列表才完成布局，滚动到当前项只能在这一帧之后做。
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealCurrent());
  }

  @override
  void dispose() {
    _groupScroll.dispose();
    _channelScroll.dispose();
    super.dispose();
  }

  String _channelKey(LiveChannel channel) =>
      '${channel.name}\u0000${channel.urls.join('|')}';

  /// 换台菜单默认停在哪一组。
  ///
  /// 优先取「当前频道真正所在的那一组」：`initialGroup` 只是打开播放器时用户
  /// 在列表里停留的分组，用它（或干脆回落到第 0 组）会让菜单打开时停在别的组，
  /// 当前频道根本不在这一组里，用户看到的就是「从头开始」。
  int _initialIndex() {
    for (var i = 0; i < widget.groups.length; i++) {
      if (_channelIndexOf(i) >= 0) return i;
    }
    final byName = widget.groups.indexWhere(
      (g) => g.group == widget.initialGroup,
    );
    return byName >= 0 ? byName : 0;
  }

  bool _isCurrent(LiveChannel channel) {
    return channel.name == widget.current.name &&
        channel.urls.join('|') == widget.current.urls.join('|');
  }

  /// 当前频道在指定分组里的下标；找不到返回 -1。
  int _channelIndexOf(int groupIndex) {
    if (groupIndex < 0 || groupIndex >= widget.groups.length) return -1;
    final channels = widget.groups[groupIndex].channels;
    for (var i = 0; i < channels.length; i++) {
      if (_isCurrent(channels[i])) return i;
    }
    return -1;
  }

  /// 把左侧分组列表滚到当前分组、右侧频道网格滚到当前频道。
  ///
  /// 换台菜单原本只记住「停留在哪个分组」，频道网格永远从第一条开始，
  /// 频道一多用户就得自己往下翻——这正是「换台后默认从头开始」的来源。
  /// 先按行高粗定位（目标可能在懒加载区域之外），下一帧再用
  /// [Scrollable.ensureVisible] 把真正建出来的那一格精确摆到中间。
  void _revealCurrent() {
    if (!mounted) return;
    _scrollGroupsIntoView();
    _scrollChannelsIntoView();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _centerCurrentChannel(),
    );
  }

  /// 第二段：当前频道格已进入树中，按真实几何居中，容忍字号 / 缩放差异。
  ///
  /// 粗定位的 jumpTo 要到下一帧才把目标项建出来，所以这里最多重试几帧，
  /// 每次重试都连粗定位一起重来（弹层入场动画期间控制器可能还没接上）。
  /// 都拿不到就放弃——宁可停在粗定位的位置，也不要把滚动硬塞给错项。
  void _centerCurrentChannel([int attempt = 0]) {
    if (!mounted) return;
    final ctx = _currentChannelKey.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.5,
        duration: Duration.zero,
        alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
      );
      return;
    }
    if (attempt >= 4) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scrollGroupsIntoView();
      _scrollChannelsIntoView();
      _centerCurrentChannel(attempt + 1);
    });
  }

  /// 换分组后的网格位置：新分组里还有当前频道就继续定位到它，否则回到顶部。
  /// 保留上一个分组的滚动位置只会让人以为点错了分组。
  void _afterGroupChanged() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_channelIndexOf(_groupIndex) >= 0) {
        _revealCurrent();
        return;
      }
      if (!_channelScroll.hasClients) return;
      final position = _channelScroll.position;
      if ((position.pixels - position.minScrollExtent).abs() < 0.5) return;
      _channelScroll.jumpTo(position.minScrollExtent);
    });
  }

  /// 量一次第一行的真实行高；量不到就保持 null，由调用处用常量兜底。
  void _measureGroupExtent() {
    if (_measuredGroupExtent != null) return;
    final box = _firstGroupKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || box.size.height <= 0) return;
    _measuredGroupExtent = box.size.height + _groupGap;
  }

  void _scrollGroupsIntoView() {
    if (!_groupScroll.hasClients) return;
    final position = _groupScroll.position;
    if (!position.hasViewportDimension) return;
    _measureGroupExtent();
    final extent = _measuredGroupExtent ?? (_groupItemExtent + _groupGap);
    final itemHeight = extent - _groupGap;
    // 让当前分组大致停在可视区中间，上下都还能看到相邻分组。
    final target =
        _groupIndex * extent - (position.viewportDimension - itemHeight) / 2;
    final offset = target.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((offset - position.pixels).abs() < 0.5) return;
    _groupScroll.jumpTo(offset);
  }

  void _scrollChannelsIntoView() {
    if (!_channelScroll.hasClients) return;
    final position = _channelScroll.position;
    if (!position.hasViewportDimension) return;
    final index = _channelIndexOf(_groupIndex);
    if (index < 0) return;
    // 让当前频道停在网格可视区中间附近，前后都还能看到相邻台。
    final offset = channelGridOffsetFor(
      index: index,
      columns: _channelColumns(),
      viewportExtent: position.viewportDimension,
      maxOffset: position.maxScrollExtent,
      minOffset: position.minScrollExtent,
      cellExtent: _channelCellHeight,
      cellSpacing: _channelGap,
    );
    if ((offset - position.pixels).abs() < 0.5) return;
    _channelScroll.jumpTo(offset);
  }

  /// 换台菜单每一行放几个：换算规则与 Flutter 网格一致，见 [channelGridColumns]。
  int _channelColumns() => channelGridColumns(
    _gridWidth(),
    maxCrossAxisExtent: _channelCellMaxWidth,
    crossAxisSpacing: _channelGap,
  );

  /// 频道网格的实际宽度；首帧布局完成前按屏幕宽度估算。
  double _gridWidth() {
    final box = _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize && box.size.width > 0) return box.size.width;
    // 弹层左右各 20 padding，左侧分组栏 150、栏间间距 12。
    return MediaQuery.sizeOf(context).width - 20 * 2 - 150 - 12;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = widget.groups;
    final group = groups[_groupIndex];
    final total = groups.fold<int>(0, (sum, g) => sum + g.channels.length);
    // 外框（标题 / 安全区 / 内边距）由 showPlayerSheet 提供，这里只画内容。
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.6,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${groups.length} 个分组 · $total 个台',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 150,
                  child: ListView.separated(
                    controller: _groupScroll,
                    itemCount: groups.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (_, index) {
                      final item = groups[index];
                      final active = index == _groupIndex;
                      return InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () {
                          if (index == _groupIndex) return;
                          setState(() => _groupIndex = index);
                          _afterGroupChanged();
                        },
                        onHover: (hovering) => setState(() {
                          if (hovering) {
                            _hoveredGroupIndex = index;
                          } else if (_hoveredGroupIndex == index) {
                            _hoveredGroupIndex = null;
                          }
                        }),
                        child: Container(
                          // 只在第一行挂量尺寸用的 key。GlobalKey 不能跟着
                          // active 行迁移，否则会重复 key / 元素重挂。
                          key: index == 0 ? _firstGroupKey : null,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: active
                                ? theme.colorScheme.primary.withValues(
                                    alpha: 0.16,
                                  )
                                : theme.colorScheme.surfaceContainerHighest
                                      .withValues(alpha: 0.4),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: active
                                  ? theme.colorScheme.primary
                                  : Colors.transparent,
                            ),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: HoverMarqueeText(
                                  item.group,
                                  externalHover: _hoveredGroupIndex == index,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: active
                                        ? FontWeight.w800
                                        : FontWeight.w500,
                                  ),
                                ),
                              ),
                              Text(
                                '${item.channels.length}',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurface.withValues(
                                    alpha: 0.72,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: GridView.builder(
                    key: _gridKey,
                    controller: _channelScroll,
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: _channelCellMaxWidth,
                          mainAxisExtent: _channelCellHeight,
                          crossAxisSpacing: _channelGap,
                          mainAxisSpacing: _channelGap,
                        ),
                    itemCount: group.channels.length,
                    itemBuilder: (_, index) {
                      final channel = group.channels[index];
                      final active = _isCurrent(channel);
                      return InkWell(
                        key: active ? _currentChannelKey : null,
                        borderRadius: BorderRadius.circular(10),
                        onTap: () =>
                            Navigator.of(context)
                                .pop((channel: channel, group: group.group)),
                        onHover: (hovering) => setState(() {
                          final key = _channelKey(channel);
                          if (hovering) {
                            _hoveredChannelKey = key;
                          } else if (_hoveredChannelKey == key) {
                            _hoveredChannelKey = null;
                          }
                        }),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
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
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              HoverMarqueeText(
                                channel.name,
                                externalHover:
                                    _hoveredChannelKey == _channelKey(channel),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: active
                                      ? FontWeight.w800
                                      : FontWeight.w500,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${channel.urls.length} 条线路',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontSize: 10.5,
                                  color: theme.colorScheme.onSurface.withValues(
                                    alpha: 0.70,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 桌面端从 fvp（libmdk）读到的直播媒体信息，供「详情」悬浮层显示。
/// 直播不可变诊断句柄：旧回调只持有旧句柄，不会改写新尝试/新请求。
class _LiveDiagHandle {
  _LiveDiagHandle(this.requestId, this.token);

  final int requestId;
  final PlayAttemptToken token;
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

class _LiveMediaStats {
  const _LiveMediaStats({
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

  /// 实时码率（bit/s），直播中由 libmdk 更新。
  final int bitRate;
  final String videoCodec;
  final String audioCodec;
  final int audioChannels;
  final String format;
}
