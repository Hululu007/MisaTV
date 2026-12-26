import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/logging/app_log.dart';
import '../../core/logging/log_redact.dart';
import '../../core/net/app_http.dart';
import '../../core/platform/process_job.dart';
import '../../core/net/doh_client_io.dart';
import '../../core/net/proxy_runtime.dart';
import '../../core/net/url_utils.dart';
import '../../core/utils/async_serial_queue.dart';
import '../../core/utils/file_url.dart';
import '../../models/site_config.dart';
import '../../models/spider_dialog.dart';
import '../../models/vod.dart';
import 'catalog_fallback.dart';
import '../bundled_runtime.dart';
import '../drive/baidu_native.dart';
import '../drive/drive_descriptor.dart';
import '../drive/drive_ext.dart';
import '../drive/quark_guest.dart';
import '../drive/quark_native.dart';
import '../drive/uc_guest.dart';
import '../drive/uc_native.dart';
import '../runtime_extension.dart';
import '../jvm/arm_bridge_runtime.dart';
import '../relay/local_relay.dart';
import '../jvm/jvm_runtime.dart';
import '../movie_parser.dart';
import '../play_result_parser.dart';
import '../search_round.dart';
import 'bili_dash_fallback.dart';
import 'dex_big_string.dart';
import 'hyms_native.dart';
import 'jar_cache_spec.dart';
import 'payload_shim_repair.dart';
import 'serve_pool_key.dart';
import 'spider_env.dart';
import 'spider_failure.dart';
import 'spider_host.dart';
export 'jar_spider_android.dart';

typedef SpiderPlaybackDialogPresenter = Future<void> Function(
  SpiderDialogEvent dialog,
  SpiderDialogHost host,
  Future<void> dismissed,
);

SpiderPlaybackDialogPresenter? _spiderPlaybackDialogPresenter;

/// Installs the desktop modal route used by source-native playback authorization dialogs.
void setSpiderPlaybackDialogPresenter(SpiderPlaybackDialogPresenter presenter) {
  _spiderPlaybackDialogPresenter = presenter;
}

/// 下载到的内容 md5 与订阅声明不一致（通常是 CDN 回了错误页），可重连重试。
class _JarChecksumException implements Exception {
  const _JarChecksumException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 是否是「看起来能用」的蜘蛛 JAR：必须是 zip，且含 class / dex / 原生库 / assets。
///
/// 订阅里的 md5 经常是作者打包时的旧值，CDN 每次重打包都会变；用它区分
/// 「源站重新打包的正常 JAR」和「下到了错误页 / 空包」。
bool isSpiderJarBytes(List<int> bytes) {
  try {
    final archive = ZipDecoder().decodeBytes(bytes);
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final name = entry.name.toLowerCase();
      if (name.endsWith('.class') ||
          name.endsWith('.dex') ||
          name.endsWith('.so') ||
          name.endsWith('.guard') ||
          name.startsWith('assets/')) {
        return true;
      }
    }
  } catch (_) {
    // 不是 zip / 文件损坏
  }
  return false;
}

/// 壳类是否属于嗷呜系（`*Amns` 或类名含 `Aowu`）。
///
/// 不能按整包判断：wex 聚合 jar 里同时有 `WoggGuard`（wex）和 `WoggAmns`
/// （嗷呜），按包扫会把 wex 源也挂上嗷呜影子类。
bool isAowuShellClass(String className) {
  final simple = className.replaceAll('/', '.').split('.').last.toLowerCase();
  return simple.endsWith('amns') || simple.contains('aowu');
}

/// 线路名 / 失败文案是否指向哔哩哔哩（`B站` / `哔哩` / `bilibili`）。
///
/// 单独抽成顶层函数：`_driveProviderFromFlag` 里 UC 用的是 `contains('uc')`，
/// 而 `bilibili` 不含 `uc`，B 站线路会一路落到 null，导致「Cookie 过期后刷新
/// 会话再重试」永远触发不到。抽出来也便于单测覆盖。
bool looksLikeBiliFlag(String flag) {
  if (flag.contains('哔哩') || RegExp(r'[Bb]\s*站').hasMatch(flag)) return true;
  final lower = flag.toLowerCase();
  return lower.contains('bilibili') ||
      RegExp(r'(^|[^a-z])bili([^a-z]|$)').hasMatch(lower);
}

/// 随包「真实实现」与订阅壳版本不匹配时的典型错误。
///
/// 这些错误继续跑只会得到空内容 / 难懂 NPE；命中后应改用解包 payload。
bool isJarShimMissMessage(String message) {
  return message.contains('ClassNotFoundException') ||
      message.contains('NoClassDefFoundError') ||
      message.contains('UnsatisfiedLinkError') ||
      message.contains('NoSuchMethodError') ||
      message.contains('ExceptionInInitializerError') ||
      message.contains('VerifyError') ||
      message.contains('ShellShim') ||
      message.contains('加固壳解包失败') ||
      message.contains('app-api-verify-sign') ||
      message.contains('Empty key') ||
      message.contains('JSONObject text must begin') ||
      message.contains('无真实实现可加载') ||
      (message.contains('getSharedPreferences') &&
          message.contains('is null')) ||
      (message.contains('Spider.init') && message.contains('is null'));
}

/// TVBox JAR / DEX 蜘蛛（type=3，api 为 `csp_*` 或类名）。
///
/// 流程：下载 jar → 保留 assets 资源 → 若含 classes.dex 则用 dex2jar 转换 →
/// 反射调用运行器（随 stubs.jar 内置的 `SpiderRunner`）。
///
/// 加固壳（Guard / DexNative，jar 内含 ARM `.so`）：
///   · 首次：用可选下载的 unidbg ARM 桥**解包一次**，把壳里加密的 payload
///     转成普通 jar 并缓存到 `<cache>/payloads/<jarKey>/`；
///   · 之后：用 shell-shim（纯 Java 影子 DexNative）直接加载缓存里的真实实现，
///     不再启动模拟器，单次调用约 2–3 秒。
/// 网盘负缓存的 key：网盘商 + 分享描述符前 96 字符。
///
/// 抽成顶层函数是为了能单测：它决定「同一集再点时能不能跳过必然失败的原生解链」，
/// key 一变（比如把截断长度改小）就会出现「第一次 -7、第二次还 -7」的重复白等。
String driveShareKey(String provider, String id) {
  final t = id.trim();
  return '$provider|${t.length > 96 ? t.substring(0, 96) : t}';
}

class JarSpiderService {
  JarSpiderService({
    JvmRuntime? runtime,
    this.driveTokens,
    this.driveSeed,
    this.http,
  }) : _runtimeOverride = runtime,
       _hymsNative = http == null ? null : HymsNative(http);

  /// 供壳外回退（如 B 站 DASH → durl）直接发请求用。
  final AppHttp? http;

  final JvmRuntime? _runtimeOverride;
  JvmRuntime get runtime => _runtimeOverride ?? JvmRuntime.instance;

  /// 海绵（HmysGuard）旧壳只跑一段 collection；这里补上 result → collection
  /// 两段换链，避免壳返回空的 `url/ck`。
  final HymsNative? _hymsNative;

  final Map<String, String> Function()? driveTokens;

  /// 网盘「免登录直链」是否开启（功能页开关，默认关）。
  ///
  /// 开启后：未绑定夸克 / UC 账号、或账号链路解链失败时，再试一次游客取链。
  bool Function()? guestDriveEnabled;

  /// 网盘登录附带的其他种子键（如 UC TV Token 的 `Wex_ucpan_token` / `Wex_ucpan_device_id`）。
  final Map<String, String> Function()? driveSeed;

  /// 播放失败且怀疑网盘凭据过期时按需刷新会话（夸克 `/member` 会补发新的
  /// `__puus`，对齐 winbox：蜘蛛 init 只读一次 cookie，旧值会让 download 404）。
  Future<void> Function(String provider)? refreshDriveSession;

  /// 正在为播放而常驻的取流进程（壳内自解链 / 多线程取流服务就在它内存里）。
  JarSpiderHost? _playHost;
  JarSpiderHost? _pendingPlayHost;
  JarSpiderHost? _scanHost;
  JarSpiderHost? _pendingScanHost;
  String? _scanSourceKey;
  Timer? _playReaper;
  Timer? _scanReaper;
  _PlaybackScanAttempt? _activePlaybackScanAttempt;
  final AsyncSerialQueue _playQueue = AsyncSerialQueue();
  int _playQueueGeneration = 0;

  /// 播放回退专用的 serve host（唯一 pool key，播放结束后直接关闭）。
  JarServeHost? _playServeHost;
  String? _playServeKey;

  /// 当前 pin 住的 serve host 是**从浏览池借来的**（预热留下的那只）。
  ///
  /// 借来的 host 不能像专用 host 那样在播放结束时关掉：它还是搜索 / 详情页
  /// 的常驻进程，关掉就等于把预热白做了。所以释放时只解除 pin，不动进程。
  bool _playServeBorrowed = false;

  /// 当前常驻取流 JVM 的宿主代理端口（0 = 没有可用进程）。
  ///
  /// 加固壳返回的 `do=hmys` 等地址依赖该 JVM 内存里的状态；本地中继把
  /// `/proxy?do=…` 原样转发到这里，壳生成的清单内部分片地址才不会失效。
  int get activeHostProxyPort {
    final play = _playHost;
    if (play != null && play.alive && play.proxyPort > 0) return play.proxyPort;
    final serve = _playServeHost;
    if (serve != null && serve.alive && serve.proxyPort > 0) {
      return serve.proxyPort;
    }
    return 0;
  }

  /// 本次会话里确认过「`playerContent` 不会自己解 CDN 挑战」的源。
  /// 之后播同一源直接走专用 serve host，不再先陪跑一次必然失败的 `--hold`。
  final Set<String> _servePlaySites = {};

  /// 本次 `play()` 里「原生免转存取链试过但失败」。
  ///
  /// 失败说明分享参数 / 登录态有问题，jar 侧还有机会拿到播放页；此时优先复用
  /// 浏览池里**已经起好的** serve host，而不是直接 `--hold` 冷启一只 JVM。
  /// 实测（2026-11-17 12:29 / 12:33）：`-7` 失败后 `--hold` 冷启 8.0 秒，
  /// `resolve` 合计 9.2 / 10.3 秒；而预热完成的 serve host 取一次只要 1~3 秒。
  bool _nativeDriveFailed = false;

  /// 连续失败次数：provider → 次数。用于把「系统性解不出来」的网盘整体降级。
  ///
  /// 为什么需要它（实测证据）：百度这条线路的分享描述符从 11-14 到 11-17
  /// 共 20 多次 `errno=-7`，一次都没成功 —— `_resolveShareLink` 内部已经把
  /// shareId/uk 两种段序都试过，仍回 -7，说明是该壳下发的描述符本身对不上，
  /// 不是偶发。但每点一集仍要白等 1.3 秒（每次播放的第一段固定耗时）。
  /// 同一个 provider 连续两次证明解不出，本会话就不再尝试原生解链，
  /// 直接把 1.3 秒省掉。
  final Map<String, int> _nativeDriveMisses = {};

  /// 连续失败达到这个次数就整体跳过该 provider 的原生解链。
  static const _nativeDriveMissLimit = 2;

  /// 已经确定解不出直链的**单份**分享（`provider|分享参数`）。
  ///
  /// 百度 `errno=-7`（shareId/uk 段序或 seKey 对不上）在 [resolveBaiduDirect]
  /// 内部已经把两种段序都试过，同一份描述符再打一次只会再得 -7 —— 而每一次
  /// 要白等 1.3 秒（实测 17:14:11 → 17:14:24 两次都是 1.3s）。记下来直接跳过，
  /// 用户重开同一集时省掉这一段。
  final Set<String> _nativeDriveDead = {};

  /// 免登录（游客）取链本会话已判失败的分享（`provider|分享参数`）。
  ///
  /// 游客接口无 SLA：同一份分享参数失败一次后再打只会再失败一次，
  /// 记下来省掉用户重开同一集时的白等。
  final Set<String> _guestDriveDead = {};

  /// 浏览 / 搜索用常驻进程池：同一份 jar 最多 3 个 host。
  ///
  /// serve 在主线程顺序执行（加固壳在池化线程上解析不出站点基址），所以并发度
  /// 只能靠多开少量 JVM；3 个 host 足够让首屏结果持续流入，又把内存压在
  /// 单次搜索同时 6 个一次性 JVM 的一半左右。
  final Map<String, List<JarServeHost>> _servePools = {};
  final Map<String, int> _serveStarting = {};
  final Map<String, int> _serveHostSeq = {};
  final Map<String, Timer> _serveIdleTimers = {};

  /// 每个 JAR 源最多起几只常驻 JVM（用户可调）。
  ///
  /// 原来写死 3。它的作用是「同一源内」的并行度：N 只 host 就能同时处理
  /// N 个请求；池满后请求要排队（见 _waitServeIdle），不会再被塞进忙碌的
  /// 管道里串行等死。
  ///
  /// 调大有代价：每只 JVM 约 16-128 MB，且冷启动要十几秒。上限 8 是经验值，
  /// 再多收益很小、内存压力明显。
  static const int servePoolMin = 1;
  static const int servePoolMaxLimit = 8;
  static const int _servePoolMaxDefault = 3;
  int _servePoolMax = _servePoolMaxDefault;

  /// 池满后轮询空闲 host 的间隔。
  static const Duration _servePollInterval = Duration(milliseconds: 120);

  /// 当前生效的池大小（供界面回显）。
  int get servePoolSize => _servePoolMax;

  /// 桌面端共用 JVM 的搜索并发上限；其他运行时由各自的执行器调度。
  int? get searchPoolLimit => Platform.isAndroid ? null : servePoolSize;

  /// 设置每个 JAR 源的常驻 JVM 上限；超出范围会被夹紧。
  ///
  /// 调小不会立刻杀掉已有 host：它们在空闲超时后自然回收，避免打断正在播放
  /// 的流。调大即时生效（下一次 _acquireServeHost 就会多开）。
  void setServePoolSize(int value) {
    final next = value.clamp(servePoolMin, servePoolMaxLimit);
    if (next == _servePoolMax) return;
    _servePoolMax = next;
    AppLog.i('jar', '每个 JAR 源常驻 JVM 上限调整为 $next');
  }

  int _servePoolMaxFor(String key) => _servePoolMax;

  /// 当前搜索轮次：新搜索 / 用户取消 / 时间预算到期时递增，旧轮次排队中的
  /// JAR 调用在真正起进程前自行退出，避免 UI 已放弃而后台还跑几分钟。
  int _searchRound = 0;

  /// 一次性 JVM 的全局并发闸门。serve host 每池最多 N 只，但源失效时会退回
  /// 一次性进程；不设全局上限时一轮搜索可能同时起几十只 JVM，CPU/磁盘互相拖慢。
  static const _oneShotMax = 4;
  int _oneShotRunning = 0;
  final List<Completer<void>> _oneShotWaiters = [];

  /// 等待一次性槽位的最长时间。
  ///
  /// 以前是 `await waiter.future` 裸等：若某个调用异常路径没走到 finally，
  /// 等待者会永久挂起并占住槽位，表现为「越用越慢」。
  static const Duration _oneShotWaitTimeout = Duration(seconds: 45);
  static const _serveIdleDefault = Duration(seconds: 45);
  static const _serveIdleKeepWarm = Duration(minutes: 2);
  Duration _serveIdleTimeout = _serveIdleDefault;

  /// 性能设置：搜索 / 浏览结束后让常驻 JVM 多保留一段时间，减少再次冷启动。
  void setKeepHostsWarm(bool value) {
    _serveIdleTimeout = value ? _serveIdleKeepWarm : _serveIdleDefault;
  }

  /// 新一轮搜索开始：旧轮次排队中的 JAR 调用全部作废。
  void beginSearchRound(int round) {
    _searchRound = round;
    unawaited(_killSearchHosts());
  }

  /// 搜索被取消 / 时间预算到期：只作废指定的那一轮，避免误伤已经开始的下一轮。
  void cancelSearchRound(int round) {
    if (_searchRound != round) return;
    _searchRound++;
    unawaited(_killSearchHosts());
  }

  /// 结束仍被搜索占用的 serve host，把主机让给详情 / 播放。
  /// 播放 pin 住的 host 不动，避免正在播放的取流被误杀。
  Future<void> _killSearchHosts() async {
    for (final entry in _servePools.entries.toList()) {
      for (final host in entry.value.toList()) {
        if (host.searchInflight <= 0) continue;
        if (identical(host, _playServeHost)) continue;
        entry.value.remove(host);
        await host.killNow();
      }
      if (entry.value.isEmpty) {
        _servePools.remove(entry.key);
        _serveIdleTimers.remove(entry.key)?.cancel();
      }
    }
  }

  /// 只对「在搜索 Zone 里」的调用生效；home / detail / play 不受影响。
  void _checkSearchRound() {
    final round = Zone.current[searchRoundZoneKey];
    if (round is! int) return;
    if (round != _searchRound) throw const SearchCancelledException();
  }

  /// 搜索调用给 JAR 进程的等待上限：最多 45 秒，和聚合搜索的单源上限对齐。
  /// 非搜索（首页 / 详情 / 播放）保持原 timeout，不缩短大文件解析窗口。
  Duration _effectiveTimeout(Duration timeout) {
    if (Zone.current[searchRoundZoneKey] is! int) return timeout;
    return Duration(seconds: timeout.inSeconds.clamp(20, 45));
  }

  Future<void> _acquireOneShotSlot() async {
    if (_oneShotRunning < _oneShotMax) {
      _oneShotRunning++;
      return;
    }
    final waiter = Completer<void>();
    _oneShotWaiters.add(waiter);
    try {
      // 必须带超时：万一某个调用没走到 _releaseOneShotSlot（异常路径、进程被杀
      // 后 completer 未完成），裸等会让这里永久挂起并占住槽位，表现为
      // 「越搜越慢」——后续的 JAR 调用全排在这一格后面。
      await waiter.future.timeout(_oneShotWaitTimeout);
    } on TimeoutException {
      _oneShotWaiters.remove(waiter);
      throw ServeHostException(
        '等待一次性 JVM 槽位超时（${_oneShotWaitTimeout.inSeconds}s），请稍后重试',
      );
    }
  }

  void _releaseOneShotSlot() {
    if (_oneShotWaiters.isNotEmpty) {
      // 直接把名额转交给下一个等待者，_oneShotRunning 保持不变。
      _oneShotWaiters.removeAt(0).complete();
    } else if (_oneShotRunning > 0) {
      _oneShotRunning--;
    }
  }

  /// 已经预热过（或正在预热）的源：同一个源只预热一次，避免反复拉起 JVM。
  final Set<String> _warmed = {};

  /// 正在跑的预热：key 与 [_warmed] 一致，真实请求据此等待。
  final Map<String, Future<void>> _warming = {};

  static String _warmKeyOf(SourceBean site) =>
      '${site.key}\u0000${site.jar}\u0000${site.api}';

  /// 同源预热还在跑时等它做完。
  ///
  /// 预热与用户打开首页往往同时发生，两条链路都要「下载 JRE → dex 转换 → 起 JVM
  /// → `init()` 解挑战」，抢同一份产物与进程，结果就是首次加载失败或两边都变慢。
  /// 真实请求等预热结束再复用已经热好的 host，比各起各的快。
  ///
  /// 带超时：预热卡住时不能让首页永远等下去，超时后照常自己冷启动。
  Future<void> _awaitWarmUp(SourceBean site) async {
    final pending = _warming[_warmKeyOf(site)];
    if (pending == null) return;
    try {
      await pending.timeout(const Duration(seconds: 90));
    } catch (_) {
      // 预热失败 / 超时都不影响真实请求：它会自己走一遍冷启动。
    }
  }

  /// 后台预热一个 JAR 源的常驻 host。
  ///
  /// 为什么需要它：JAR 源的**首次**调用要下载 JRE、做 jar→dex 转换、起 JVM、
  /// 蜘蛛 `init()` 解挑战，几十秒起步。等用户点搜索才开始，第一批结果注定慢。
  /// 应用启动后在后台把这件事先做掉，用户真正搜索时只剩一次普通请求。
  ///
  /// 约束：
  ///   · 绝不抛错 —— 预热失败不应影响启动，失败就让真正搜索时重试；
  ///   · 不写健康度 —— 它不代表用户可见的一次失败；
  ///   · 由调用方用 [runtimeReady] 把关：JVM 运行时没装时直接跳过，
  ///     否则预热会静默下载几十 MB 运行时，用户会以为软件卡住了。
  Future<bool> warmUpSite(
    SourceBean site, {
    required bool runtimeReady,
    Duration? timeout,
  }) async {
    if (!site.isJarSpider) return false;
    if (!runtimeReady) return false;
    final key = _warmKeyOf(site);
    if (!_warmed.add(key)) return true; // 已经预热过 / 正在预热

    final done = Completer<void>();
    _warming[key] = done.future;
    try {
      // 用 _home 而不是 home：预热自己不能再等自己（会死锁）。_home 走的是和真实
      // 请求完全相同的链路（加载脚本 → 起 serve host → spider.init → 首次请求）。
      await _home(site).timeout(timeout ?? const Duration(seconds: 90));
      _touchServe(site.key);
      AppLog.i('jar', '预热完成 ${site.key}');
      return true;
    } catch (e) {
      // 允许下次重试：预热失败不该被永久记住（可能只是当时网络抖了）。
      _warmed.remove(key);
      AppLog.i('jar', '预热跳过 ${site.key}：${redactUrl('$e')}');
      return false;
    } finally {
      _warming.remove(key);
      done.complete();
    }
  }

  /// 该源是否已经预热过（诊断 / 测试用）。
  bool isWarmed(SourceBean site) => _warmed.contains(_warmKeyOf(site));

  /// 配置级的全局 spider jar（`SiteConfig.spider`），站点自带 `jar` 时优先站点。
  String globalJar = '';

  final Map<String, String> _converted = {};
  final Map<String, Future<String>> _converting = {};
  final Map<String, List<String>> _zipNamesCache = {};
  final Map<String, Future<void>> _payloadShimBuilds = {};
  final Map<String, int> _zipSizeCache = {};

  /// 无 `.so/.guard` 的新壳（aowu 等）：dex 里是否带壳入口（按 jar 指纹缓存）。
  final Map<String, bool> _shellEntryCache = {};

  /// 转换产物格式版本：修复规则（super 自递归 / NEW 抽象类误译）变化时 +1。
  ///
  /// 产物文件名带版本号，旧产物不会再被复用；被占用的旧文件留到下次清理。
  /// v2：新增 DEX 超限字符串常量（>65535 字节）的预修补 + 转换后还原，旧产物里
  /// 那个常量池已损坏的 class 不能再用。
  static const _convertedRev = 2;

  /// 解包后仍需 ARM native 的类（`jarKey|className`），本次会话内不再试 shell-shim。
  final Set<String> _nativeOnly = {};

  /// 实测会让 JVM 直接崩掉（hs_err / 进程退出）的 payload：本次会话内不再尝试。
  ///
  /// 缓存里同一份加固壳可能有多个 payload，热更新拉到的新包常与本机兼容层不匹配，
  /// 表现为加载到一半 `EXCEPTION_ACCESS_VIOLATION`；继续拿它试只会反复拖崩进程。
  final Set<String> _brokenPayloads = {};

  /// 每次调用最多试几个 payload 包（坏包会白起一只 JVM，别无限试）。
  static const _payloadMaxCandidates = 4;

  /// `payloads/<jar>/index.json` 的内存镜像（className → 已验证可用的包文件名）。
  final Map<String, Map<String, String>> _payloadIndexCache = {};

  /// 启动检查、手动刷新和首次加载共用同一把下载锁。
  final Map<String, ({Future<File> task, bool force})> _jarRefreshLocks = {};
  final Map<String, DateTime> _checkedJars = {};
  final Set<String> _inUseJars = {};

  /// 原生解包串行闸门：多个搜索 worker 同时首次命中加固壳时，只允许一只 unidbg
  /// 进程在跑；排队者拿到锁后若 payload 已生成就直接走快路径（避免 3×768m 同时驻留）。
  Future<void> _nativeGate = Future<void>.value();

  /// 系统代理只解析一次（环境变量优先，其次 Windows IE 代理设置）。
  String? _proxyAddress;
  bool _proxyLoaded = false;

  // ---------------------------------------------------------------------------
  // 调用接口（与 JS / PY 蜘蛛同构）
  // ---------------------------------------------------------------------------
  final _alistLogins = <String, Future<String>>{};
  final _alistReady = <String, (String, String, String)>{};

  /// 已确认无法登录的站点（宿主缺 JNA / 旧 jar 不认 `alistLogin`）。
  ///
  /// 不记的话每次 `_loadHome` 都会为它再起一只一次性 JVM（实测白白多等几秒）。
  final _alistSkipped = <String>{};
  static const _alistExpired = 'AList登录已失效，请返回AList首页重试';

  bool supportsAListLogin(SourceBean site) =>
      Platform.isWindows &&
      site.isJarSpider &&
      _className(site) == 'com.github.catvod.spider.AListSh';

  bool _usesAListLoginPool(SourceBean site) =>
      supportsAListLogin(site) &&
      alistLoginOrigin(site.ext) != null &&
      !_alistSkipped.contains(site.key);

  /// Returns false only for a cancelled prompt. Unsupported sources keep loading.
  Future<bool> prepareAListLogin(
    SourceBean site,
    Future<Map<String, String>?> Function(String origin) prompt,
  ) async {
    if (!supportsAListLogin(site)) return true;
    final origin = alistLoginOrigin(site.ext);
    if (origin == null) return true;
    final identity = (site.api, _jarUrlOf(site), site.ext);
    if (_alistReady[site.key] == identity) return true;
    // 已知这台设备起不了登录桥：直接放行，别再每次起 JVM。
    if (_alistSkipped.contains(site.key)) return true;
    final pending = _alistLogins[origin];
    if (pending != null) return await pending != 'cancelled';
    final login = _invoke(
      site,
      'alistLogin',
      const [],
      alistPrompt: (server) async {
        final uri = Uri.tryParse(server);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            uri.origin != origin) {
          throw SourceException('AList 登录服务器与订阅配置不一致');
        }
        return prompt(origin);
      },
    );
    _alistLogins[origin] = login;
    try {
      final status = await login;
      if (status == 'ready') {
        _alistReady[site.key] = identity;
        _alistSkipped.remove(site.key);
      } else if (status == 'skipped') {
        _alistSkipped.add(site.key);
      }
      return status != 'cancelled';
    } finally {
      _alistLogins.remove(origin);
    }
  }

  Future<String?> _alistJna() async {
    final bundled = BundledRuntime.locate('unidbg');
    if (bundled != null) {
      final jna = File(p.join(bundled.path, 'jna-5.10.0.jar'));
      if (await jna.exists() && await jna.length() > 1024) return jna.path;
    }
    final jars = await ArmBridgeRuntime.instance.jarPaths();
    for (final jar in jars) {
      if (p.basename(jar).startsWith('jna-')) return jar;
    }
    return null;
  }

  /// 首页内容。真实请求会先等同源的预热跑完，避免两条冷启动链路抢同一份产物。
  Future<CmsResult> home(SourceBean site) async {
    await _awaitWarmUp(site);
    return _home(site);
  }

  Future<CmsResult> _home(SourceBean site) async {
    final text = await _invokeHomeContent(site);
    _throwIfError(text);
    final body = MovieParser.parseJson(text);
    var items = MovieParser.toItems(body.movie, site.key);
    var classes = body.classes;
    if (items.isEmpty || classes.isEmpty) {
      try {
        final extra = await _invokeWithAowuFallback(
          site,
          'homeVideoContent',
          const [],
        );
        if (extra.trim().isNotEmpty) {
          final more = MovieParser.parseJson(extra);
          if (classes.isEmpty) classes = more.classes;
          if (items.isEmpty) items = MovieParser.toItems(more.movie, site.key);
        }
      } catch (_) {
        if (classes.isEmpty && items.isEmpty) rethrow;
        // 可选的推荐接口失败时保留已有分类和首页条目。
      }
    }
    if (items.isEmpty && classes.isNotEmpty) {
      final fallback = await firstAvailableCategory(
        classes,
        (id) => category(site, id, '1', const {}),
      );
      if (fallback != null) return fallback;
    }
    return CmsResult(
      classes: classes,
      items: items,
      page: body.movie?.page ?? 0,
      pagecount: body.movie?.pagecount ?? 0,
      total: body.movie?.recordcount ?? 0,
    );
  }

  /// `homeContent` 首次调用失败时自动重试一次。
  ///
  /// 为什么需要：JAR 源的**第一次**调用要走完整条冷启动链路（下载 JRE → jar→dex
  /// 转换 → 起 JVM → 蜘蛛 `init()` 解挑战），而启动后的后台预热
  /// （[warmUpSite]）与用户打开首页往往同时进行，两条链路抢同一份产物与进程。
  /// 实测表现为「首次加载失败、点一下重试就正常」——因为重试时预热已经跑完。
  ///
  /// 只重试一次，且明确不可恢复的失败不重试（403 拒绝、需要 ext、运行时缺失）：
  /// 那些重试多少次都一样，白等一倍时间。
  Future<String> _invokeHomeContent(SourceBean site) async {
    try {
      return await _invokeWithAowuFallback(site, 'homeContent', const []);
    } catch (e) {
      if (!_retryableFirstHomeCall(e)) rethrow;
      AppLog.w('jar', 'homeContent 首次调用失败，延迟后重试一次 ${site.key}：$e');
      // 留一点时间让并发预热把冷启动那几步做完。
      await Future<void>.delayed(const Duration(milliseconds: 800));
      return _invokeWithAowuFallback(site, 'homeContent', const []);
    }
  }

  static bool _retryableFirstHomeCall(Object error) {
    final kind = classifySpiderFailure(error).kind;
    return kind != SpiderFailureKind.accessDenied &&
        kind != SpiderFailureKind.needsExt &&
        kind != SpiderFailureKind.runtimeMissing;
  }

  Future<CmsResult> category(
    SourceBean site,
    String tid,
    String pg,
    Map<String, String> filters,
  ) async {
    final extend = filters.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final text = await _invokeWithAowuFallback(site, 'categoryContent', [
      tid,
      pg,
      extend,
    ]);
    _throwIfError(text);
    if (text.trim().isEmpty) return const CmsResult();
    final body = MovieParser.parseJson(text);
    return CmsResult(
      items: MovieParser.toItems(body.movie, site.key),
      page: body.movie?.page ?? 0,
      pagecount: body.movie?.pagecount ?? 0,
      total: body.movie?.recordcount ?? 0,
    );
  }

  Future<VodDetail?> detail(SourceBean site, String id) async {
    String text;
    try {
      text = await _invokeWithAowuFallback(site, 'detailContent', [id]);
    } catch (e, st) {
      if (!site.isJarSpider) rethrow;
      // 常驻 host 空闲 45 秒（开启「保持蜘蛛常驻」为 2 分钟）就会被回收。
      // 用户停在首页超过这个时间再点详情时，新实例没有 homeContent 阶段
      // 拿到的会话 Cookie（实测 csp_Eighteen 的 YES_Eighteen），detail 直接
      // 抛 IndexOutOfBoundsException / 空结果。这里重放一次首页让当前实例
      // 重新建立会话后重试；成功路径不会多付这次请求。
      AppLog.w(
        'source',
        'detailContent 失败，重放 homeContent 建立会话后重试 ${site.key}',
        e,
      );
      try {
        await _invokeWithAowuFallback(site, 'homeContent', const []);
        text = await _invokeWithAowuFallback(site, 'detailContent', [id]);
        AppLog.i('source', 'homeContent 重放后 detailContent 成功 ${site.key}');
      } catch (_) {
        Error.throwWithStackTrace(e, st);
      }
    }
    _throwIfError(text);
    if (text.trim().isEmpty) return null;
    final body = MovieParser.parseJson(text);
    return MovieParser.toDetail(body.movie, site.key);
  }

  Future<List<VodItem>> search(SourceBean site, String keyword) async {
    _checkSearchRound();
    final text = await _invokeWithAowuFallback(site, 'searchContent', [
      keyword,
      '1',
    ]);
    _checkSearchRound();
    _throwIfError(text);
    if (text.trim().isEmpty) return const [];
    final body = MovieParser.parseJson(text);
    return MovieParser.toItems(body.movie, site.key);
  }

  /// 百度 / UC / 夸克 分享型播放的原生「免转存」解链（只读分享，不写用户网盘）。
  ///
  /// 返回 null 表示：不是网盘分享、未绑定账号或解链失败 —— 交回 jar 兜底。
  Future<PlayResult?> _resolveNativeDrivePlay(String flag, String id) async {
    final tokens = driveTokens?.call() ?? const <String, String>{};
    final baiduCookie = (tokens['baidu'] ?? '').trim();
    if (looksLikeBaiduShare(id)) {
      final banned =
          (_nativeDriveMisses['baidu'] ?? 0) >= _nativeDriveMissLimit;
      if (baiduCookie.isEmpty) {
        AppLog.w('drive', '百度分享播放但未绑定账号，回退 jar：${shorten(id, 80)}');
      } else if (banned) {
        // 本会话已连续证明这个网盘的原生解链解不出来：直接跳过，省掉 1.3 秒。
        AppLog.i('drive', '百度原生解链本会话已连续失败，直接走 serve host');
        _nativeDriveFailed = true;
      } else if (_nativeDriveDead.contains(driveShareKey('baidu', id))) {
        // 上一次已经确认这份描述符解不出来（-7 / 105 / 116 / 113），
        // 直接当「原生免转存失败」处理，省掉那 1.3 秒白等。
        AppLog.i('drive', '百度分享参数已知失效，跳过原生解链 ${shorten(id, 80)}');
        _nativeDriveFailed = true;
      } else {
        final link = await resolveBaiduDirect(
          id,
          cookie: baiduCookie,
          episodeName: extractBaiduInnerName(id),
        );
        if (link.ok) {
          AppLog.i('drive', '百度免转存直链 ${shorten(link.url, 120)}');
          _nativeDriveMisses.remove('baidu');
          return PlayResult(url: link.url, flag: flag, headers: link.headers);
        }
        AppLog.w('drive', '百度免转存解链失败：${link.reason}');
        // ★ 记下「已绑定了凭据但原生解链失败」。
        //
        //   这个标记决定后面走哪条回退：直接的 `--hold` 要冷启一只 JVM
        //   （实测 8 秒，日志 12:29/12:33 两次都是「-7 失败 → hold 8.0s →
        //   resolve 9~10s」），而浏览池里的 serve host 在启动预热时就已经起好了
        //   （日志「预热完成 玩偶」），复用它取一次 playerContent 通常 1~3 秒。
        _nativeDriveFailed = true;
        // ★ 永久失败的分享参数并进负缓存：同一条线路的同一集再点，
        //   不必再白等这 1.3 秒。
        //
        //   实测（2026-11-17 17:14:11 / 17:14:24，玩偶「嫁金钗」）：
        //     17:14:11.985  -7 失败            ← 这一段恒定 1.3s，每次都白跑
        //     17:14:11.988  复用池内空闲 host   ← 只隔 3ms
        //     17:14:14.897  serve host 成功     ← 真正取到链只花 2.9s
        //   `resolveBaiduDirect` 内部已经把 shareId/uk 两种段序都试过一遍，
        //   仍回 -7 说明这份描述符本身就是对不上（或 seKey 过期到无法自愈），
        //   下一次用同一份描述符打过去只会再得 -7。
        final systematic =
            link.reason.contains('errno=-7') ||
            link.reason.contains('errno=105') ||
            link.reason.contains('errno=116') ||
            link.reason.contains('errno=113');
        if (systematic) {
          _nativeDriveDead.add(driveShareKey('baidu', id));
          // 累计「系统性问题」次数：连续两次就整体降级，本会话不再试原生解链。
          // 证据：11-14 到 11-17 这条线路 20 多次尝试全是 -7，一次没成功。
          _nativeDriveMisses['baidu'] = (_nativeDriveMisses['baidu'] ?? 0) + 1;
          if (_nativeDriveMisses['baidu']! >= _nativeDriveMissLimit) {
            AppLog.w(
              'drive',
              '百度原生解链连续失败 ${_nativeDriveMisses['baidu']} 次，'
                  '本会话后续直接走 serve host（省 1.3s/次）',
            );
          }
        }
      }
    }
    var tryGuest = false;
    final ucCookie = (tokens['uc'] ?? '').trim();
    if (looksLikeUcShare(id, flag: flag)) {
      if (ucCookie.isEmpty) {
        AppLog.w('drive', 'UC 分享播放但未绑定账号，尝试免登录直链：${shorten(id, 80)}');
        tryGuest = true;
      } else {
        final link = await resolveUcDirect(
          id,
          cookie: ucCookie,
          flag: flag,
          episodeName: extractUcShare(id, flag: flag)?.name ?? '',
        );
        if (link.ok) {
          AppLog.i('drive', 'UC 免转存直链 ${shorten(link.url, 120)}');
          return PlayResult(url: link.url, flag: flag, headers: link.headers);
        }
        AppLog.w('drive', 'UC 免转存解链失败：${link.reason}');
        tryGuest = true;
      }
    }
    // 夸克线路在桌面端优先走蜘蛛的多线程代理（/chunk 或 5266），避免原生单线程
    // 免转存直链被夸克 CDN 限速到 1~2 MB/s 导致卡顿；标记 _nativeDriveFailed 让
    // play() 直接复用预热 serve host，蜘蛛取链失败时再由 _resolveNativeQuarkFallback 兜底。
    final quarkCookie = (tokens['quark'] ?? '').trim();
    if (looksLikeQuarkShare(id, flag: flag)) {
      if (quarkCookie.isEmpty) {
        AppLog.w('drive', '夸克分享播放但未绑定账号，尝试免登录直链：${shorten(id, 80)}');
        tryGuest = true;
      } else {
        AppLog.i('drive', '夸克线路跳过单线程免转存直链，优先走蜘蛛多线程代理');
        _nativeDriveFailed = true;
      }
    }
    // ★ 免登录兜底：只在「没绑账号」或「账号解链失败」时试，绝不抢蜘蛛的多线程
    //   代理（已绑账号时游客直链更慢，优先级更低）。
    if (tryGuest) {
      final guest = await resolveGuestDrivePlay(flag, id);
      if (guest != null) return guest;
    }
    return null;
  }

  /// 网盘「免登录（游客态）」取链：只在功能页开关打开时生效。
  ///
  /// 游客直链不带任何账号 Cookie，播放请求头也完全不同（中继靠 `guest` 标记
  /// 跳过账号 Cookie 注入），所以返回的 [PlayResult] 一律带 `guest: true`。
  /// 公开给安卓实现复用（它的 play 不走账号原生解链）。
  Future<PlayResult?> resolveGuestDrivePlay(String flag, String id) async {
    if (guestDriveEnabled?.call() != true) return null;
    final ucLike = looksLikeUcShare(id, flag: flag);
    final quarkLike = looksLikeQuarkShare(id, flag: flag);
    if (!ucLike && !quarkLike) return null;
    final provider = ucLike ? 'uc' : 'quark';
    final key = driveShareKey(provider, id);
    if (_guestDriveDead.contains(key)) {
      AppLog.i('drive', '$provider 免登录取链本会话已判失败，跳过 ${shorten(id, 80)}');
      return null;
    }
    NativeDriveLink? link;
    if (ucLike) {
      link = await resolveUcGuest(
        id,
        flag: flag,
        episodeName: extractUcShare(id, flag: flag)?.name ?? '',
      );
    }
    // 壳常把 UC 分享标成「夸克无限」：UC 失败后再按夸克试一次。
    if ((link == null || !link.ok) && quarkLike && !looksLikeUcCompound(id)) {
      link = await resolveQuarkGuest(
        id,
        flag: flag,
        episodeName: extractQuarkShare(id, flag: flag)?.name ?? '',
      );
    }
    if (link == null || !link.ok || link.url.isEmpty) {
      _guestDriveDead.add(key);
      AppLog.w('drive', '$provider 免登录取链失败：${link?.reason ?? '未识别'}');
      return null;
    }
    AppLog.i('drive', '$provider 免登录直链 ${shorten(link.url, 120)}');
    return PlayResult(
      url: link.url,
      flag: flag,
      headers: link.headers,
      guest: true,
    );
  }

  Future<PlayResult?> _resolveNativeQuarkFallback(
    String flag,
    String id,
  ) async {
    if (!looksLikeQuarkShare(id, flag: flag)) return null;
    final tokens = driveTokens?.call();
    final quarkCookie = (tokens?['quark'] ?? '').trim();
    if (quarkCookie.isEmpty) return resolveGuestDrivePlay(flag, id);
    final ref = extractQuarkShare(id, flag: flag);
    final link = await resolveQuarkDirect(
      id,
      cookie: quarkCookie,
      flag: flag,
      episodeName: ref?.name ?? '',
    );
    if (link.ok) {
      AppLog.i('drive', '蜘蛛未取到夸克地址，回退免转存直链 ${shorten(link.url, 120)}');
      return PlayResult(url: link.url, flag: flag, headers: link.headers);
    }
    AppLog.w('drive', '夸克免转存兜底解链失败：${link.reason}');
    return null;
  }

  bool _usesWindowsNativePlaybackScan(String flag) {
    if (!Platform.isWindows || _spiderPlaybackDialogPresenter == null) {
      return false;
    }
    final lower = flag.toLowerCase();
    final quark =
        flag.contains('夸父') || flag.contains('夸克') || lower.contains('quark');
    final ucSmart = RegExp(r'(优汐|uc).*智', caseSensitive: false).hasMatch(flag);
    return quark || ucSmart;
  }

  /// Whether this Windows JAR line can show the source's own playback QR route.
  bool supportsWindowsNativePlaybackScan(String flag) =>
      _usesWindowsNativePlaybackScan(flag);

  String _playbackScanSourceKey(SourceBean site) {
    final ext = enrichSpiderExt(site.ext, driveTokens?.call() ?? const {});
    return '${site.key}\u0000${site.api}\u0000${_jarUrlOf(site)}\u0000$ext';
  }

  Future<PlayResult?> play(
    SourceBean site,
    String flag,
    String id, {
    List<String> vipFlags = const [],
    bool retryAuth = true,
  }) {
    final sourceKey = _playbackScanSourceKey(site);
    final scanRequest = _usesWindowsNativePlaybackScan(flag);
    final previous = _activePlaybackScanAttempt;
    final serialize =
        scanRequest ||
        (previous?.interactiveScan ?? false) ||
        _scanHost != null ||
        _pendingScanHost != null;
    if (previous != null && (previous.sourceKey != sourceKey || !serialize)) {
      if (previous.sourceKey != sourceKey) _playQueueGeneration++;
      previous.cancelled = true;
      unawaited(_cancelPendingPlayback(previous));
    }
    final generation = _playQueueGeneration;
    Future<PlayResult?> run() {
      if (generation != _playQueueGeneration) {
        return Future.value(PlayResult(url: '', flag: flag, message: '播放已取消'));
      }
      return _playNow(site, flag, id, vipFlags: vipFlags, retryAuth: retryAuth);
    }

    return serialize ? _playQueue.run(run) : run();
  }

  Future<void> _cancelPendingPlayback(_PlaybackScanAttempt attempt) async {
    if (!identical(_activePlaybackScanAttempt, attempt)) return;
    final scan = _pendingScanHost;
    if (scan != null) {
      await _releaseScanHost(expected: scan);
      return;
    }
    final host = _pendingPlayHost;
    if (host != null && identical(_pendingPlayHost, host)) {
      _pendingPlayHost = null;
      if (identical(_playHost, host)) _playHost = null;
      await host.close();
    }
  }

  Future<PlayResult?> _playNow(
    SourceBean site,
    String flag,
    String id, {
    List<String> vipFlags = const [],
    bool retryAuth = true,
  }) async {
    final interactiveScan = _usesWindowsNativePlaybackScan(flag);
    final sourceKey = _playbackScanSourceKey(site);
    final scanAttempt = _PlaybackScanAttempt(
      sourceKey: sourceKey,
      interactiveScan: interactiveScan,
    );
    _activePlaybackScanAttempt = scanAttempt;
    await _releasePlayHost();
    if (scanAttempt.cancelled) {
      return PlayResult(url: '', flag: flag, message: '播放已取消');
    }
    final oldScanHost = _scanHost;
    if (oldScanHost != null &&
        (!oldScanHost.alive || _scanSourceKey != sourceKey)) {
      await _releaseScanHost(expected: oldScanHost);
    }
    if (scanAttempt.cancelled) {
      return PlayResult(url: '', flag: flag, message: '播放已取消');
    }
    String? reusedText;
    if (interactiveScan) {
      final cached = _scanHost;
      if (cached != null && cached.alive && _scanSourceKey == sourceKey) {
        _scanReaper?.cancel();
        _scanReaper = null;
        _pendingScanHost = cached;
        cached.onPlaybackUserCancel = () => scanAttempt.cancelled = true;
        try {
          reusedText = await cached.playAgain([
            flag,
            id,
            vipFlags.join(','),
          ], timeout: Duration(seconds: site.timeout + 120));
          if (scanAttempt.cancelled) {
            await _releasePlayHostForAttempt(scanAttempt);
            return PlayResult(url: '', flag: flag, message: '扫码授权已取消');
          }
          _playHost = cached;
          _pendingScanHost = null;
          AppLog.i('jar', '复用已扫码授权的蜘蛛进程 pid=${cached.pid} source=${site.key}');
        } catch (error) {
          if (scanAttempt.cancelled) {
            await _releasePlayHostForAttempt(scanAttempt);
            return PlayResult(url: '', flag: flag, message: '扫码授权已取消');
          }
          AppLog.w('jar', '已扫码蜘蛛续播失败，关闭会话并重新启动：$error');
          _pendingScanHost = null;
          await _releaseScanHost(expected: cached);
        }
      }
    }
    _nativeDriveFailed = false;
    var text = reusedText ?? '';
    if (reusedText == null) {
      if (site.api.toLowerCase().contains('hmys')) {
        final hymsUrl = await _hymsNative?.resolve(id);
        if (scanAttempt.cancelled) {
          return PlayResult(url: '', flag: flag, message: '播放已取消');
        }
        if (hymsUrl != null) {
          AppLog.i('jar', '海绵原生两段取链成功 url=${shorten(hymsUrl, 140)}');
          return PlayResult(
            url: hymsUrl,
            flag: flag,
            headers: const {'Accept': '*/*', 'User-Agent': 'Mozi'},
          );
        }
      }
      // 播放地址本身就是百度 / UC 分享（含 FTY 描述符）：先走原生「免转存」取链，
      // 绕开 jar 侧依赖 App「do=pan」路由的地址（桌面端没有该路由）。
      final native = await _resolveNativeDrivePlay(flag, id);
      if (scanAttempt.cancelled) {
        return PlayResult(url: '', flag: flag, message: '播放已取消');
      }
      if (native != null) return native;
      // 已知这只蜘蛛的 playerContent 不处理 CDN 挑战：直接走专用 serve host，
      // 不再先起一只必然失败的 --hold 进程。
      if (!interactiveScan && _servePlaySites.contains(site.key)) {
        final preferred = await _playViaServe(site, flag, id, vipFlags);
        if (scanAttempt.cancelled) {
          return PlayResult(url: '', flag: flag, message: '播放已取消');
        }
        if (preferred != null) return preferred;
      }
      // ★ 原生免转存失败后（已绑定凭据但分享参数 / 登录态不对），优先复用
      //   **浏览池里已经预热好的** serve host 再试一次。
      //
      //   实测（2026-11-17 12:29 / 12:33）原生 `-7` 失败后直接走 `--hold`：
      //     12:29:10 失败 → 12:29:18 hold 就绪（8.0s）→ resolve 9179ms
      //     12:33:10 失败 → 12:33:19 hold 就绪（9.0s）→ resolve 10251ms
      //   而启动预热「预热完成 玩偶」留下的 serve host 一直在，取一次
      //   playerContent 只要 1~3 秒 —— 用户点百度线路时就是这 8 秒白等。
      //
      //   只在这一种情形下插入这条快速路径：它的 `playerContent` 与 `--hold` 走
      //   同一个 SpiderPool 实例语义，拿到的地址形态一致，属于「可能成功、失败也
      //   不比原来慢」的重试。
      if (!interactiveScan && _nativeDriveFailed) {
        final warm = await _playViaServe(
          site,
          flag,
          id,
          vipFlags,
          reuseWarm: true,
        );
        if (scanAttempt.cancelled) {
          return PlayResult(url: '', flag: flag, message: '播放已取消');
        }
        if (warm != null) {
          AppLog.i('jar', '原生免转存失败后复用预热 serve host 取链成功 ${site.key}');
          return warm;
        }
        AppLog.i('jar', '预热 serve host 也未取到，退回 --hold ${site.key}');
      }
      // 加固壳的取流地址指向**这个 JVM 自己**（壳内多线程取流服务 / 宿主代理），
      // 所以播放必须在「打完结果后不退出」的常驻进程里跑。
      text = await _invokePlay(
        site,
        flag,
        id,
        vipFlags,
        retryAuth: retryAuth,
        scanAttempt: scanAttempt,
      );
    }
    var result = normalizeSpiderPlay(text, flag);
    if (scanAttempt.cancelled) {
      await _releasePlayHostForAttempt(scanAttempt);
      return PlayResult(url: '', flag: flag, message: '扫码授权已取消');
    }
    // ★ 已绑定却仍收到「还没有配置 XX Cookie / 请先去配置中心」或夸克 download 404：
    // 常驻 JVM 只在 init 读一次 cookie，且 `__puus` 会过期；先按 winbox 的方式刷新会话
    // （夸克 `/member` 补发新的 `__puus`，判定访客时直接清空凭据），再重写 cookie 文件、
    // 重置蜘蛛进程后重试一次。
    final authProvider = _authProviderOf(result, flag: flag);
    if (retryAuth && authProvider != null && !scanAttempt.cancelled) {
      var bound = (driveTokens?.call()[authProvider] ?? '').trim();
      if (bound.isNotEmpty) {
        await refreshDriveSession?.call(authProvider);
        if (scanAttempt.cancelled) {
          await _releasePlayHostForAttempt(scanAttempt);
          return PlayResult(url: '', flag: flag, message: '扫码授权已取消');
        }
        bound = (driveTokens?.call()[authProvider] ?? '').trim();
      }
      if (bound.isNotEmpty) {
        await _resetForDriveChange();
        if (scanAttempt.cancelled) {
          await _releasePlayHostForAttempt(scanAttempt);
          return PlayResult(url: '', flag: flag, message: '扫码授权已取消');
        }
        text = await _invokeWithAowuFallback(
          site,
          'playerContent',
          [flag, id, vipFlags.join(',')],
          hold: true,
          scanAttempt: scanAttempt,
        );
        result = normalizeSpiderPlay(text, flag);
      }
    }
    if (scanAttempt.cancelled) {
      await _releasePlayHostForAttempt(scanAttempt);
      return PlayResult(url: '', flag: flag, message: '扫码授权已取消');
    }
    // ★ 壳只下发 DASH 时的回退（「高中课堂 / 少儿教育」这类 wex 源的常见形态）。
    // 壳的 playerContent 给的是 127.0.0.1:<jvm>/proxy?do=bili&...&type=mpd +
    // application/dash+xml，而内置内核（libmdk + 随包 ffmpeg）只有 dash muxer、
    // 没有 dashdec，MPD 一定播不了。改走官方 playurl?fnval=1 的 durl 单文件 mp4
    // （音轨已在内），这是内核对 mov/mp4 能解的形态。
    //
    // 必须在 _keepPlayHost 之前做：回退成功后壳的常驻进程就没必要再留。
    if (result.url.isNotEmpty &&
        BiliDashFallback.looksLikeShellDash(result.url)) {
      final client = http;
      final fallback = client == null
          ? null
          : await BiliDashFallback.resolve(
              client,
              result.url,
              cookie: (driveTokens?.call()['bili'] ?? '').trim(),
              flag: result.flag.isEmpty ? flag : result.flag,
            );
      if (scanAttempt.cancelled) {
        await _releasePlayHostForAttempt(scanAttempt);
        return PlayResult(url: '', flag: flag, message: '播放已取消');
      }
      if (fallback != null) {
        await _releasePlayHostForAttempt(scanAttempt);
        return fallback;
      }
      AppLog.w(
        'jar',
        'DASH 回退未成功，保留原地址（播放器将报不支持） ${site.key} '
            'flag=$flag url=${redactUrl(result.url)}',
      );
    }
    final host = _playHost;
    if (host != null && result.url.isNotEmpty && host.usedScanDialog) {
      await _rememberPlaybackScanHost(host, sourceKey);
    }
    if (text.trim().isEmpty) {
      await _releasePlayHostForAttempt(scanAttempt);
      return null;
    }
    if (result.url.isEmpty && result.message.trim().isNotEmpty) {
      // 源侧业务失败（如「LIBVIO 播放参数获取失败」）：记下集数 id 与原始提示，
      // 方便判断是壳内解析不到播放参数，还是订阅里的 domain/payload 已过期。
      AppLog.w(
        'jar',
        'playerContent 未取到地址 ${site.key} flag=$flag id=${shorten(id, 100)} '
            'msg=${shorten(result.message, 160)}',
      );
    }
    // ★ 部分加固壳源（如 LIBVIO）只在浏览路径里处理 CDN 的 js-pow 挑战：
    // `f()` 会解挑战并把 `__cdn_verified` 写进蜘蛛实例内存里的 Cookie，而
    // `playerContent` 直接 GET 播放页 —— 全新的 `--hold` 进程没有这份 Cookie，
    // 拿到的是 403 挑战页，于是报「播放参数获取失败」。回退到已经服务过
    // home/detail 的 serve host（同一 SpiderPool 实例、Cookie 还在）再取一次。
    if (!scanAttempt.cancelled &&
        result.url.isEmpty &&
        result.message.trim().isNotEmpty &&
        _looksLikeCdnChallengeFailure(result.message)) {
      AppLog.w('jar', '播放参数为空，回退专用 serve host 重试 ${site.key} flag=$flag');
      await _releasePlayHostForAttempt(scanAttempt);
      final fallback = await _playViaServe(site, flag, id, vipFlags);
      if (scanAttempt.cancelled) {
        return PlayResult(url: '', flag: flag, message: '播放已取消');
      }
      if (fallback != null) {
        _servePlaySites.add(site.key);
        return fallback;
      }
      if (result.url.isEmpty) {
        final quarkFallback = await _resolveNativeQuarkFallback(flag, id);
        if (scanAttempt.cancelled) {
          return PlayResult(url: '', flag: flag, message: '播放已取消');
        }
        if (quarkFallback != null) return quarkFallback;
      }
      return result;
    }
    if (host != null) {
      if (result.url.isNotEmpty && result.url.contains('127.0.0.1')) {
        // 宿主网盘路由优先交给本地中继（桌面端 JVM 不提供 do=pan）。
        final relayUrl = _relayHostProxyUrl(result.url);
        if (relayUrl != null) {
          _keepPlayHost(host);
          return PlayResult(
            url: relayUrl,
            parse: result.parse,
            playUrl: result.playUrl,
            flag: result.flag,
            headers: result.headers,
            message: result.message,
          );
        }
        // 宿主代理形态（9978 / -1）按本 JVM 的实际端口对齐；壳内端口原样保留。
        // 壳的 thread/chunk 会被服务端夹到 1..10，壳却常发 16/32，白丢并发。
        final url = tuneChunkUrl(rewriteLocalProxy(result.url, host.proxyPort));
        _keepPlayHost(host);
        return PlayResult(
          url: url,
          parse: result.parse,
          playUrl: result.playUrl,
          flag: result.flag,
          headers: result.headers,
          message: result.message,
        );
      }
      await _releasePlayHostForAttempt(scanAttempt);
    }
    // 一次性进程（没有常驻 host）返回 /chunk、/proxy 这类本机取流地址时，进程退出后
    // 地址必然失效（播放器只会报 invalid or unsupported media）；不要把它交给播放器。
    if (result.url.isNotEmpty && _isDeadLocalPlayUrl(result.url)) {
      // 宿主网盘路由（`/proxy?do=pan…`）在桌面端由本地中继实现：改指中继而不是丢弃。
      final relayUrl = _relayHostProxyUrl(result.url);
      if (relayUrl != null) {
        AppLog.i('jar', '宿主网盘路由改走中继 ${shorten(relayUrl, 120)}');
        return PlayResult(
          url: relayUrl,
          parse: result.parse,
          playUrl: result.playUrl,
          flag: result.flag,
          headers: result.headers,
          message: result.message,
        );
      }
      return PlayResult(
        url: '',
        flag: result.flag,
        message: '取流进程未能常驻，播放地址已失效，请重试一次',
      );
    }
    return result;
  }

  /// `127.0.0.1:<JVM 端口>/proxy?do=…` → 本地中继的同路由地址。
  ///
  /// 桌面端没有原 App 的宿主取流进程，但中继已经实现了 `do=pan/do=proxy`，
  /// 只要把端口换成中继端口即可继续播放。
  ///
  /// 中继不认识的宿主路由（`do=bili` / `do=biliys` / `do=ali` / `do=czspp` …）
  /// 不能在这里放行：中继只会回 400，播放器拿到 400 仍然是「打不开」。
  /// 这类地址只有**产出它的那个 JVM**能解，必须走常驻 host 的 `_jvmProxyPort`。
  String? _relayHostProxyUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.path != '/proxy') return null;
    final doValue = (uri.queryParameters['do'] ?? '').toLowerCase();
    if (doValue != 'pan' &&
        doValue != 'proxy' &&
        doValue != 'url' &&
        doValue != 'img') {
      return null;
    }
    final relay = LocalRelay.instance;
    if (!relay.running) return null;
    return Uri.parse('${relay.baseUrl}/proxy')
        .replace(queryParameters: uri.queryParameters)
        .toString();
  }

  /// 播放回退：起一只**专用** serve host 来取链。
  ///
  /// 浏览池里的实例可能已经跑了几十分钟，`__cdn_verified` 会过期；而且
  /// `homeContent` 有时会命中实例内缓存，不再下发新的 set-cookie。新实例的
  /// `init` 会重新解挑战，`homeContent` 再把 `__cdn_verified` 吸收进实例 Cookie，
  /// 这样 `playerContent` 才能拿到真正的播放页而不是 403 挑战页。
  ///
  /// [reuseWarm] 为 true 时**不新起进程**，直接用浏览池里已有的预热 host
  /// （池 key 不带时间戳后缀）。这是「原生免转存已失败」时的一条快路径：
  /// 冷启一只 JVM 实测要 8 秒，而复用预热 host 只要 1~3 秒。代价是那只实例的
  /// `__cdn_verified` 可能已过期 —— 所以取不到时仍然返回 null，让调用方照常
  /// 退回 `--hold`，总耗时不会比原来更差。
  /// 直接取一只**已在池里、空闲的** serve host，不发起任何调用。
  ///
  /// 为什么不再跑一次 `homeContent`：复预热 host 的目的是拿它的
  /// `SpiderPool` 实例（里面已经有解过挑战的 Cookie），那只 JVM 是启动预热时
  /// 建好的。为了拿到它的引用再调一次 `homeContent` 纯属白跑 ——
  /// 实测（2026-11-17 13:50）两次百度取链里，这一步分别花了 3.6 秒和 5.9 秒：
  ///
  /// ```
  /// 13:50:42.752  -7 失败                       ← 原生解链 1.3s
  /// 13:50:48.639  播放回退专用 host pid=51208   ← homeContent 白跑 5.9s
  /// 13:50:51.913  取链成功  resolve=10419ms
  /// ```
  ///
  /// 池 key 形如 `<jarKey>|<payload>.jar[|shim][|<后缀>]`，`jarKey` 是 jar 缓存名。
  /// 只挑 `inflight == 0` 的：忙的那只派过去要排队，不如没有。
  JarServeHost? _pickWarmServeHost(
    String jarKey, {
    bool alistLoginProfile = false,
  }) {
    JarServeHost? best;
    for (final entry in _servePools.entries) {
      if (!servePoolKeyMatchesJarProfile(
        poolKey: entry.key,
        jarKey: jarKey,
        alistLoginProfile: alistLoginProfile,
      )) {
        continue;
      }
      for (final host in entry.value) {
        if (!host.alive || host.inflight != 0) continue;
        // 多个候选时优先带宿主代理端口的（壳的 /chunk 依赖它）。
        if (best == null || (host.proxyPort > 0 && best.proxyPort <= 0)) {
          best = host;
        }
      }
    }
    return best;
  }

  /// 播放初始化超时后的「换路重取」：**跳过原生免转存**，强制走 serve host 的 `/chunk`。
  ///
  /// ★ 为什么要这条路径（2026-11-17 17:13:31 实测，玩偶「嫁金钗」[6.0GB]E08.mkv）：
  ///
  ///   夸克直链（`dl-pc-zb.drive.quark.cn`）交给 fvp/libmdk 后，它从 0 开始按
  ///   32MB 步长**纯顺序**读：
  ///
  ///   ```
  ///   17:13:31  开始打开
  ///   17:13:31  Range bytes=0-            → 0-8388607      206
  ///   17:13:33  Range bytes=8388608-      → 8388608-41943039
  ///   17:13:38  Range bytes=41943040-     → …
  ///   17:13:44 / 17:13:50 / 17:13:56  继续 +32MB
  ///   17:13:56  打开失败 TimeoutException after 0:00:25
  ///   ```
  ///
  ///   25 秒只走到 142MB / 6422MB，而且**一次也没有请求文件尾部** ——
  ///   mkv 的 Cues 索引在 6.42GB 处，读不到索引就只能一直顺扫，永远等不到首帧。
  ///   同一部剧同一码率的「叫金钗 DV」线路走 JVM 的 `/chunk`：
  ///   `17:14:28 开始 → 17:14:30 就绪 initialize=2298ms`。
  ///
  ///   既然同一份数据经 serve host 就能秒开，这条直链超时后最有价值的补救
  ///   不是「再直连一次」，而是「换 serve host 取链」。所以这里单独开一个
  ///   入口：不碰 [_resolveNativeDrivePlay]，直接 `playerContent`。
  Future<PlayResult?> replayViaServe(
    SourceBean site,
    String flag,
    String id, {
    List<String> vipFlags = const [],
  }) async {
    if (!site.isJarSpider) return null;
    await _releasePlayHost();
    AppLog.i('jar', '直链播放失败，改用 serve host 重新取链 ${site.key} flag=$flag');
    // 先复用浏览池里预热的 host（1~3 秒），没有再新起专用 host。
    final warm = await _playViaServe(site, flag, id, vipFlags, reuseWarm: true);
    if (warm != null) return warm;
    return _playViaServe(site, flag, id, vipFlags);
  }

  Future<PlayResult?> _playViaServe(
    SourceBean site,
    String flag,
    String id,
    List<String> vipFlags, {
    bool reuseWarm = false,
  }) async {
    JarServeHost? host;
    String? hostKey;
    void capture(JarServeHost h, String k) {
      if (!h.alive) return;
      host = h;
      hostKey = k;
    }

    if (reuseWarm) {
      // 先试「直接拿池里的空闲 host」：零调用、零等待。
      // 池 key 已经按「是否 AList 登录档」隔离，这里必须带上同一档位，
      // 否则 AList 站永远挑不到自己那一档的 host（硬编码 false 时是死分支）。
      final raw = await acquireJar(site);
      final jarKey = p.basenameWithoutExtension(raw.path);
      final warm = _pickWarmServeHost(
        jarKey,
        alistLoginProfile: _usesAListLoginPool(site),
      );
      if (warm != null) {
        AppLog.i(
          'jar',
          '复用池内空闲 host pid=${warm.pid} proxy=${warm.proxyPort} '
              '（跳过 homeContent）',
        );
        host = warm;
        for (final entry in _servePools.entries) {
          if (entry.value.contains(warm)) {
            hostKey = entry.key;
            break;
          }
        }
      }
    }

    final suffix = reuseWarm
        ? null
        : '|play-${DateTime.now().microsecondsSinceEpoch}';
    var borrowed = false;
    try {
      // 只有没直接拿到 pool 里的 host 时才靠 homeContent 去建 / 找一只。
      if (host == null) {
        await _invokeWithAowuFallback(
          site,
          'homeContent',
          const [],
          hold: false,
          servePoolSuffix: suffix,
          serveHostListener: capture,
        );
      } else {
        borrowed = true;
      }
      final current = host;
      if (current == null || !current.alive) return null;
      AppLog.i('jar', '播放回退专用 host pid=${current.pid} key=$hostKey');
      final text = await _callServeHost(current, site, 'playerContent', [
        flag,
        id,
        vipFlags.join(','),
      ]);
      final result = normalizeSpiderPlay(text, flag);
      if (result.url.isNotEmpty) {
        return _pinServePlayResult(result, host, hostKey, borrowed: borrowed);
      }
      AppLog.w(
        'jar',
        '播放回退专用 host 仍失败 ${site.key} flag=$flag '
            'msg=${shorten(result.message, 160)}',
      );
      return null;
    } on SourceException catch (e) {
      AppLog.w(
        'jar',
        '播放回退专用 host 失败 ${site.key} flag=$flag: ${shorten(e.message, 160)}',
      );
      return null;
    }
  }

  /// 回退结果若是本机取流地址，把 serve host pin 到播放结束；远端直链则不用留进程。
  PlayResult? _pinServePlayResult(
    PlayResult result,
    JarServeHost? host,
    String? hostKey, {
    bool borrowed = false,
  }) {
    final local =
        result.url.contains('127.0.0.1') || result.url.contains('localhost');
    if (!local) return result;
    // 没有常驻 host 的本机地址（一次性进程返回的 /chunk、/proxy）必然已失效。
    if (host == null || hostKey == null || !host.alive) return null;
    final url = tuneChunkUrl(rewriteLocalProxy(result.url, host.proxyPort));
    _keepPlayServeHost(host, hostKey, borrowed: borrowed);
    AppLog.i(
      'jar',
      '播放回退 serve host 成功 pid=${host.pid} proxy=${host.proxyPort} '
          'url=${redactUrl(url)}',
    );
    return PlayResult(
      url: url,
      parse: result.parse,
      playUrl: result.playUrl,
      flag: result.flag,
      headers: result.headers,
      message: result.message,
    );
  }

  /// 在指定 serve host 上直接调一次蜘蛛方法（复用它的 SpiderPool 实例与 Cookie）。
  Future<String> _callServeHost(
    JarServeHost host,
    SourceBean site,
    String method,
    List<String> args,
  ) async {
    final ext = enrichSpiderExt(site.ext, driveTokens?.call() ?? const {});
    ServeReply reply;
    try {
      reply = await host.call(
        className: _className(site),
        method: method,
        args: [ext, ...args],
        timeout: Duration(seconds: site.timeout + 120),
      );
    } on ServeHostException catch (e) {
      throw SourceException('常驻蜘蛛调用失败：${e.message}');
    }
    if (!reply.ok) {
      throw SourceException(await _errorText(reply.data, host.errorTail));
    }
    return reply.data.trim();
  }

  /// 消息是否像「播放页被 CDN 挑战拦下」：这类失败可以换有会话的 serve host 重试。
  bool _looksLikeCdnChallengeFailure(String message) {
    return message.contains('播放参数获取失败') ||
        message.contains('解析参数获取失败') ||
        message.contains('验证跳转') ||
        message.contains('__cdn') ||
        message.contains('人机验证') ||
        message.contains('请先完成验证');
  }

  /// 播放取链：失败若是「网盘接口没返回数据」这类登录态问题，刷新会话后重试一次。
  ///
  /// 加固壳的 playerContent 抛 `JSONException: JSONObject["data"] not found`
  /// 时通常不是壳不兼容，而是夸克/UC 的分享接口返回了错误（分享失效 / `__puus` 过期）。
  /// 不能把它当成 payload 崩溃丢掉，否则整个会话都会退化到一次性进程（地址随即失效）。
  Future<String> _invokePlay(
    SourceBean site,
    String flag,
    String id,
    List<String> vipFlags, {
    required bool retryAuth,
    required _PlaybackScanAttempt scanAttempt,
  }) async {
    try {
      return await _invokeWithAowuFallback(
        site,
        'playerContent',
        [flag, id, vipFlags.join(',')],
        hold: true,
        scanAttempt: scanAttempt,
      );
    } on SourceException catch (e) {
      if (scanAttempt.cancelled) rethrow;
      final provider = _driveProviderFromFlag(flag);
      if (!retryAuth ||
          provider == null ||
          !_looksLikeDriveApiError(e.message)) {
        rethrow;
      }
      final bound = (driveTokens?.call()[provider] ?? '').trim();
      if (bound.isEmpty) rethrow;
      AppLog.w(
        'jar',
        'playerContent 失败，刷新 $provider 登录态后重试: ${shorten(e.message, 200)}',
      );
      await refreshDriveSession?.call(provider);
      if (scanAttempt.cancelled) {
        throw SourceException('扫码授权已取消');
      }
      await _resetForDriveChange();
      if (scanAttempt.cancelled) {
        throw SourceException('扫码授权已取消');
      }
      try {
        return await _invokeWithAowuFallback(
          site,
          'playerContent',
          [flag, id, vipFlags.join(',')],
          hold: true,
          scanAttempt: scanAttempt,
        );
      } catch (retryError, stack) {
        AppLog.e('jar', '刷新 $provider 登录态后重试仍失败', retryError, stack);
        rethrow;
      }
    }
  }

  bool _looksLikeDriveApiError(String message) {
    return message.contains('JSONObject["data"] not found') ||
        message.contains('JSONException') ||
        message.contains('shareInfo') ||
        message.contains('转存失败');
  }

  String? _driveProviderFromFlag(String flag) {
    final lower = flag.toLowerCase();
    if (flag.contains('夸克') || lower.contains('quark')) return 'quark';
    if (flag.contains('UC') || lower.contains('uc')) return 'uc';
    if (flag.contains('百度') || lower.contains('baidu')) return 'baidu';
    if (_looksLikeBiliFlag(flag)) return 'bili';
    if (RegExp(r'(^|[^0-9])115([^0-9]|$)').hasMatch(flag)) return '115';
    if (flag.contains('迅雷') ||
        lower.contains('xunlei') ||
        lower.contains('thunder')) {
      return 'thunder';
    }
    if (flag.contains('光鸭') ||
        flag.contains('光雅') ||
        lower.contains('guangya')) {
      return 'guangya';
    }
    return null;
  }

  static bool _looksLikeBiliFlag(String flag) => looksLikeBiliFlag(flag);

  bool _isDeadLocalPlayUrl(String url) {
    final lower = url.toLowerCase();
    if (!lower.contains('127.0.0.1') && !lower.contains('localhost')) {
      return false;
    }
    return lower.contains('/chunk') || lower.contains('/proxy');
  }

  /// 调用蜘蛛的 liveContent(url)，返回直播订阅原文。
  Future<String> live(SourceBean site, String url) async {
    final text = await _invokeWithAowuFallback(site, 'liveContent', [url]);
    _throwIfError(text);
    return text;
  }

  /// 调用蜘蛛的 `action(action)`（TVBox 配置中心 / 扫码登录入口），返回原始 JSON。
  Future<String> action(SourceBean site, String action) async {
    final text = await _invokeWithAowuFallback(site, 'action', [action]);
    _throwIfError(text);
    // 原始返回单独记一行：上层只打 web/msg 是否解析出来，壳返回空 / 非 JSON /
    // web.url 不是 http(s) 时从这里能直接看出蜘蛛到底回了什么。
    AppLog.i(
      'jar',
      'action 原文 key=${site.key} action=$action len=${text.length} '
          'body=${shorten(text.trim(), 300)}',
    );
    return text;
  }

  /// 一次 `action` 调用的完整结果（安卓原生链路用）。
  ///
  /// 安卓端蜘蛛自己弹原生 Android 对话框（TVBox / FongMi 语义），宿主必须知道
  /// 它到底弹没弹，否则会把自己的自绘面板再叠一层上去。桌面端由 stub 捕获对话框
  /// → Flutter 渲染，用不到这些标记，按「实现了 action、没弹原生框」返回。
  Future<JarActionOutcome> actionOutcome(SourceBean site, String action) async {
    final text = await this.action(site, action);
    return JarActionOutcome(text: text, hasAction: true, dialogShown: false);
  }

  /// 以「常驻 + 对话框」方式跑一次 action（配置中心原生弹窗）。
  ///
  /// aowu / wex 的配置中心不走 `Result.web`，而是弹原生 Android 对话框；桌面端由
  /// stub 捕获视图树 → 事件推给 Dart（[SpiderDialogEvent]）→ Flutter 渲染 → 用户操作
  /// 经 [JarDialogSession] 回传宿主。action 本身很快返回，对话框在之后异步弹出，所以
  /// 必须用 hold 常驻进程，交互结束才关闭。
  Future<JarDialogSession> actionDialogSession(
    SourceBean site,
    String action,
  ) async {
    JarDialogSession? session;
    try {
      final text = await _invokeWithAowuFallback(
        site,
        'action',
        [action],
        hold: true,
        onActionHost: (host, result) {
          session = JarDialogSession(
            host,
            result,
            reloadLoginList: Platform.isWindows && action == 'LoginShow'
                ? () => actionDialogSession(site, action)
                : null,
          )..start();
        },
      );
      _throwIfError(text);
      return session ?? (throw SourceException('配置中心对话框进程未就绪'));
    } catch (_) {
      await session?.close();
      rethrow;
    }
  }

  /// 播放结束/切集时释放常驻取流进程（应用退出时 stdin 关闭，子进程也会自行退出）。
  Future<void> stopPlayback() {
    _playQueueGeneration++;
    _activePlaybackScanAttempt?.cancelled = true;
    return _releasePlayHost();
  }

  /// 正在预热的 `/chunk` 地址：同一地址并发点击外部播放器时只发一次探针。
  final Map<String, Future<bool>> _chunkWarmups = {};

  /// 是否是壳内自带取流服务的本机 `/chunk` 地址。
  static bool isLocalChunkPlayUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme.toLowerCase() != 'http') return false;
    final host = uri.host.toLowerCase();
    if (host != '127.0.0.1' && host != 'localhost') return false;
    return uri.path == '/chunk';
  }

  /// 把壳给的 `/chunk` 地址按实测最优的 `thread` / `chunk` 重写。
  ///
  /// 加固壳自己决定并发与分片大小，写死在 `MyPan$*MineProvider`：
  /// 会员 `thread=32 / chunk=64(KB)`，非会员 `thread=16 / chunk=512`。
  /// 而服务端（`merge.j.c`）把 thread 夹到 [1,10]、chunk 当 KB 用 ——
  /// 壳发 16/32 都被砍成 10，白白浪费并发；chunk=64KB 更是过小。
  ///
  /// 实测同一夸克直链（thread 固定 10，chunk 按 KB）：
  ///   256 -> 6.8 MB/s · 512 -> 13.0 · 1024 -> 19.1 · 2048 -> 25.9 · 4096 -> 17.0
  ///
  /// 只改 `thread` / `chunk` 两个参数，其余（id、签名等）**按原始字节保留**。
  /// 不能用 `Uri.replace(queryParameters:)` 重建：它会重新编码其它参数
  /// （实测 `sign=a/b+c=` 会变成 `a%2Fb+c%3D`），壳若对原始 query 验签会直接播不了。
  /// 不是本机 `/chunk` 或缺少 `chunk` 参数时原样返回。
  static String tuneChunkUrl(String url) {
    if (!isLocalChunkPlayUrl(url)) return url;
    final trimmed = url.trim();
    final qIndex = trimmed.indexOf('?');
    if (qIndex < 0) return url;
    final hashIndex = trimmed.indexOf('#', qIndex + 1);
    final query = hashIndex < 0
        ? trimmed.substring(qIndex + 1)
        : trimmed.substring(qIndex + 1, hashIndex);
    if (query.isEmpty) return url;
    final parts = query.split('&');
    var hasChunk = false;
    var hasThread = false;
    for (var i = 0; i < parts.length; i++) {
      final pair = parts[i];
      final eq = pair.indexOf('=');
      final key = eq < 0 ? pair : pair.substring(0, eq);
      if (key == 'chunk') {
        hasChunk = true;
        parts[i] = 'chunk=$_chunkKb';
      } else if (key == 'thread') {
        hasThread = true;
        parts[i] = 'thread=$_chunkThreads';
      }
    }
    // 没有 chunk 参数说明不是这套壳的 /chunk 形态，不动。
    if (!hasChunk) return url;
    if (!hasThread) parts.add('thread=$_chunkThreads');
    final suffix = hashIndex < 0 ? '' : trimmed.substring(hashIndex);
    return '${trimmed.substring(0, qIndex + 1)}${parts.join('&')}$suffix';
  }

  /// 服务端把 thread 夹到 1..10，直接给上限。
  static const int _chunkThreads = 10;

  /// 分片大小（KB）：实测 2MB 最快（见 tuneChunkUrl 注释里的对照表）。
  static const int _chunkKb = 2048;

  /// 把 `/chunk` 地址先打一次 Range 探针再交给外部播放器。
  ///
  /// 壳内的 Java 取流服务对**每个首次访问**都会同步完成一次上游取链
  /// （`j.f.k()` 0-1023 字节请求），完成后才把会话登记到 `ConcurrentHashMap`；
  /// 没有登记期间来的并发请求会各自新建会话，而登记时又 `put` + `shutdownNow`
  /// 掉前一个。PotPlayer 打开 URL 时会连开 5~6 条探针连接，正好踩中这个竞态：
  /// 前几条被后一条杀掉，播放器只看到断流，表现就是「一直加载中」。
  /// 先在这里做完一次，会话已登记，之后播放器的探针都会直接复用。
  Future<bool> warmUpLocalPlayUrl(
    String url, {
    Duration timeout = const Duration(seconds: 20),
  }) {
    final target = url.trim();
    if (!isLocalChunkPlayUrl(target)) return Future.value(true);
    final existing = _chunkWarmups[target];
    if (existing != null) return existing;
    final future = _warmUpLocalPlayUrl(target, timeout);
    _chunkWarmups[target] = future;
    return future.whenComplete(() => _chunkWarmups.remove(target));
  }

  Future<bool> _warmUpLocalPlayUrl(String url, Duration timeout) async {
    final uri = Uri.parse(url);
    final port = uri.hasPort ? uri.port : 80;
    final path = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
    final sw = Stopwatch()..start();
    Socket? socket;
    try {
      socket = await Socket.connect(
        uri.host,
        port,
        timeout: const Duration(seconds: 8),
      );
      // 不用 HttpClient：壳的响应会带两条相同的 Content-Length，
      // dart:io 的解析器会直接抛 HttpException，探针本身也会失败。
      socket.write(
        'GET $path HTTP/1.1\r\n'
        'Host: ${uri.host}:$port\r\n'
        'User-Agent: MisaTV\r\n'
        'Accept: */*\r\n'
        'Accept-Encoding: identity\r\n'
        'Range: bytes=0-1023\r\n'
        'Connection: close\r\n\r\n',
      );
      await socket.flush();

      final completer = Completer<bool>();
      final head = <int>[];
      var status = 0;
      var headersDone = false;
      void finish(bool ok) {
        if (!completer.isCompleted) completer.complete(ok);
      }

      socket.listen(
        (data) {
          if (headersDone) return;
          head.addAll(data);
          final end = _headerEndIndex(head);
          if (end < 0) return;
          headersDone = true;
          final text = String.fromCharCodes(head.sublist(0, end));
          final match = RegExp(r'HTTP/1\.[01]\s+(\d{3})').firstMatch(text);
          status = int.tryParse(match?.group(1) ?? '') ?? 0;
          finish(status > 0 && status < 400);
        },
        onError: (Object _) => finish(false),
        onDone: () => finish(status > 0 && status < 400),
        cancelOnError: true,
      );
      final ok = await completer.future.timeout(
        timeout,
        onTimeout: () => false,
      );
      AppLog.i(
        'jar',
        '/chunk 预热${ok ? '成功' : '失败'} status=$status '
            '${sw.elapsedMilliseconds}ms ${redactUrl(url)}',
      );
      return ok;
    } catch (e) {
      AppLog.w('jar', '/chunk 预热失败 ${sw.elapsedMilliseconds}ms', e);
      return false;
    } finally {
      try {
        await socket?.close();
      } catch (_) {
        // 探针连接关闭失败不影响播放
      }
    }
  }

  static int _headerEndIndex(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  /// 把播放交给外部播放器（Yaozhi MPV / PotPlayer 等）后继续保活取流 JVM。
  ///
  /// 本机 `/chunk` 地址由这只 JVM 的内存服务提供：内置播放器页一 dispose 就
  /// `stopPlayback`，外部播放器随后取流只能拿到 404。这里把回收时间延长到
  /// 6 小时（足够覆盖长片），由下一次 `play()` 或应用退出时释放。
  void holdPlaybackForExternal() {
    if (_playHost == null && _playServeHost == null) return;
    _playReaper?.cancel();
    if (_playHost != null && identical(_playHost, _scanHost)) {
      _playReaper = null;
      return;
    }
    _playReaper = Timer(const Duration(hours: 6), () {
      unawaited(_releasePlayHost());
    });
    AppLog.i('jar', '播放已交给外部播放器，取流 JVM 保持运行');
  }

  /// 网盘凭据变更（登录 / 刷新 / 判定访客）后让常驻进程重新 init，
  /// 否则旧 JVM 会一直用启动时读到的旧 Cookie。
  Future<void> resetDriveState() => _resetForDriveChange();

  /// 代理配置变更：常驻 JVM 只在启动时读 `-Dhttp.proxyHost`，必须重开进程池。
  Future<void> resetForNetworkChange() async {
    AppLog.i('jar', '代理配置变更：释放常驻取流/浏览进程');
    await _resetForDriveChange();
  }

  /// 应用退出：直接结束常驻取流 / 浏览进程，不等 JVM 自己退。
  Future<void> shutdown() async {
    _playQueueGeneration++;
    _activePlaybackScanAttempt?.cancelled = true;
    _playReaper?.cancel();
    _playReaper = null;
    _scanReaper?.cancel();
    _scanReaper = null;
    final host = _playHost;
    _playHost = null;
    final pendingHost = _pendingPlayHost;
    _pendingPlayHost = null;
    final scanHost = _scanHost;
    _scanHost = null;
    _scanSourceKey = null;
    final pendingScanHost = _pendingScanHost;
    _pendingScanHost = null;
    final playServe = _playServeHost;
    _playServeHost = null;
    _playServeKey = null;
    for (final timer in _serveIdleTimers.values) {
      timer.cancel();
    }
    _serveIdleTimers.clear();
    final hosts = [for (final pool in _servePools.values) ...pool];
    _servePools.clear();
    _serveStarting.clear();
    _serveHostSeq.clear();
    if (playServe != null && !hosts.contains(playServe)) {
      hosts.add(playServe);
    }
    await Future.wait([
      if (host != null) host.killNow(),
      if (pendingHost != null && !identical(pendingHost, host))
        pendingHost.killNow(),
      if (scanHost != null && !identical(scanHost, host)) scanHost.killNow(),
      if (pendingScanHost != null &&
          !identical(pendingScanHost, host) &&
          !identical(pendingScanHost, scanHost))
        pendingScanHost.killNow(),
      for (final item in hosts) item.killNow(),
    ]);
  }

  void _keepPlayHost(JarSpiderHost host) {
    _playReaper?.cancel();
    _playReaper = null;
    _playHost = host;
    if (identical(host, _scanHost)) return;
    // 兜底：播放器异常未回调时，最多留 2 小时
    _playReaper = Timer(const Duration(hours: 2), () {
      unawaited(_releasePlayHost());
    });
  }

  Future<void> _rememberPlaybackScanHost(
    JarSpiderHost host,
    String sourceKey,
  ) async {
    if (!host.alive || !host.usedScanDialog) return;
    final previous = _scanHost;
    _scanReaper?.cancel();
    _scanReaper = null;
    _scanHost = host;
    _scanSourceKey = sourceKey;
    if (previous != null && !identical(previous, host)) {
      await previous.close();
    }
  }

  void _scheduleScanHostReaper(JarSpiderHost host) {
    if (!identical(_scanHost, host) ||
        identical(_playHost, host) ||
        identical(_pendingScanHost, host)) {
      return;
    }
    _scanReaper?.cancel();
    _scanReaper = Timer(const Duration(hours: 2), () {
      unawaited(_releaseScanHost(expected: host));
    });
  }

  Future<void> _releaseScanHost({JarSpiderHost? expected}) async {
    final host = _scanHost;
    if (host == null || (expected != null && !identical(host, expected))) {
      return;
    }
    _scanReaper?.cancel();
    _scanReaper = null;
    _scanHost = null;
    _scanSourceKey = null;
    if (identical(_playHost, host)) {
      _playReaper?.cancel();
      _playReaper = null;
      _playHost = null;
    }
    if (identical(_pendingScanHost, host)) _pendingScanHost = null;
    if (identical(_pendingPlayHost, host)) _pendingPlayHost = null;
    await host.close();
  }

  /// 回退到 serve host 取流成功后 pin 住它：壳内取流服务就在这只 JVM 里，
  /// 提前回收会让 `/chunk` 地址立刻失效。
  ///
  /// [borrowed] 为 true 表示这只 host 是从**浏览池借来的预热进程**：
  /// 播放结束时只解除 pin，不杀进程（它还要继续给搜索 / 详情页服务）。
  void _keepPlayServeHost(
    JarServeHost host,
    String key, {
    bool borrowed = false,
  }) {
    _playServeHost = host;
    _playServeKey = key;
    _playServeBorrowed = borrowed;
    _playReaper?.cancel();
    _playReaper = Timer(const Duration(hours: 2), () {
      unawaited(_releasePlayHost());
    });
  }

  Future<void> _disposePlayServeHost(
    JarServeHost? host,
    String? key,
    bool borrowed,
  ) async {
    if (host == null || key == null) return;
    if (borrowed) {
      // 借来的：留在池里，重置空闲计时器交给正常淘汰。
      if (_servePools.containsKey(key)) _touchServe(key);
      return;
    }
    final pool = _servePools[key];
    if (pool != null) {
      pool.remove(host);
      if (pool.isEmpty) {
        _servePools.remove(key);
        _serveIdleTimers.remove(key)?.cancel();
      } else {
        _touchServe(key);
      }
    }
    await host.close();
  }

  Future<void> _releasePlayHost({bool preserveScanHost = true}) async {
    _playReaper?.cancel();
    _playReaper = null;
    final host = _playHost;
    _playHost = null;
    final pendingHost = _pendingPlayHost;
    _pendingPlayHost = null;
    final pendingScanHost = _pendingScanHost;
    _pendingScanHost = null;
    final playServe = _playServeHost;
    final playServeKey = _playServeKey;
    final playServeBorrowed = _playServeBorrowed;
    _playServeHost = null;
    _playServeKey = null;
    _playServeBorrowed = false;
    if (pendingScanHost != null) {
      await _releaseScanHost(expected: pendingScanHost);
    }
    if (host != null && identical(host, _scanHost) && preserveScanHost) {
      _scheduleScanHostReaper(host);
    } else if (host != null) {
      if (identical(host, _scanHost)) {
        await _releaseScanHost(expected: host);
      } else {
        await host.close();
      }
    }
    if (pendingHost != null &&
        !identical(pendingHost, host) &&
        !identical(pendingHost, pendingScanHost)) {
      await pendingHost.close();
    }
    if (pendingScanHost == null &&
        host != null &&
        identical(host, _scanHost) &&
        !preserveScanHost) {
      await _releaseScanHost(expected: host);
    }
    await _disposePlayServeHost(playServe, playServeKey, playServeBorrowed);
  }

  Future<void> _releasePlayHostForAttempt(_PlaybackScanAttempt? attempt) async {
    if (attempt != null && !identical(_activePlaybackScanAttempt, attempt)) {
      return;
    }
    await _releasePlayHost(preserveScanHost: !(attempt?.cancelled ?? false));
  }

  /// 播放结果里的「缺少网盘凭据 / 网盘接口失效」提示 → provider（已绑定才重试）。
  String? _authProviderOf(PlayResult result, {String flag = ''}) {
    if (result.url.trim().isNotEmpty) return null;
    final message = result.message.trim();
    if (message.isEmpty) return null;
    final lower = message.toLowerCase();
    // 夸克 download 接口 404：常驻 JVM 的 flush 可能把好 cookie 降级成访客态，
    // 换一只 JVM 重读种子 cookie 后重解析往往能恢复（分享真的失效时也就多试一次）。
    final quarkDownload404 =
        (message.contains('夸克') || lower.contains('quark')) &&
        (message.contains('HTTP 404') || lower.contains('http 404')) &&
        (message.contains('download') || message.contains('下载'));
    if (quarkDownload404) return 'quark';
    // JSONObject["data"] not found 这类「网盘接口返回缺字段」：优先按播放线路名
    // 判断网盘商（蜘蛛的报错本身往往不带「夸克」二字），刷新会话后重试一次。
    if (_looksLikeDriveApiError(message)) {
      return _driveProviderFromFlag(flag) ?? _driveProviderFromMessage(message);
    }
    final authLike =
        message.contains('登录') ||
        message.contains('配置中心') ||
        message.contains('Cookie') ||
        lower.contains('cookie') ||
        lower.contains('(auth)');
    if (!authLike) return null;
    // 蜘蛛的报错往往不带网盘名（如「获取失败：账号未登录或 Cookie 已失效」），
    // 这时按线路名兜底，否则哔哩 / 115 的「刷新会话后重试」永远触发不到。
    return _driveProviderFromMessage(message) ?? _driveProviderFromFlag(flag);
  }

  String? _driveProviderFromMessage(String message) {
    final lower = message.toLowerCase();
    if (message.contains('夸克') || lower.contains('quark')) return 'quark';
    if (message.contains('百度') || lower.contains('baidu')) return 'baidu';
    if (message.contains('115')) return '115';
    if (_looksLikeBiliFlag(message)) return 'bili';
    if (message.contains('UC') ||
        lower.contains('ucpan') ||
        lower.contains('[uc]')) {
      return 'uc';
    }
    return null;
  }

  /// 网盘凭据变更后重置蜘蛛进程：常驻 JVM 的 prefs 种子只在启动时读一次，
  /// 不换进程就会一直用「绑定前」的空值（表现：已登录仍提示去配置中心）。
  Future<void> _resetForDriveChange() async {
    _playQueueGeneration++;
    AppLog.i('jar', '网盘凭据变更：释放常驻取流/浏览进程');
    await _releasePlayHost(preserveScanHost: false);
    await _releaseScanHost();
    for (final key in _servePools.keys.toList()) {
      await _closeServePool(key);
    }
  }

  // ---------------------------------------------------------------------------
  // jar 取件 / dex 转换
  // ---------------------------------------------------------------------------

  /// `jar` 字段形如 `https://…jar;md5;abc123`，也允许只给 URL。
  String _jarUrlOf(SourceBean site) {
    final raw = site.jar.trim().isNotEmpty ? site.jar.trim() : globalJar.trim();
    if (raw.isEmpty) return '';
    return raw.split(';').first.trim();
  }

  /// TVBox 约定：`csp_Xxx` → `com.github.catvod.spider.Xxx`，其余按全类名/补包名。
  String _className(SourceBean site) {
    var api = site.api.trim();
    final q = api.indexOf('?');
    if (q >= 0) api = api.substring(0, q);
    if (api.startsWith('csp_')) {
      return 'com.github.catvod.spider.${api.substring(4)}';
    }
    if (api.contains('.')) return api;
    return 'com.github.catvod.spider.$api';
  }

  Future<Directory> _cacheDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'jvm_cache'));
    dir.createSync(recursive: true);
    return dir;
  }

  /// 加固壳的后台线程偶发把 JVM 拖崩：`hs_err` 落到缓存目录，别散落在安装目录。
  Future<String> _jvmErrorFile() async {
    final dir = Directory(p.join((await _cacheDir()).path, 'crash'));
    dir.createSync(recursive: true);
    return '-XX:ErrorFile=${p.join(dir.path, 'hs_err_%p.log')}';
  }

  /// 配置里引用到的所有 JAR 缓存键：优先订阅声明的 md5，否则用 URL 的 md5。
  Set<String> jarKeysOf(SiteConfig config) => _jarSpecs(config).keys.toSet();

  Map<String, JarCacheSpec> _jarSpecs(SiteConfig config) {
    final keys = <String, JarCacheSpec>{};
    final global = config.spider.trim();
    void add(String raw) {
      final spec = JarCacheSpec.parse(raw);
      if (spec.key.isNotEmpty) keys[spec.key] = spec;
    }

    if (global.isNotEmpty) add(global);
    for (final site in config.sites) {
      add(site.jar.trim().isNotEmpty ? site.jar : global);
    }
    for (final live in config.lives) {
      add(live.jar.trim().isNotEmpty ? live.jar : global);
    }
    return keys;
  }

  /// 删除不再被任何配置引用的 JAR 缓存（原始包、转换产物、解包 payload）。
  ///
  /// 播放中的 JAR 会被 Windows 锁住，删不掉就留到下次启动再清；这里只删
  /// 形如 32 位 md5 的缓存项，不会碰其他文件。
  Future<void> purgeJarCaches(Set<String> configuredKeys) async {
    final root = (await _cacheDir()).path;
    final jars = Directory(p.join(root, 'jars'));
    final keepKeys = {
      for (final key in configuredKeys)
        JarCacheEntry.read(jars, key).versionKey,
      // 旧进程还可能通过旧路径加载资源，已使用过的版本下次启动再清理。
      for (final key in _inUseJars)
        if (configuredKeys.contains(key.split('.').first)) key,
    };
    for (final poolKey in _servePools.keys.toList()) {
      if (keepKeys.contains(poolKey.split('|').first)) continue;
      await _closeServePool(poolKey);
    }
    _converted.removeWhere((key, _) => !keepKeys.contains(key));
    _payloadIndexCache.removeWhere((key, _) => !keepKeys.contains(key));
    _nativeOnly.removeWhere(
      (entry) => !keepKeys.contains(entry.split('|').first),
    );

    for (final name in const ['jars', 'converted']) {
      final dir = Directory(p.join(root, name));
      if (!dir.existsSync()) continue;
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final base = p.basenameWithoutExtension(entity.path);
        if (_jarRefreshLocks.containsKey(base.split('.').first)) continue;
        if (name == 'jars' &&
            base.endsWith('.jar') &&
            p.extension(entity.path) == '.checked') {
          final owner = p.basenameWithoutExtension(base);
          if (_isJarKey(owner) && !configuredKeys.contains(owner)) {
            try {
              entity.deleteSync();
            } catch (_) {}
          }
          continue;
        }
        final key = name == 'converted'
            ? _convertedKeyOf(base)
            : (_isJarKey(base) ? base : '');
        if (key.isEmpty || keepKeys.contains(key)) continue;
        try {
          entity.deleteSync();
        } catch (_) {
          // 被占用：下次启动再清
        }
      }
    }
    final payloads = Directory(p.join(root, 'payloads'));
    if (!payloads.existsSync()) return;
    for (final entity in payloads.listSync()) {
      if (entity is! Directory) continue;
      final key = p.basename(entity.path);
      if (keepKeys.contains(key) || !_isJarKey(key)) continue;
      try {
        entity.deleteSync(recursive: true);
      } catch (_) {
        // 被占用：下次启动再清
      }
    }
  }

  bool _isJarKey(String key) =>
      RegExp(r'^[0-9a-f]{32}(?:\.[0-9a-f]{32})?$').hasMatch(key);

  /// `converted/` 里可能是带版本号的产物（`<key>.v1`），取出原始 key。
  String _convertedKeyOf(String base) {
    final m = RegExp(r'^([0-9a-f]{32}(?:\.[0-9a-f]{32})?)(?:\.v\d+)?$')
        .firstMatch(base);
    return m?.group(1) ?? '';
  }

  /// 只对以前用过的远程包回源。按订阅键去重，限制大订阅的并发量。
  /// 启动时可用 ETag 走 304，手动刷新则绕过可能过期的验证器。
  Future<void> refreshCachedJars(SiteConfig config, {bool force = true}) async {
    final specs = _jarSpecs(config).values.where(
      (spec) =>
          spec.url.startsWith('https://') || spec.url.startsWith('http://'),
    );
    if (specs.isEmpty) return;
    final dir = Directory(p.join((await _cacheDir()).path, 'jars'));
    if (!dir.existsSync()) return;
    final pending = specs.iterator;
    Future<void> worker() async {
      while (pending.moveNext()) {
        final spec = pending.current;
        if (!force && _checkedJars.containsKey(spec.key)) continue;
        if (!JarCacheEntry.read(dir, spec.key).file.existsSync()) continue;
        try {
          await _acquire(spec, dir, refresh: true, force: force);
        } catch (_) {
          AppLog.w('jar', '订阅刷新未能更新 JAR，保留原包');
        }
      }
    }

    await Future.wait([worker(), worker()]);
  }

  /// Android 的本地加载器只接受含 classes.dex 的包。
  bool get requiresDex => false;

  /// 桌面和 Android 共用远程包、版本标记及刷新锁。
  Future<File> acquireJar(SourceBean site) async {
    final spec = JarCacheSpec.parse(
      site.jar.trim().isNotEmpty ? site.jar : globalJar,
    );
    if (spec.url.isEmpty) {
      throw SourceException('该源没有配置 JAR 地址（站点 jar 与订阅 spider 都为空）');
    }
    final dir = Directory(p.join((await _cacheDir()).path, 'jars'));
    dir.createSync(recursive: true);
    final file = await _acquire(spec, dir);
    _inUseJars.add(p.basenameWithoutExtension(file.path));
    return file;
  }

  Future<File> _acquire(
    JarCacheSpec spec,
    Directory dir, {
    bool refresh = false,
    bool force = false,
  }) async {
    final key = spec.key;
    final pending = _jarRefreshLocks[key];
    if (pending != null && force && !pending.force) {
      // 自动检查可能使用过期的 ETag，不能把用户手动刷新吞掉。
      // 等自动检查释放锁后再合并同批的手动刷新。
      await pending.task;
      return _acquire(spec, dir, refresh: true, force: true);
    }
    final entry = JarCacheEntry.read(dir, key);
    final job =
        pending ??
        (
          task: _readOrDownload(spec, entry, refresh: refresh, force: force)
              .whenComplete(() {
                _jarRefreshLocks.remove(key);
              }),
          force: force,
        );
    _jarRefreshLocks[key] = job;
    if (!refresh &&
        entry.file.existsSync() &&
        entry.file.lengthSync() >= 1024) {
      // 弱网下不要让后台检查拖住已经可用的本地播放。下载任务保留锁直到完成。
      return job.task.timeout(
        const Duration(seconds: 1),
        onTimeout: () => entry.file,
      );
    }
    return job.task;
  }

  Future<File> _readOrDownload(
    JarCacheSpec spec,
    JarCacheEntry entry, {
    required bool refresh,
    required bool force,
  }) async {
    final file = entry.file;
    final cached = file.existsSync() && file.lengthSync() >= 1024;
    if (spec.url.startsWith('file://')) {
      if (cached) return file;
      final local = File(filePathOf(spec.url));
      if (!local.existsSync()) {
        throw SourceException('本地 JAR 不存在：${local.path}');
      }
      return local.copy(file.path);
    }
    if (cached && !refresh) {
      // 未开启自动订阅刷新、后来切换的仓，在本次会话首次使用时也检查一次。
      final checked = _checkedJars[spec.key];
      if (checked != null &&
          DateTime.now().difference(checked) < const Duration(days: 7)) {
        return file;
      }
    }
    if (!cached && await spec.reuseLegacyFile(file)) return file;
    final fresh = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.refresh',
    );
    try {
      final etag = await _downloadJarWithFallbacks(
        spec.url,
        fresh,
        spec.md5,
        refreshing: cached,
        etag: cached && !force ? entry.etag : '',
      );
      _checkedJars[spec.key] = DateTime.now();
      if (etag == null) {
        entry.publish(); // HTTP 304，只更新时间戳。
        return file;
      }
      final digest = await _fileMd5(fresh);
      final changed = cached && digest != await _fileMd5(file);
      final next = JarCacheEntry(
        entry.directory,
        spec.key,
        revision: changed || entry.revision.isNotEmpty ? digest : '',
        etag: etag,
      );
      if (!cached || changed) {
        // 不能先删除正在用的旧文件。所有派生缓存及加载器均按新文件名隔离。
        fresh.renameSync(next.file.path);
      }
      next.publish();
      if (changed) {
        for (final key in _servePools.keys.toList()) {
          if (key.split('|').first == entry.versionKey) {
            await _closeServePool(key);
          }
        }
        _warmed.clear();
        _alistReady.clear();
        _alistSkipped.clear();
        _scanSourceKey = null;
        AppLog.i('jar', '已切换到新版 JAR ${spec.key}');
      }
      return next.file;
    } catch (_) {
      if (!cached) rethrow;
      _checkedJars[spec.key] = DateTime.now();
      AppLog.w('jar', '检查更新失败，继续使用本地 JAR ${spec.key}');
      return file;
    } finally {
      try {
        if (fresh.existsSync()) fresh.deleteSync();
      } catch (_) {}
    }
  }

  /// 返回源站的 ETag（没有时为空），304 则返回 null。
  Future<String?> _downloadJarWithFallbacks(
    String url,
    File dest,
    String expectMd5, {
    required bool refreshing,
    required String etag,
  }) async {
    // 已有缓存直接向原站验证，避免把镜像的旧版本误当更新；失败保留本地包。
    if (refreshing) {
      return _downloadJar(
        url,
        dest,
        expectMd5,
        '',
        etag: etag,
        refreshing: true,
      );
    }
    final targets = <String>[
      ...githubMirrorUrls(url),
      url,
      if (requiresDex && url.startsWith('https://github.com/')) ...[
        'https://ghfast.top/$url',
        'https://gh-proxy.com/$url',
      ],
    ];
    // http 源额外试一次 https：部分网络会拦截明文 HTTP。
    final parsed = Uri.tryParse(url);
    if (parsed != null && parsed.scheme == 'http') {
      targets.add(parsed.replace(scheme: 'https').toString());
    }
    final proxy = await _systemProxy();
    // 直连 → 系统代理 → DoH（DNS 被污染时拿真实 IP）。DoH 放最后，避免
    // 正常网络每次下载都多一轮 DNS 查询。
    final modes = <({bool useProxy, bool useDoh})>[
      (useProxy: false, useDoh: false),
      if (proxy.isNotEmpty) (useProxy: true, useDoh: false),
      (useProxy: false, useDoh: true),
    ];
    final errors = <String>[];
    for (final target in targets) {
      for (final mode in modes) {
        final tag = mode.useDoh ? 'DoH ' : '';
        for (var round = 0; round < 2; round++) {
          try {
            final validator = await _downloadJar(
              target,
              dest,
              expectMd5,
              mode.useProxy ? proxy : '',
              useDoh: mode.useDoh,
            );
            return target == url ? validator : '';
          } on _JarChecksumException catch (e) {
            errors.add(e.message);
            // 校验失败多半是下到了错误页，重连再试一次
          } on SourceException catch (e) {
            errors.add('$tag${e.message}');
            break;
          } on TimeoutException {
            errors.add('$tag连接超时');
            break;
          } on SocketException catch (e) {
            errors.add('$tag无法连接（${e.osError?.message ?? e.message}）');
            break;
          } on HandshakeException catch (e) {
            errors.add('${tag}TLS 握手失败（${e.message}）');
            // 部分源站使用系统根证书链不全的证书，正常校验会直接失败；
            // 只对 JAR 下载改用宽松 TLS 再试一次，别让整份订阅的站点全挂。
            if (!mode.useDoh && !requiresDex) {
              try {
                AppLog.w(
                  'jar',
                  'JAR 下载 TLS 校验失败，改用宽松校验重试 ${redactUrl(target)}',
                );
                await _downloadJar(
                  target,
                  dest,
                  expectMd5,
                  mode.useProxy ? proxy : '',
                  allowBadCert: true,
                );
                return '';
              } on _JarChecksumException catch (retry) {
                errors.add('证书宽松重试：${retry.message}');
                break;
              } on SourceException catch (retry) {
                errors.add('证书宽松重试：${retry.message}');
                break;
              } on HandshakeException catch (retry) {
                errors.add('$tag证书宽松重试仍握手失败（${retry.message}）');
                break;
              } on TimeoutException {
                errors.add('$tag证书宽松重试连接超时');
                break;
              } on SocketException catch (retry) {
                errors.add(
                  '$tag证书宽松重试无法连接（${retry.osError?.message ?? retry.message}）',
                );
                break;
              } catch (retry) {
                errors.add('$tag证书宽松重试：$retry');
                break;
              }
            }
            break;
          } catch (e) {
            errors.add('$tag$e');
            break;
          }
        }
      }
    }
    final host = parsed?.host ?? '';
    final detail = errors.isEmpty ? '未知错误' : errors.toSet().take(3).join('；');
    throw SourceException('JAR 下载失败${host.isEmpty ? '' : '（$host）'}：$detail');
  }

  Future<String?> _downloadJar(
    String url,
    File file,
    String expectMd5,
    String proxy, {
    bool useDoh = false,
    bool allowBadCert = false,
    bool refreshing = false,
    String etag = '',
  }) async {
    final client = HttpClient();
    client.connectionTimeout = Duration(seconds: refreshing ? 5 : 20);
    client.idleTimeout = const Duration(seconds: 20);
    if (allowBadCert) {
      client.badCertificateCallback = (cert, host, port) => true;
    }
    // 内置代理优先：HttpClient 的全局 findProxy 会指向本机代理桥；
    // 未启用内置代理时才复用系统代理 / DoH 的旧逻辑。
    if (!ProxyRuntime.instance.enabled) {
      if (proxy.isNotEmpty) {
        client.findProxy = (_) => 'PROXY $proxy';
      } else if (useDoh) {
        client.connectionFactory = createDohConnectionFactory();
      }
    }
    final tmp = File('${file.path}.part');
    try {
      final targetUri = Uri.parse(url);
      final req = await client.getUrl(targetUri);
      req.headers.set('User-Agent', 'okhttp/4.12.0');
      req.headers.set('Accept', '*/*');
      // 关掉压缩，才能用 content-length 判断是否下完整。
      req.headers.set('Accept-Encoding', 'identity');
      req.headers.set('Cache-Control', 'no-cache');
      if (etag.isNotEmpty) req.headers.set(HttpHeaders.ifNoneMatchHeader, etag);
      // WebDAV / 坚果云订阅把账号密码写在地址里，jar 与订阅同源同权限：
      // `HttpClient` 不会自动把 `Uri.userInfo` 转成请求头，不补这一步会 401。
      final auth = AppHttp.authHeadersOf(targetUri);
      if (auth.isNotEmpty) {
        req.headers.set('Authorization', auth['authorization']!);
      }
      final res = await req.close().timeout(
        Duration(seconds: refreshing ? 8 : 30),
      );
      if (res.statusCode == HttpStatus.notModified && etag.isNotEmpty) {
        await res.drain<void>();
        return null;
      }
      if (res.statusCode != 200) {
        await res.drain<void>();
        throw SourceException('HTTP ${res.statusCode}');
      }
      if (tmp.existsSync()) tmp.deleteSync();
      final sink = tmp.openWrite();
      var received = 0;
      try {
        await for (final chunk in res.timeout(
          Duration(seconds: refreshing ? 8 : 60),
        )) {
          sink.add(chunk);
          received += chunk.length;
        }
      } finally {
        await sink.close();
      }
      final expected = res.contentLength;
      if (expected > 0 && received != expected) {
        throw SourceException('下载不完整（$received/$expected 字节）');
      }
      if (received < 1024) throw SourceException('内容过小，源可能已失效');
      if (!await _looksLikeSpiderJar(tmp)) {
        throw const _JarChecksumException('下载内容不是有效的蜘蛛 JAR');
      }
      if (expectMd5.isNotEmpty && await _fileMd5(tmp) != expectMd5) {
        AppLog.w(
          'jar',
          'JAR 声明 md5 与源站内容不一致，文件结构有效，按实际内容使用 '
              '${redactUrl(url)}',
        );
      }
      tmp.renameSync(file.path);
      return res.headers.value(HttpHeaders.etagHeader) ?? '';
    } on SourceException {
      rethrow;
    } on _JarChecksumException {
      rethrow;
    } finally {
      client.close(force: true);
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } catch (_) {
          // 临时文件清理失败忽略
        }
      }
    }
  }

  /// 系统代理地址（`host:port`）：Dart 的 HttpClient 默认直连，不会读 Windows 代理设置。
  Future<String> _systemProxy() async {
    if (_proxyLoaded) return _proxyAddress ?? '';
    _proxyLoaded = true;
    final env = Platform.environment;
    for (final key in const [
      'HTTPS_PROXY',
      'https_proxy',
      'HTTP_PROXY',
      'http_proxy',
      'ALL_PROXY',
      'all_proxy',
    ]) {
      final address = _normalizeProxy((env[key] ?? '').trim());
      if (address.isNotEmpty) {
        _proxyAddress = address;
        return address;
      }
    }
    if (Platform.isWindows) {
      try {
        const regKey =
            r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';
        final enabled = await Process.run('reg', [
          'query',
          regKey,
          '/v',
          'ProxyEnable',
        ]);
        final enabledText = '${enabled.stdout}';
        if (RegExp(
          r'ProxyEnable\s+REG_DWORD\s+0x1\b',
          caseSensitive: false,
        ).hasMatch(enabledText)) {
          final server = await Process.run('reg', [
            'query',
            regKey,
            '/v',
            'ProxyServer',
          ]);
          final match = RegExp(r'ProxyServer\s+REG_SZ\s+(.+)')
              .firstMatch('${server.stdout}');
          final address = _normalizeProxy(match?.group(1)?.trim() ?? '');
          if (address.isNotEmpty) _proxyAddress = address;
        }
      } catch (_) {
        // 注册表读不到就按直连处理
      }
    }
    return _proxyAddress ?? '';
  }

  /// 支持 `host:port`、`http://host:port`、`http=host:port;https=host:port`。
  String _normalizeProxy(String raw) {
    var value = raw.trim();
    if (value.isEmpty || value.toLowerCase() == 'direct') return '';
    if (value.contains('=')) {
      var http = '';
      var https = '';
      var socks = '';
      for (final part in value.split(';')) {
        final idx = part.indexOf('=');
        if (idx <= 0) continue;
        final scheme = part.substring(0, idx).trim().toLowerCase();
        final addr = part.substring(idx + 1).trim();
        if (addr.isEmpty) continue;
        if (scheme == 'https') {
          https = addr;
        } else if (scheme == 'http') {
          http = addr;
        } else if (scheme == 'socks') {
          socks = addr;
        }
      }
      value = https.isNotEmpty ? https : (http.isNotEmpty ? http : socks);
    }
    if (value.isEmpty) return '';
    if (!value.contains('://')) value = 'http://$value';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) return '';
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    return '${uri.host}:$port';
  }

  /// 含 classes*.dex 的包必须转换；已是 class 的 jar 直接可用。
  Future<bool> _hasDex(File jar) async {
    final raf = await jar.open();
    try {
      final length = await jar.length();
      const chunk = 512 * 1024;
      var offset = 0;
      while (offset < length) {
        await raf.setPosition(offset);
        final bytes = await raf.read(chunk);
        if (bytes.isEmpty) break;
        final text = latin1.decode(bytes, allowInvalid: true);
        if (text.contains('classes.dex')) return true;
        offset += bytes.length - 8;
      }
      return false;
    } finally {
      await raf.close();
    }
  }

  /// payload 版本指纹：同名 class 集合的多次 dex2jar 产物内容一致，用「文件数 + 解压总字节」
  /// 就能认出同一份 payload 的不同副本，避免为每个副本白试一次 JVM。
  Future<String> _zipSignature(File file) async {
    final names = await _zipNames(file);
    final key = _zipKey(file);
    return '${names.length}/${_zipSizeCache[key] ?? 0}';
  }

  String _zipKey(File file) =>
      '${file.path}:${file.lengthSync()}:${file.lastModifiedSync().millisecondsSinceEpoch}';

  /// 是否是「看起来能用」的蜘蛛 JAR：必须是 zip，且含 class / dex / 原生库 / assets。
  /// 用来在声明 md5 与源站不一致时区分「源站重新打包」和「下到了错误页」。
  Future<bool> _looksLikeSpiderJar(File file) async {
    try {
      final bytes = await file.readAsBytes();
      if (requiresDex) {
        return ZipDecoder()
            .decodeBytes(bytes)
            .files
            .any((e) => e.isFile && e.name == 'classes.dex');
      }
      return isSpiderJarBytes(bytes);
    } catch (_) {
      return false;
    }
  }

  Future<List<String>> _zipNames(File file) async {
    final key = _zipKey(file);
    final cached = _zipNamesCache[key];
    if (cached != null) return cached;
    try {
      final archive = ZipDecoder().decodeBytes(file.readAsBytesSync());
      final names = <String>[];
      var total = 0;
      for (final f in archive.files) {
        if (!f.isFile) continue;
        names.add(f.name);
        total += f.size;
      }
      _zipNamesCache[key] = names;
      _zipSizeCache[key] = total;
      return names;
    } catch (_) {
      return const [];
    }
  }

  Future<bool> _jarHasSo(File jar) async {
    final names = await _zipNames(jar);
    if (names.any(
      (n) =>
          n.toLowerCase().endsWith('.so') || n.toLowerCase().endsWith('.guard'),
    )) {
      return true;
    }
    // 新壳（嗷呜 = aowu）：没有 .so/.guard，只有 assets/*.bin + DexNative 入口。
    // 不识别就会被当成普通 jar 直接跑 → System.load 失败 →「加固壳解包失败」。
    if (names.any((n) {
      final lower = n.toLowerCase();
      return lower.startsWith('assets/') && lower.endsWith('.bin');
    })) {
      return _jarHasShellEntry(jar);
    }
    // 还有一类壳连 assets/*.bin 都没有，只有 classes.dex；DexNative 在
    // classes.dex 里。这类 jar 当普通源跑会在 DexNative native 方法上报
    // 「载荷桥未就绪或未登记方法」，必须同样按加固壳挂原生桥。
    if (names.any((n) => n.toLowerCase().endsWith('.dex'))) {
      return _jarHasShellEntry(jar);
    }
    return false;
  }

  /// dex 里是否出现加固壳入口类（无 .so 的壳只能靠这个识别）。
  Future<bool> _jarHasShellEntry(File jar) async {
    final key = _zipKey(jar);
    final cached = _shellEntryCache[key];
    if (cached != null) return cached;
    var found = false;
    try {
      final archive = ZipDecoder().decodeBytes(jar.readAsBytesSync());
      for (final f in archive.files) {
        if (!f.isFile) continue;
        final name = f.name.toLowerCase();
        if (!name.endsWith('.dex')) continue;
        final bytes = f.readBytes();
        if (bytes == null) continue;
        final text = String.fromCharCodes(bytes);
        if (text.contains('DexNative') ||
            text.contains('BaseSpiderGuard') ||
            text.contains('Shinidie')) {
          found = true;
          break;
        }
      }
    } catch (_) {
      // 非 zip / 读取失败 → 按普通源处理
    }
    _shellEntryCache[key] = found;
    return found;
  }

  /// 是否走嗷呜系壳的专用路径。
  ///
  /// 必须按**本次调用的壳类**判断，不能扫整包：wex 的聚合 jar 里同时带
  /// `WoggGuard`（wex）和 `WoggAmns`（嗷呜），按 jar 扫会把 wex 源也挂上
  /// `aowu-shim.jar`，导致 wex 的 MyCrypto 被嗷呜影子类覆盖、整源报
  /// 「需要加固壳原生库」。
  ///
  /// 嗷呜系壳类统一是 `*Amns` / 含 `Aowu`；其它 `*Guard` / `*DexNative` 走
  /// 各自的原生解包路径。只有这条接口本身失败后，才由
  /// [_invokeWithAowuFallback] 按嗷呜思路重试一次。
  bool _jarHasAowu(String className) => isAowuShellClass(className);

  /// 包里是否带嗷呜的 `awenc` / `awdm` 原生库（只用于失败后的兜底判断）。
  Future<bool> _jarHasAowuLibs(File jar) async {
    final names = await _zipNames(jar);
    return names.any((name) {
      final lower = name.toLowerCase();
      return lower.contains('awenc') || lower.contains('awdm');
    });
  }

  /// 错误是否属于嗷呜原生加密 / MyCrypto 这一类。
  bool _looksLikeAowuError(String message) {
    final lower = message.toLowerCase();
    return message.contains('需要加固壳原生库') ||
        lower.contains('mycrypto') ||
        lower.contains('awenc') ||
        lower.contains('awdm');
  }

  /// 内置「真实实现」jar（对齐 winbox 的 `shell-shim/real/<壳名>.jar`）。
  ///
  /// 壳 jar 里的 `assets/<X>.guard`（或 `<X>.bin`）就是壳名；随包内置了对应真实实现时，
  /// 直接走 shell-shim 纯 Java，不再依赖 unidbg 模拟器。
  Future<String?> _realShellShim(File raw, String className) async {
    final names = await _zipNames(raw);
    String guard = '';
    for (final name in names) {
      final m = RegExp(
        r'^assets/([^/]+)\.(guard|bin)$',
        caseSensitive: false,
      ).firstMatch(name);
      if (m != null) {
        guard = m.group(1)!;
        break;
      }
    }
    if (guard.isEmpty) return null;
    final dir = p.join((await runtime.directory()).path, 'shell-shim', 'real');
    final real = File(p.join(dir, '$guard.jar'));
    if (!real.existsSync()) return null;
    final foni = File(p.join(dir, 'foni-spider.jar'));
    // 饭太硬完整构建（foni）只给 blob ext 源（AppSx/AppTT/AppSK）前置：
    // 两套构建的混淆类同名不同结构，全局混载会让大量源退化（winbox 实证）。
    var preferFoni = RegExp(r'AppSx|AppTT|AppSK').hasMatch(className);
    if (!preferFoni && foni.existsSync()) {
      // 主实现里缺这个类、foni 里有 → 单源改用 foni 前置（避免大面积混载）。
      final simple = className.split('.').last;
      final base = simple.replaceFirst(RegExp(r'(Guard|Amns)$'), '');
      final pkgPath = className
          .substring(0, className.length - simple.length)
          .replaceAll('.', '/');
      final wanted = '$pkgPath$base.class';
      final hasInFoni = (await _zipNames(foni)).contains(wanted);
      final hasInReal = (await _zipNames(real)).contains(wanted);
      if (hasInFoni && !hasInReal) preferFoni = true;
    }
    if (preferFoni && foni.existsSync()) {
      return '${foni.path};${real.path}';
    }
    return real.path;
  }

  Future<String> _jarFor(File raw) async {
    final key = p.basenameWithoutExtension(raw.path);
    final cached = _converted[key];
    if (cached != null && File(cached).existsSync()) return cached;

    final running = _converting[key];
    if (running != null) return running;

    final task = _prepare(raw, key);
    _converting[key] = task;
    try {
      return await task;
    } finally {
      _converting.remove(key);
    }
  }

  Future<String> _prepare(File raw, String key) async {
    final dir = Directory(p.join((await _cacheDir()).path, 'converted'));
    dir.createSync(recursive: true);
    // 旧版（无版本号）产物可能带 dex2jar 误译，不再复用。
    final legacy = File(p.join(dir.path, '$key.jar'));
    try {
      if (legacy.existsSync()) legacy.deleteSync();
    } catch (_) {}
    final target = File(p.join(dir.path, '$key.v$_convertedRev.jar'));
    final needsAssets = await _jarHasSo(raw);

    // 上次转换在「合并资源 → 重命名成品」前被关闭时，`.part.fixed.jar` 已经是完整
    // 产物（修复阶段完成）。直接补做资源合并并启用，避免每次启动重跑几分钟的 dex2jar。
    if (!target.existsSync()) {
      final part = File('${target.path}.part');
      final repaired = File('${target.path}.part.fixed.jar');
      if (repaired.existsSync() &&
          repaired.lengthSync() > 1024 &&
          (!part.existsSync() ||
              repaired.lengthSync() >= part.lengthSync() * 0.9)) {
        final names = await _zipNames(repaired);
        if (names.any((n) => n.endsWith('.class'))) {
          await _mergeAssets(raw, repaired);
          try {
            repaired.renameSync(target.path);
            try {
              if (part.existsSync()) part.deleteSync();
            } catch (_) {}
            _converted[key] = target.path;
            return target.path;
          } catch (_) {
            // 文件仍被占用：继续走完整转换
          }
        }
      }
    }

    if (target.existsSync() && target.lengthSync() > 1024) {
      if (!needsAssets ||
          (await _zipNames(target)).any((n) => n.startsWith('assets/'))) {
        _converted[key] = target.path;
        return target.path;
      }
      // 旧产物是纯 class（没保留 assets），加固壳读不到 .so → 重转
      try {
        target.deleteSync();
      } catch (_) {}
    }
    if (!await _hasDex(raw)) {
      _converted[key] = raw.path;
      return raw.path;
    }
    final java = await runtime.javaExecutable();
    if (java.isEmpty) throw SourceException('缺少 JVM 运行时，请重新安装应用后重试');
    final jvmDir = (await runtime.directory()).path;
    final d2jJars = Directory(p.join(jvmDir, 'd2j'))
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.jar'))
        .map((f) => f.path)
        .join(';');
    if (d2jJars.isEmpty) throw SourceException('dex2jar 工具缺失，请重新安装 JVM 运行时');

    final part = File('${target.path}.part');
    // DEX 里可能有超过 class 常量池 UTF8 上限（65535 字节）的字符串常量：dex2jar
    // 遇到会抛 `UTF8 string too large`，并把常量池已损坏的 class 写进产物，导致
    // 整份 jar 下所有源在共用初始化阶段一起挂掉。先把这类常量换成短占位符再转换，
    // 转换完成后由 BigStrRepair 用 StringBuilder 分片拼回完整内容。
    final prepatch = await _prepatchBigStrings(raw, part);
    final result = await _runProcess(java, [
      '-Xmx384m',
      '-XX:+UseSerialGC',
      '-XX:TieredStopAtLevel=1',
      '-Dfile.encoding=UTF-8',
      '-cp',
      d2jJars,
      'com.googlecode.dex2jar.tools.Dex2jarCmd',
      prepatch?.jar.path ?? raw.path,
      '-o',
      part.path,
      '--force',
    ], timeout: const Duration(minutes: 4));
    if (result.exitCode != 0 || !part.existsSync() || part.lengthSync() < 512) {
      try {
        if (part.existsSync()) part.deleteSync();
      } catch (_) {}
      prepatch?.dispose();
      if (result.stderr.contains('java.nio.file.InvalidPathException')) {
        throw SourceException('JAR 转换失败：Java 无法识别缓存文件路径，请检查路径中的特殊字符');
      }
      final tail = result.stderr
          .trim()
          .split('\n')
          .lastWhere((l) => l.trim().isNotEmpty, orElse: () => 'dex2jar 转换失败');
      throw SourceException('JAR 转换失败：$tail');
    }

    var product = part;
    final repaired = await _repairClasses(raw, part, java, d2jJars);
    if (repaired != null) product = repaired;

    if (prepatch != null) {
      try {
        final restored = await _restoreBigStrings(
          product,
          prepatch.sidecar,
          java,
          d2jJars,
        );
        if (restored != null) {
          try {
            product.deleteSync();
          } catch (_) {}
          product = restored;
        }
      } finally {
        prepatch.dispose();
      }
    }

    await _mergeAssets(raw, product);

    if (target.existsSync()) target.deleteSync();
    product.renameSync(target.path);
    if (repaired != null && part.existsSync()) {
      try {
        part.deleteSync();
      } catch (_) {}
    }
    _converted[key] = target.path;
    return target.path;
  }

  /// 把 jar 里 DEX 的超限字符串常量换成占位符，产出转换输入与还原用的 sidecar。
  ///
  /// 没有超限常量时返回 null（调用方照常用原 jar 转换，行为不变）。
  Future<_DexPrepatch?> _prepatchBigStrings(File raw, File part) async {
    try {
      final archive = ZipDecoder().decodeBytes(raw.readAsBytesSync());
      final out = Archive();
      final hits = <DexBigStringHit>[];
      var seq = 0;
      var patched = false;
      for (final f in archive.files) {
        if (!f.isFile) continue;
        final data = f.readBytes();
        if (data == null) continue;
        if (f.name.toLowerCase().endsWith('.dex')) {
          final res = patchDexBigStrings(data, startIndex: seq);
          seq += res.hits.length;
          if (res.patched) {
            patched = true;
            hits.addAll(res.hits);
            out.addFile(ArchiveFile.bytes(f.name, res.bytes));
            continue;
          }
        }
        out.addFile(ArchiveFile.bytes(f.name, data));
      }
      if (!patched) return null;
      final jar = File('${part.path}.dexpatch.jar');
      jar.writeAsBytesSync(ZipEncoder().encode(out), flush: true);
      final sidecar = File('${part.path}.bigstr');
      sidecar.writeAsBytesSync(encodeBigStringSidecar(hits), flush: true);
      AppLog.w('jar', describeBigStringHits(hits));
      return _DexPrepatch(jar, sidecar);
    } catch (e) {
      // 预修补只是为了让 dex2jar 不被一个常量卡死；失败就按原包转换。
      AppLog.w('jar', 'DEX 超限字符串预修补跳过：$e');
      return null;
    }
  }

  /// 用 BigStrRepair 把产物里的占位符还原成完整字符串。
  ///
  /// 修复失败返回 null（调用方保留 dex2jar 产物，源会退化但不至于整包崩）。
  Future<File?> _restoreBigStrings(
    File product,
    File sidecar,
    String java,
    String d2jJars,
  ) async {
    final jvmDir = (await runtime.directory()).path;
    final tool = File(p.join(jvmDir, 'shims', 'bigstr-repair.jar'));
    if (!tool.existsSync()) return null;
    final work = File('${product.path}.bigstr.jar');
    try {
      final res = await _runProcess(java, [
        '-Xmx384m',
        '-XX:+UseSerialGC',
        '-XX:TieredStopAtLevel=1',
        '-Dfile.encoding=UTF-8',
        '-cp',
        '${tool.path};$d2jJars',
        'com.kniephos.jarfix.BigStrRepair',
        sidecar.path,
        product.path,
        work.path,
      ], timeout: const Duration(minutes: 2));
      if (res.exitCode == 0 &&
          work.existsSync() &&
          work.lengthSync() > 1024 &&
          (await _zipNames(work)).any((n) => n.endsWith('.class'))) {
        AppLog.i('jar', '超大字符串常量已还原：${res.stderr.trim()}');
        return work;
      }
    } catch (_) {
      // 还原失败保留 dex2jar 产物
    }
    try {
      if (work.existsSync()) work.deleteSync();
    } catch (_) {}
    return null;
  }

  /// 修复 dex2jar 的「super 调用被转成自递归 invokespecial」与 NEW 抽象类误译。
  Future<File?> _repairClasses(
    File raw,
    File part,
    String java,
    String d2jJars,
  ) async {
    final jvmDir = (await runtime.directory()).path;
    final bridge = File(p.join(jvmDir, 'shims', 'native-bridge.jar'));
    if (!bridge.existsSync()) return null;
    final work = File('${part.path}.fixed.jar');
    try {
      part.copySync(work.path);
      final res = await _runProcess(java, [
        '-Xmx384m',
        '-XX:+UseSerialGC',
        '-XX:TieredStopAtLevel=1',
        '-Dfile.encoding=UTF-8',
        '-cp',
        '${bridge.path};$d2jJars',
        'com.winbox.nativebridge.DexJarRepair',
        raw.path,
        work.path,
        java,
        d2jJars,
      ], timeout: const Duration(minutes: 2));
      if (res.exitCode == 0 &&
          work.existsSync() &&
          (await _zipNames(work)).any((n) => n.endsWith('.class'))) {
        return work;
      }
    } catch (_) {
      // 修复失败保留 dex2jar 原产物
    }
    try {
      if (work.existsSync()) work.deleteSync();
    } catch (_) {}
    return null;
  }

  /// dex2jar 只产出 class；加固壳/普通源都可能依赖原 jar 的 assets 资源。
  Future<void> _mergeAssets(File raw, File jar) async {
    try {
      final rawArchive = ZipDecoder().decodeBytes(raw.readAsBytesSync());
      final jarArchive = ZipDecoder().decodeBytes(jar.readAsBytesSync());
      final out = Archive();
      final existing = <String>{};
      for (final f in jarArchive.files) {
        if (!f.isFile) continue;
        final data = f.readBytes();
        if (data == null) continue;
        out.addFile(ArchiveFile.bytes(f.name, data));
        existing.add(f.name);
      }
      var added = 0;
      for (final f in rawArchive.files) {
        if (!f.isFile) continue;
        final name = f.name;
        final lower = name.toLowerCase();
        final keep =
            name.startsWith('assets/') ||
            lower.endsWith('.so') ||
            lower.endsWith('.guard');
        if (!keep || existing.contains(name)) continue;
        final data = f.readBytes();
        if (data == null) continue;
        out.addFile(ArchiveFile.bytes(name, data));
        existing.add(name);
        added++;
      }
      if (added == 0) return;
      final bytes = ZipEncoder().encode(out);
      final tmp = File('${jar.path}.merge');
      tmp.writeAsBytesSync(bytes, flush: true);
      tmp.renameSync(jar.path);
    } catch (_) {
      // 资源合并失败时保留原产物（普通源不受影响，加固壳会给出明确报错）
    }
  }

  // ---------------------------------------------------------------------------
  // 进程调用
  // ---------------------------------------------------------------------------

  Future<List<String>> _baseShims(String jvmDir) async {
    final shims = p.join(jvmDir, 'shims');
    final libs = Directory(p.join(jvmDir, 'libs'))
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.jar'))
        .map((f) => f.path)
        .toList();
    final asm = p.join(jvmDir, 'd2j', 'asm-9.5.jar');
    String? jna;
    if (Platform.isWindows) {
      try {
        jna = await _alistJna();
      } on FileSystemException {
        AppLog.w('jar', '无法读取 JNA，继续使用内存配置');
      }
    }
    return [
      // 纯 Java GoProxy 影子类：让壳的 Go 代理 /health 通过（ARM Go .so 桌面不加载）。
      p.join(shims, 'go-proxy-shim.jar'),
      p.join(shims, 'spider-host.jar'),
      p.join(shims, 'prefs-shim.jar'),
      p.join(shims, 'stubs.jar'),
      p.join(shims, 'okhttp4-compat.jar'),
      ...libs,
      if (File(asm).existsSync()) asm,
      ?jna,
    ];
  }

  bool _persistSpiderPreferences(List<String> classpath) =>
      Platform.isWindows &&
      classpath.any((jar) => p.basename(jar).startsWith('jna-'));

  Future<void> _ensureNativeDirs() async {
    final root = p.join((await _cacheDir()).path, 'native');
    for (final sub in ['work', 'patch', 'runtime_dex']) {
      Directory(p.join(root, sub)).createSync(recursive: true);
    }
    Directory(p.join((await _cacheDir()).path, 'spider'))
        .createSync(recursive: true);
  }

  /// 交给 shell-shim 的 payload 候选（**每个都单独挂**，按可信度排序）。
  ///
  /// 同一份 jar 下的加固壳共用一套 payload 包，但缓存里可能同时存在多个版本：
  /// 一部分是能配当前兼容层的旧包，另一部分可能是壳从远端热更新拉到的新包（新包
  /// 常与本机 stubs 不兼容，实测会拖崩 JVM）。所以先给「本类验过可用」「全局验过
  /// 可用」的包，再按**旧到新**补候选：旧包更容易配当前兼容层，坏包则记入
  /// [_brokenPayloads] 后不再重试。
  ///
  /// [preferAssets]：加固壳的载荷类（LoadNiMa / MyCrypto）要读 `assets/libwex_*.so`，
  /// 曾经「首页成功为空」的包会被索引记住（见 [_rememberPayload]），但缺 assets 的包
  /// 后续调 native 必失败。带库的包优先，避免被旧索引带偏。
  Future<List<String>> _payloadCandidates(
    String key, {
    String? className,
    bool preferAssets = false,
  }) async {
    if (className != null && _nativeOnly.contains('$key|$className')) {
      return const [];
    }
    await _adoptRuntimePayloads(key, className: className);
    final dir = Directory(p.join((await _cacheDir()).path, 'payloads', key));
    if (!dir.existsSync()) return const [];
    final files =
        dir
            .listSync()
            .whereType<File>()
            .where(
              (f) =>
                  f.path.toLowerCase().endsWith('.r2.jar') &&
                  f.lengthSync() > 1024,
            )
            .where((f) => !_brokenPayloads.contains(f.path))
            .toList()
          ..sort(
            (a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()),
          );
    if (files.isEmpty) return const [];

    final index = await _payloadIndex(key);
    final wanted = _payloadClassEntries(className);
    final aowuClass = className != null && isAowuShellClass(className);
    final withAssets = <String>{};
    final withAowuLibs = <String>{};
    final withoutAowuLibs = <String>{};
    for (final f in files) {
      final names = await _zipNames(f);
      if (preferAssets) {
        final lower = names.map((e) => e.toLowerCase());
        if (lower.any(
          (n) =>
              n.startsWith('assets/') &&
              (n.endsWith('.so') || n.endsWith('.guard')),
        )) {
          withAssets.add(f.path);
        }
      }
      final hasAowuLib = names.any((n) {
        final lower = n.toLowerCase();
        return lower.contains('awenc') || lower.contains('awdm');
      });
      (hasAowuLib ? withAowuLibs : withoutAowuLibs).add(f.path);
    }
    // 有目标类时按厂商载荷过滤：
    //   · Wex 壳（WoggGuard / Wex*Guard）只能用不含 awenc/awdm 的载荷；
    //     旧聚合缓存里同时有嗷呜载荷（b66f/3f567），先试它们必然报原生加密。
    //   · 嗷呜壳（*Amns / Aowu）优先用带 awenc/awdm 的载荷。
    // 无目标类时仍按 assets 过滤（保持原行为）。
    bool usable(String path) {
      if (wanted.isEmpty) {
        return withAssets.isEmpty || withAssets.contains(path);
      }
      if (aowuClass) {
        return withAowuLibs.isEmpty || withAowuLibs.contains(path);
      }
      return withoutAowuLibs.isEmpty || withoutAowuLibs.contains(path);
    }

    bool containsWanted(List<String> names) =>
        wanted.isEmpty || wanted.any(names.contains);

    final out = <String>[];
    void add(String? name, List<String>? names, {bool trusted = false}) {
      if (name == null || name.isEmpty) return;
      final path = p.join(dir.path, name);
      if (_brokenPayloads.contains(path)) return;
      // index[className] 是本类验证成功后才写入的记录，不能再被厂商/ assets
      // 启发式否掉（例如 DoubanGuard 历史上就落在嗷呜载荷上）。
      if (!trusted && !usable(path)) return;
      if (out.contains(path)) return;
      if (!File(path).existsSync()) return;
      if (names != null && !containsWanted(names)) return;
      out.add(path);
    }

    // index 里的记录也必须验证是否真含目标类：旧的 `*` 可能指向上一个壳版本的
    // 载荷（类名对不上），强行加载只会报原生加密 / ClassNotFound 并挡住后面的正确包。
    if (className != null && index[className] != null) {
      final path = p.join(dir.path, index[className]!);
      if (File(path).existsSync()) {
        add(
          index[className],
          wanted.isEmpty ? null : await _zipNames(File(path)),
          trusted: true,
        );
      }
    }
    // `*` 只是「历史上某个壳用过的包」，**不是**本类的记录。
    //
    // 踩坑记录：一个 jar key 下常有多只壳共享同一批聚合包（c3bb107b 就是 30 个
    // Wex 壳），`*` 往往指向另一个聚合包（b66f…，里面一个 Wex 类都没有）。
    // 若把 `*` 无条件塞进候选，它会占掉一个候选位，还可能被优先试跑 —— 表现为
    // 「以前能用的壳突然 ClassNotFound / 原生解密失败」。
    //
    // 因此这里要求：`*` 必须真的含目标类才收；不含就直接跳过，让后面的全量扫描
    // 去找正确的包。
    if (index['*'] != null) {
      final path = p.join(dir.path, index['*']!);
      if (File(path).existsSync()) {
        final starNames = wanted.isEmpty ? null : await _zipNames(File(path));
        final hit =
            wanted.isEmpty || (starNames != null && containsWanted(starNames));
        if (hit) {
          add(index['*'], starNames);
        } else {
          AppLog.i('jar', '跳过默认载荷 ${index['*']}：不含 ${className ?? '目标类'}');
        }
      }
    }
    final seenSignatures = <String>{
      for (final path in out) await _zipSignature(File(path)),
    };
    for (final file in files) {
      if (out.length >= _payloadMaxCandidates) break;
      if (out.contains(file.path)) continue;
      if (!usable(file.path)) continue;
      final names = await _zipNames(file);
      if (!containsWanted(names)) continue;
      final signature = await _zipSignature(file);
      if (!seenSignatures.add(signature)) continue;
      out.add(file.path);
    }
    if (out.isEmpty) {
      // 一个候选都匹配不上时不要「拿第一个硬试」：壳类与 payload 类名对不上，
      // 类加载必失败，还会白起一只 JVM（aowu 系壳就是这种情况，应走原生）。
      return wanted.isEmpty ? [files.first.path] : const [];
    }
    if (className != null && out.length > 1) {
      AppLog.i(
        'jar',
        'payload 候选 class=$className -> '
            '${out.map((e) => p.basename(e)).join(', ')}',
      );
    }
    return out;
  }

  /// 站点自己的 payload 都跑不起来时，去其它壳缓存里找包含同一个真实实现的包。
  ///
  /// 壳类本身只是纯委托，`WexAiGuaZi` 这类真实实现在不同壳版本间 API 一致；
  /// 某些新壳的 payload 在桌面解包后缺少匿名类（TypeToken 直接实例化、
  /// InstantiationError 等），换用其它壳缓存里已验证可用的实现即可。
  Future<List<String>> _fallbackPayloads(String key, String? className) async {
    final wanted = _payloadClassEntries(className);
    if (wanted.isEmpty) return const [];
    final aowuClass = isAowuShellClass(className ?? '');
    final root = p.join((await _cacheDir()).path, 'payloads');
    if (!Directory(root).existsSync()) return const [];
    final dirs = Directory(root).listSync().whereType<Directory>().toList()
      ..sort((a, b) {
        int modified(Directory dir) {
          try {
            return dir.statSync().modified.millisecondsSinceEpoch;
          } catch (_) {
            return 0;
          }
        }

        return modified(b).compareTo(modified(a));
      });
    final out = <String>[];
    final signatures = <String>{};
    for (final dir in dirs) {
      if (out.length >= _payloadMaxCandidates) break;
      final dirKey = p.basename(dir.path);
      if (dirKey.split('.').first == key.split('.').first) continue;
      if (!dir.existsSync()) continue;
      final index = await _payloadIndex(dirKey);
      final files =
          dir
              .listSync()
              .whereType<File>()
              .where(
                (f) =>
                    f.path.toLowerCase().endsWith('.r2.jar') &&
                    f.lengthSync() > 1024,
              )
              .toList()
            ..sort(
              (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
            );
      final ordered = <File>[];
      final indexed = index[className];
      if (indexed != null) {
        final f = File(p.join(dir.path, indexed));
        if (f.existsSync()) ordered.add(f);
      }
      for (final f in files) {
        if (!ordered.any((e) => e.path == f.path)) ordered.add(f);
      }
      for (final f in ordered) {
        final names = await _zipNames(f);
        if (!wanted.any(names.contains)) continue;
        // 跨壳借包也必须同厂商：Wex 壳不能借嗷呜载荷（awenc/awdm），反之亦然。
        final hasAowuLib = names.any((n) {
          final lower = n.toLowerCase();
          return lower.contains('awenc') || lower.contains('awdm');
        });
        if (hasAowuLib != aowuClass) continue;
        final signature = await _zipSignature(f);
        if (!signatures.add(signature)) break;
        out.add(f.path);
        break;
      }
    }
    return out;
  }

  /// 把其它壳缓存里验证可用的 payload 复制进本站点目录并写索引：后续调用
  /// （包括播放取流）都从这里取同一个包，不用每次回退搜索。
  Future<String> _adoptForeignPayload(
    String key,
    String className,
    String sourcePath,
  ) async {
    final source = File(sourcePath);
    if (!source.existsSync()) return sourcePath;
    final dir = Directory(p.join((await _cacheDir()).path, 'payloads', key));
    dir.createSync(recursive: true);
    final dest = File(p.join(dir.path, p.basename(sourcePath)));
    if (!dest.existsSync() || dest.lengthSync() != source.lengthSync()) {
      final tmp = File('${dest.path}.tmp');
      source.copySync(tmp.path);
      try {
        tmp.renameSync(dest.path);
      } catch (_) {
        tmp.deleteSync();
      }
    }
    final sourceShim = File('$sourcePath.shim.jar');
    if (sourceShim.existsSync()) {
      final shim = File('${dest.path}.shim.jar');
      if (!shim.existsSync() || shim.lengthSync() != sourceShim.lengthSync()) {
        try {
          sourceShim.copySync('${shim.path}.tmp');
          File('${shim.path}.tmp').renameSync(shim.path);
        } catch (_) {
          // 复制失败时下次 _payloadShim 会按 patched 目录重建
        }
      }
    }
    await _rememberPayload(key, className, dest.path);
    return dest.path;
  }

  /// 给快路径用的合成载荷 jar：补丁类 + `AwInit.show` 垫片 + 原 payload 其余条目。
  ///
  /// 为什么必须合成一个 jar（不能直接把补丁目录塞进 `tvbox.shellShimClasses`）：
  /// 壳的 `DexClassLoader` 影子只接受**文件**（dex/jar/zip），目录条目会被记成
  /// unsupported；合成 jar 后类加载顺序天然是「补丁类覆盖原类」。
  ///
  /// 补丁类来自首次 unidbg 解包时 `NativeBridgeMain.patchRuntimeJar` 写在
  /// `<cache>/native/runtime_dex/<payload>.patched` 的产物（native → 载荷桥、
  /// System.load → bridgeLoad）。没有它（或加固壳支持尚未准备好）→ 返回 null，调用方
  /// 按原 payload 运行（普通源不受影响）。
  Future<File?> _payloadShim(
    String payloadPath, {
    required String java,
    required String jvmDir,
    bool excludeAowuCrypto = false,
  }) async {
    try {
      final payload = File(payloadPath);
      if (!payload.existsSync()) return null;
      final dir = Directory(
        p.join(
          (await _cacheDir()).path,
          'native',
          'runtime_dex',
          '${p.basename(payloadPath)}.patched',
        ),
      );
      if (!dir.existsSync()) return null;
      final patched = <String, File>{};
      for (final f in dir.listSync(recursive: true).whereType<File>()) {
        if (!f.path.toLowerCase().endsWith('.class')) continue;
        final rel = p.relative(f.path, from: dir.path).replaceAll('\\', '/');
        patched[rel] = f;
      }
      if (patched.isEmpty) return null;
      final host = File(p.join(jvmDir, 'shims', 'spider-host.jar'));
      final repairAvailable =
          host.existsSync() &&
          (await _zipNames(host)).contains('DexArrayCopyRepair.class');
      // 只在宿主包含修复器时使用新缓存。仅更新源码的构建继续复用旧缓存。
      final revision = (excludeAowuCrypto ? 3 : 2) + (repairAvailable ? 2 : 0);
      final out = File('${payload.path}.shim$revision.jar');
      if (out.existsSync() &&
          out.lastModifiedSync().isAfter(payload.lastModifiedSync()) &&
          out.lastModifiedSync().isAfter(dir.statSync().modified)) {
        return out;
      }
      final pending = _payloadShimBuilds[out.path];
      if (pending != null) {
        await pending;
        // 等待方不能盲信：前一个构建失败时 out 不存在，返回它等于把缺失文件
        // 交给下游（表现为「载荷桥未就绪」）。
        if (out.existsSync()) return out;
      }
      final bytes = buildPayloadShim(
        payload: payload,
        patched: patched,
        excludeAowuCrypto: excludeAowuCrypto,
      );
      if (bytes == null || bytes.isEmpty) return null;
      final build = publishPayloadShim(
        output: out,
        bytes: bytes,
        repair: repairAvailable
            ? (input, fixed) async {
                final result = await _runProcess(java, [
                  // 与 _repairClasses 对齐：整包 payload 可能几 MB，全类 ASM 读写
                  // 默认堆容易 OOM / 超时，超时会被当成「没修」静默跳过。
                  '-Xmx384m',
                  '-XX:+UseSerialGC',
                  '-XX:TieredStopAtLevel=1',
                  '-Dfile.encoding=UTF-8',
                  '-cp',
                  [
                    host.path,
                    p.join(jvmDir, 'd2j', '*'),
                  ].join(Platform.isWindows ? ';' : ':'),
                  'DexArrayCopyRepair',
                  input.path,
                  fixed.path,
                ], timeout: const Duration(minutes: 2));
                if (result.timedOut) {
                  throw const FormatException('修复进程超时');
                }
                if (result.exitCode != 0) {
                  throw FormatException(
                    '退出码 ${result.exitCode}: ${shorten(result.stderr, 300)}',
                  );
                }
                return result.stdout.trim() != 'unchanged';
              }
            : null,
        isValidRepair: (file) async =>
            (await _zipNames(file)).any((name) => name.endsWith('.class')),
      );
      _payloadShimBuilds[out.path] = build;
      try {
        await build;
      } finally {
        _payloadShimBuilds.remove(out.path);
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 嗷呜载荷即使没有 native 补丁目录，也要生成一份排除自带 `MyCrypto` 的 jar。
  ///
  /// 载荷里的 `MyCrypto` 是 native 声明，桌面 x64 没有 `awenc` 库；它如果在
  /// 子优先类加载器里命中，会盖住 classpath 上的 Java 影子类，静态初始化就报
  /// 「载荷桥未就绪」。排掉它，类加载器回退到 `aowu-shim.jar`，MD5/SHA/AES
  /// 等标准算法即可在桌面执行。
  Future<File?> _aowuPayloadShim(String payloadPath) async {
    try {
      final payload = File(payloadPath);
      if (!payload.existsSync()) return null;
      final out = File('${payload.path}.aowu.jar');
      if (out.existsSync() &&
          out.lastModifiedSync().isAfter(payload.lastModifiedSync())) {
        return out;
      }
      final bytes = buildPayloadShim(
        payload: payload,
        patched: const {},
        excludeAowuCrypto: true,
      );
      if (bytes == null || bytes.isEmpty) return null;
      final tmp = File('${out.path}.tmp');
      tmp.writeAsBytesSync(bytes, flush: true);
      tmp.renameSync(out.path);
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 载荷只有 `ProxyOrigin`、没有 `spider.Proxy` 时，把内置 `proxy-bridge.jar` 前置到
  /// `tvbox.shellShimClasses`：宿主 `com.github.catvod.Proxy` 只会反射 `spider.Proxy.proxy`，
  /// 没有它时 /proxy 播放地址一律 500（播放器只报 invalid or unsupported media）。
  /// 载荷自带 Proxy（普通 jar）或没有 ProxyOrigin 时原样返回。
  Future<String> _shimSpecWithProxyBridge(String spec) async {
    final parts = spec
        .split(';')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (parts.isEmpty) return spec;
    var hasOrigin = false;
    for (final part in parts) {
      final names = await _zipNames(File(part));
      if (names.contains('com/github/catvod/spider/Proxy.class')) return spec;
      if (names.contains('com/github/catvod/spider/ProxyOrigin.class')) {
        hasOrigin = true;
      }
    }
    if (!hasOrigin) return spec;
    final bridge = File(
      p.join((await runtime.directory()).path, 'shims', 'proxy-bridge.jar'),
    );
    if (!bridge.existsSync()) return spec;
    return '${bridge.path};$spec';
  }

  /// 载荷快路径要挂的原生桥组件（未安装加固壳支持时 ready=false，保持原行为）。
  Future<({bool ready, List<String> classpath, List<String> props})>
  _payloadBridge({required String java, required String jvmDir}) async {
    try {
      if (!await ArmBridgeRuntime.instance.installed()) {
        return (
          ready: false,
          classpath: const <String>[],
          props: const <String>[],
        );
      }
      final bridge = await runtime.ensureBridgeJar();
      final cache = (await _cacheDir()).path;
      return (
        ready: true,
        classpath: [bridge.path, ...await ArmBridgeRuntime.instance.jarPaths()],
        props: [
          '-Dtvbox.native.backend=dynarmic',
          '-Dtvbox.native.work=${p.join(cache, 'native', 'work')}',
          '-Dtvbox.native.patch=${p.join(cache, 'native', 'patch')}',
          '-Dtvbox.d2j.java=$java',
          '-Dtvbox.d2j.cp=${_d2jJars(jvmDir)}',
          '-Dtvbox.d2j.cache=${p.join(cache, 'native', 'runtime_dex')}',
        ],
      );
    } catch (_) {
      return (
        ready: false,
        classpath: const <String>[],
        props: const <String>[],
      );
    }
  }

  /// 合成 jar 的纯逻辑（单测可直接喂临时文件）。
  static Uint8List? buildPayloadShim({
    required File payload,
    required Map<String, File> patched,
    bool excludeAowuCrypto = false,
  }) {
    try {
      final source = ZipDecoder().decodeBytes(payload.readAsBytesSync());
      final archive = Archive();
      const awInit = 'com/github/catvod/spider/AwInit.class';
      const myCrypto = 'com/github/catvod/spider/MyCrypto.class';
      // 嗷呜系载荷自带**真实** AwInit（init/context/get，>1 KB），它同时也是宿主
      // 上下文单例；只有极小（<1 KB）的占位 AwInit 才需要用下面的 show 垫片替换。
      final hasRealAwInit = source.files.any(
        (f) => f.isFile && f.name == awInit && f.size > 1024,
      );
      for (final f in source.files) {
        if (!f.isFile) continue;
        final name = f.name;
        if (name == awInit && !hasRealAwInit) continue;
        if (excludeAowuCrypto && name == myCrypto) continue;
        final override = patched[name];
        final data = override != null
            ? override.readAsBytesSync()
            : f.readBytes();
        if (data == null) continue;
        archive.addFile(ArchiveFile.bytes(name, data));
      }
      for (final entry in patched.entries) {
        if (entry.key == awInit) continue;
        if (excludeAowuCrypto && entry.key == myCrypto) continue;
        if (archive.files.any((f) => f.name == entry.key)) continue;
        archive.addFile(
          ArchiveFile.bytes(entry.key, entry.value.readAsBytesSync()),
        );
      }
      // 新版 libdecjni 的 JNI_OnLoad 会反射调用 AwInit.show(String)V，
      // 而载荷自带的 AwInit 只有构造函数 → 补一个空实现，native 装载才能走完。
      // 嗷呜载荷的 AwInit 是真实类（含 init/context），必须保留原类。
      if (!hasRealAwInit) {
        archive.addFile(ArchiveFile.bytes(awInit, _awInitStub()));
      }
      return Uint8List.fromList(ZipEncoder().encode(archive));
    } catch (_) {
      return null;
    }
  }

  /// `AwInit` 的最小合法 class（Java 6）：只保留默认构造函数，并补
  /// `public static void show(String)` 空实现。
  static Uint8List _awInitStub() {
    final out = <int>[
      0xca,
      0xfe,
      0xba,
      0xbe,
      0x00,
      0x00,
      0x00,
      0x32,
      0x00,
      0x0c,
    ];
    void utf8Text(String text) {
      final bytes = utf8.encode(text);
      out.addAll([
        0x01,
        (bytes.length >> 8) & 0xff,
        bytes.length & 0xff,
        ...bytes,
      ]);
    }

    utf8Text('com/github/catvod/spider/AwInit');
    out.addAll([0x07, 0x00, 0x01]);
    utf8Text('java/lang/Object');
    out.addAll([0x07, 0x00, 0x03]);
    utf8Text('<init>');
    utf8Text('()V');
    utf8Text('Code');
    utf8Text('show');
    utf8Text('(Ljava/lang/String;)V');
    out.addAll([0x0c, 0x00, 0x05, 0x00, 0x06]);
    out.addAll([0x0a, 0x00, 0x02, 0x00, 0x0a]);
    out.addAll([
      0x00,
      0x21,
      0x00,
      0x02,
      0x00,
      0x04,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x02,
    ]);
    // <init>()V：aload_0 / invokespecial #11 / return
    out.addAll([
      0x00,
      0x01,
      0x00,
      0x05,
      0x00,
      0x06,
      0x00,
      0x01,
      0x00,
      0x07,
      0x00,
      0x00,
      0x00,
      0x11,
      0x00,
      0x01,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x05,
      0x2a,
      0xb7,
      0x00,
      0x0b,
      0xb1,
      0x00,
      0x00,
      0x00,
      0x00,
    ]);
    // show(String)V：直接 return
    out.addAll([
      0x00,
      0x09,
      0x00,
      0x08,
      0x00,
      0x09,
      0x00,
      0x01,
      0x00,
      0x07,
      0x00,
      0x00,
      0x00,
      0x0d,
      0x00,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x01,
      0xb1,
      0x00,
      0x00,
      0x00,
      0x00,
    ]);
    out.addAll([0x00, 0x00]);
    return Uint8List.fromList(out);
  }

  /// 已被验证可用的 payload（`className` → 文件名，`*` = 全局默认）。
  Future<Map<String, String>> _payloadIndex(String key) async {
    final cached = _payloadIndexCache[key];
    if (cached != null) return cached;
    final index = <String, String>{};
    final dir = Directory(p.join((await _cacheDir()).path, 'payloads', key));
    final file = File(p.join(dir.path, 'index.json'));
    try {
      if (file.existsSync()) {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map) {
          decoded.forEach((k, v) {
            final name = '${v ?? ''}';
            if (name.isNotEmpty && File(p.join(dir.path, name)).existsSync()) {
              index['$k'] = name;
            }
          });
        }
      }
    } catch (_) {
      // 索引损坏时当作没有：下一次成功会重写
    }
    // 清掉「让某只壳加载失败」的脏记录。
    //
    // 老版本曾把 `*` 无条件当候选，导致某些壳被记到不含它的包上；这些记录会
    // 一直留着，表现为「以前能用、现在一直失败」。精确记录若不含目标类，
    // 说明它是在错误候选上写下的，删除后由本次调用重新扫描出正确包。
    await _dropStaleIndexEntries(key, dir, index);
    _payloadIndexCache[key] = index;
    return index;
  }

  /// 校验并删除 index 里「包中不含目标类」的精确记录。
  Future<void> _dropStaleIndexEntries(
    String key,
    Directory dir,
    Map<String, String> index,
  ) async {
    final stale = <String>[];
    for (final entry in index.entries) {
      if (entry.key == '*') continue; // `*` 在选择时另行校验，见 _payloadCandidates
      final cls = entry.key;
      final wanted = _payloadClassEntries(cls);
      if (wanted.isEmpty) continue;
      final file = File(p.join(dir.path, entry.value));
      if (!file.existsSync()) continue;
      try {
        final names = await _zipNames(file);
        if (!names.any(wanted.contains)) {
          stale.add(cls);
          AppLog.i(
            'jar',
            '清理过期载荷索引 key=$key class=$cls pkg=${entry.value}（包内无该类）',
          );
        }
      } catch (_) {
        // 读不了包就保持原样，交给运行时判定
      }
    }
    if (stale.isEmpty) return;
    for (final cls in stale) {
      index.remove(cls);
    }
    try {
      final file = File(p.join(dir.path, 'index.json'));
      await file.writeAsString(jsonEncode(index), flush: true);
    } catch (_) {
      // 写失败时至少内存里已清掉
    }
  }

  Future<void> _rememberPayload(
    String key,
    String className,
    String path,
  ) async {
    final index = await _payloadIndex(key);
    final name = p.basename(path);
    var changed = false;
    if (index[className] != name) {
      index[className] = name;
      changed = true;
    }
    if (!index.containsKey('*')) {
      index['*'] = name;
      changed = true;
    }
    if (!changed) return;
    try {
      final dir = Directory(p.join((await _cacheDir()).path, 'payloads', key));
      dir.createSync(recursive: true);
      await File(p.join(dir.path, 'index.json'))
          .writeAsString(jsonEncode(index), flush: true);
    } catch (_) {
      // 索引写失败只影响下次选择，不阻断调用
    }
  }

  /// 加固壳类名 → payload 里可能出现的真实类（壳类去掉 Guard / Amns / CAT / DexNative 后缀）。
  List<String> _payloadClassEntries(String? className) {
    if (className == null || className.isEmpty) return const [];
    final full = className.replaceAll('/', '.');
    final simple = full.split('.').last;
    final base = simple.endsWith('Guard')
        ? simple.substring(0, simple.length - 'Guard'.length)
        // 嗷呜系壳（AowuShinidie）：壳类 `WoggAmns` → 真实实现 `Wogg`。
        : simple.endsWith('Amns')
        ? simple.substring(0, simple.length - 'Amns'.length)
        // ★ CAT 系壳（`hban.fuck` 那套）：壳类 `MoggCAT` → 真实实现 `Mogg`。
        //   壳的 `BaseSpiderCAT.<init>` 把 `XxxCAT` 去掉 CAT 得到 `com.github.catvod.spider.Xxx`，
        //   再 `Init.getSpider(target)`；载荷里只有 `Xxx.class`，没有 `XxxCAT.class`。
        //   这里漏掉 CAT 后缀时 `wanted` 只有 `MoggCAT.class`，与载荷永远匹配不上
        //   → `_payloadCandidates` 返回空 → 退回原生解包 → `getSpider` 拿不到实现
        //   → `BaseSpiderCAT.real()` 恒 null → 所有 CAT 站点 homeContent 全 NPE。
        : simple.endsWith('CAT') && simple.length > 'CAT'.length
        ? simple.substring(0, simple.length - 'CAT'.length)
        : simple.endsWith('DexNative')
        ? simple.substring(0, simple.length - 'DexNative'.length)
        : '';
    final names = <String>[full];
    if (base.isNotEmpty) {
      names.add('${full.substring(0, full.length - simple.length)}$base');
    }
    return names.map((e) => '${e.replaceAll('.', '/')}.class').toList();
  }

  /// 把本次原生调用中新产生的解密产物收进 payload 缓存。
  ///
  /// 一次解包就是一份 1.9 MB 的整包：历史实现每搜一次就多存一份，既占盘又会让
  /// shell-shim 的类加载路径变乱。这里按内容去重，并只留最新两份。
  Future<void> _cachePayload(
    String key,
    int startedAtMs, {
    String? className,
  }) async {
    final root = (await _cacheDir()).path;
    final dest = Directory(p.join(root, 'payloads', key));
    if (dest.existsSync()) {
      for (final f in dest.listSync().whereType<File>()) {
        if (p.basename(f.path).contains('.part.jar')) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
    }
    final src = Directory(p.join(root, 'native', 'runtime_dex'));
    if (src.existsSync()) {
      for (final f in src.listSync().whereType<File>()) {
        if (!_isPayloadJar(f)) continue;
        if (f.lastModifiedSync().millisecondsSinceEpoch < startedAtMs - 2000) {
          continue;
        }
        if ((await _zipNames(f)).isEmpty) continue;
        dest.createSync(recursive: true);
        final target = File(p.join(dest.path, p.basename(f.path)));
        if (target.existsSync()) continue;
        final digest = await _fileMd5(f);
        var duplicate = false;
        for (final old in dest.listSync().whereType<File>()) {
          if (!_isPayloadJar(old) || old.lengthSync() != f.lengthSync()) {
            continue;
          }
          if (await _fileMd5(old) == digest) {
            duplicate = true;
            break;
          }
        }
        if (!duplicate) f.copySync(target.path);
      }
    }
    // 壳复用 runtime_dex 里的旧产物时不会再重写文件（mtime 过滤会一份都不收）——
    // payloads 目录因此变空，调用侧就会「payload 已解包却没有候选」。这里按类名补收。
    if (!dest.existsSync() ||
        !dest.listSync().whereType<File>().any((f) => _isPayloadJar(f))) {
      await _adoptRuntimePayloads(key, className: className);
    }
    if (!dest.existsSync()) return;
    final kept =
        dest
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.r2.jar'))
            .toList()
          ..sort(
            (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
          );
    // 只留「索引指向的可用包 + 最新两个 + 最早一个」：新包可能是热更新拉到的不兼容
    // 版本，旧包反而能配当前兼容层，不能只按时间裁。
    final index = await _payloadIndex(key);
    final keepNames = <String>{
      ...index.values,
      for (var i = 0; i < kept.length && i < 2; i++) p.basename(kept[i].path),
      if (kept.isNotEmpty) p.basename(kept.last.path),
    };
    for (final file in kept) {
      if (keepNames.contains(p.basename(file.path))) continue;
      try {
        file.deleteSync();
      } catch (_) {}
    }
  }

  bool _isPayloadJar(File f) {
    final lower = f.path.toLowerCase();
    return lower.endsWith('.r2.jar') && f.lengthSync() > 1024;
  }

  /// 把 `native/runtime_dex` 里已解包、但没进 `payloads/<key>` 的包补进缓存。
  ///
  /// 触发场景（实测）：壳复用同一份解包产物时不再重写文件，`_cachePayload` 的
  /// mtime 过滤会一份都不收 → `payloads/<key>` 为空 → 明明解包成功却找不到候选，
  /// 播放直接报「依赖模拟器进程」。这里按当前壳类名从 runtime_dex 补收。
  Future<void> _adoptRuntimePayloads(String key, {String? className}) async {
    if (className == null || className.isEmpty) return;
    final root = (await _cacheDir()).path;
    final dest = Directory(p.join(root, 'payloads', key));
    if (dest.existsSync() &&
        dest.listSync().whereType<File>().any((f) => _isPayloadJar(f))) {
      return;
    }
    final src = Directory(p.join(root, 'native', 'runtime_dex'));
    if (!src.existsSync()) return;
    final wanted = _payloadClassEntries(className)
        .map((e) => e.toLowerCase())
        .toList();
    if (wanted.isEmpty) return;
    // index.json 里记录的是「本机已验证可用」的包：优先补它，别让热更新拉到的新包顶掉。
    final preferred = <String>{};
    try {
      final indexFile = File(p.join(dest.path, 'index.json'));
      if (indexFile.existsSync()) {
        final decoded = jsonDecode(indexFile.readAsStringSync());
        if (decoded is Map) {
          for (final value in decoded.values) {
            final name = '$value'.trim();
            if (name.isNotEmpty) preferred.add(name);
          }
        }
      }
    } catch (_) {
      // 索引损坏 → 只按时间兜底
    }
    final candidates =
        src.listSync().whereType<File>().where(_isPayloadJar).toList()
          ..sort((a, b) {
            final ap = preferred.contains(p.basename(a.path)) ? 0 : 1;
            final bp = preferred.contains(p.basename(b.path)) ? 0 : 1;
            if (ap != bp) return ap - bp;
            return b.lastModifiedSync().compareTo(a.lastModifiedSync());
          });
    var copied = 0;
    for (final file in candidates) {
      if (copied >= _payloadMaxCandidates) break;
      final names = await _zipNames(file);
      if (names.isEmpty ||
          !names.any((n) => wanted.contains(n.toLowerCase()))) {
        continue;
      }
      try {
        dest.createSync(recursive: true);
        final target = File(p.join(dest.path, p.basename(file.path)));
        if (!target.existsSync()) {
          file.copySync(target.path);
        }
        copied++;
      } catch (_) {
        // 复制失败（占用/磁盘）不阻断：调用侧会退回原生解包
      }
    }
  }

  Future<void> _markNativeOnly(String key, String className) async {
    // 只在本次会话内记住：下次启动会重新尝试 shell-shim（payload 可能已被重新解包）。
    _nativeOnly.add('$key|$className');
  }

  Future<String> _invoke(
    SourceBean site,
    String method,
    List<String> args, {
    bool hold = false,
    bool allowPayloadRetry = true,
    void Function(JarServeHost host, String key)? serveHostListener,
    String? servePoolSuffix,
    void Function(JarSpiderHost host, String text)? onActionHost,
    bool forceAowu = false,
    Future<Map<String, String>?> Function(String)? alistPrompt,
    _PlaybackScanAttempt? scanAttempt,
  }) async {
    if (scanAttempt?.cancelled ?? false) {
      throw SourceException('播放已取消');
    }
    _checkSearchRound();
    if (!await runtime.installed()) {
      final result = await RuntimeInstallPrompt.instance.ensure(
        RuntimeExtension.jvm,
      );
      if (result != RuntimePromptResult.ready) {
        throw SourceException(result.messageFor(RuntimeExtension.jvm));
      }
    }
    final java = await runtime.javaExecutable();
    if (java.isEmpty) throw SourceException('JVM 运行时缺少 Java 可执行文件，请重新安装应用后重试');
    final jvmDir = (await runtime.directory()).path;
    await runtime.ensureShims();
    await _syncCreds(site);

    final raw = await acquireJar(site);
    final key = p.basenameWithoutExtension(raw.path);
    final hasSo = await _jarHasSo(raw);
    final interactiveLogin = method == 'alistLogin';
    if (interactiveLogin && hasSo) return 'skipped';
    final className = _className(site);
    // 只有本次要调用的壳类确实是嗷呜系，才挂 aowu-shim；wex 的 WoggGuard
    // 不能被同一个聚合 jar 里的 Amns 类带偏。
    final aowu = hasSo && (forceAowu || _jarHasAowu(className));
    final realShim = hasSo ? await _realShellShim(raw, className) : null;

    // 加固壳且没有缓存 payload/内置真实实现：先确认 ARM 桥已安装，避免先花几分钟
    // dex2jar 转换、最后才提示「加固壳支持不可用」。
    if (hasSo && realShim == null) {
      final payloads = await _payloadCandidates(
        key,
        className: className,
        preferAssets: true,
      );
      if (payloads.isEmpty && !await ArmBridgeRuntime.instance.installed()) {
        final result = await RuntimeInstallPrompt.instance.ensure(
          RuntimeExtension.guard,
        );
        if (result != RuntimePromptResult.ready) {
          throw SourceException(result.messageFor(RuntimeExtension.guard));
        }
      }
    }

    final jar = await _jarFor(raw);
    final ext = enrichSpiderExt(site.ext, driveTokens?.call() ?? const {});
    final spiderDir = p.join((await _cacheDir()).path, 'spider');

    if (!hasSo) {
      final baseShims = await _baseShims(jvmDir);
      String? jna;
      final asm = p.join(jvmDir, 'd2j', 'asm-9.5.jar');
      if (supportsAListLogin(site) && alistLoginOrigin(site.ext) != null) {
        try {
          if (await File(asm).exists()) jna = await _alistJna();
        } on FileSystemException {
          AppLog.w('jar', '无法读取 AList 登录依赖，继续普通蜘蛛调用');
        }
      }
      if (interactiveLogin && jna == null) return 'skipped';
      final classpath = [
        ...baseShims,
        if (jna != null && !baseShims.contains(jna)) jna,
      ];
      final alistProps = <String>[];
      if (jna != null) {
        final support = await getApplicationSupportDirectory();
        final credentials = p.join(support.path, 'spider-credentials');
        alistProps.add('-Dmisatv.spider.credentialsDir=$credentials');
      }
      // 播放（hold）也必须常驻：普通 jar 的 `playerContent` 同样会回
      // `http://127.0.0.1:9978/proxy?do=bili&…` 这类**宿主代理**地址
      // （哔哩合集 / csp_Bili 就是这样），一次性进程打完结果即退出，地址随即
      // 失效。挂上宿主代理 props，`com.github.catvod.Proxy` 才会监听，
      // 播放器打到该 JVM 的真实端口才有响应。
      if (hold) {
        try {
          return await _runHold(
            java: java,
            classpath: classpath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '256m',
            timeout: Duration(seconds: site.timeout + 120),
            jvmDir: jvmDir,
            extraProps: [...alistProps, ...await _proxyProps(jar)],
            onActionHost: onActionHost,
            scanAttempt: scanAttempt,
          );
        } on SourceException catch (e) {
          if (onActionHost == null) {
            await _releasePlayHostForAttempt(scanAttempt);
          }
          if (scanAttempt?.cancelled ?? false) rethrow;
          // 拿不到常驻 host 时仍退回一次性进程：远程直链的源不受影响。
          AppLog.w(
            'jar',
            '--hold 失败，回退一次性进程 ${site.key} '
                'method=$method: ${shorten(e.message, 160)}',
          );
        }
      } else if (!interactiveLogin) {
        try {
          return await _runServe(
            key: servePoolKeyForJar(
              jarKey: key,
              alistLoginProfile: jna != null,
              suffix: servePoolSuffix,
            ),
            java: java,
            classpath: classpath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '256m',
            timeout: Duration(seconds: site.timeout + 30),
            proxy: false,
            extraProps: alistProps,
            serveHostListener: serveHostListener,
          );
        } on ServeHostException {
          // 常驻进程起不来（JVM 启动失败等）→ 退回一次性进程
        }
      }
      return _runJava(
        java: java,
        classpath: classpath,
        jar: jar,
        className: className,
        method: method,
        ext: ext,
        args: args,
        heap: '256m',
        timeout: interactiveLogin
            ? const Duration(minutes: 3)
            : Duration(seconds: site.timeout + 30),
        jvmDir: jvmDir,
        extraProps: alistProps,
        alistPrompt: alistPrompt,
      );
    }

    // 内置真实实现（winbox `shell-shim/real/<壳名>.jar`）：纯 Java 快路径，
    // 不挂 unidbg（模拟器在 x64 上对 ftyshinidie 系会崩在 toIntPeer(null)），
    // 也不需要 payload/原生桥。
    if (realShim != null) {
      final classpath = [
        p.join(jvmDir, 'shims', 'shell-shim.jar'),
        ...await _baseShims(jvmDir),
      ];
      final baseProps = [
        '-Dtvbox.shellShimClasses=${await _shimSpecWithProxyBridge(realShim)}',
        '-Dtvbox.spiderCacheDir=$spiderDir',
      ];
      if (hold) {
        try {
          return await _runHold(
            java: java,
            classpath: classpath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '384m',
            timeout: Duration(seconds: site.timeout + 120),
            jvmDir: jvmDir,
            extraProps: [...baseProps, ...await _proxyProps(jar)],
            onActionHost: onActionHost,
            scanAttempt: scanAttempt,
          );
        } on SourceException catch (e) {
          if (onActionHost == null) {
            await _releasePlayHostForAttempt(scanAttempt);
          }
          if (scanAttempt?.cancelled ?? false) rethrow;
          // 内置实现与当前壳版本不匹配 → 继续走下面的 payload / 原生路径
          if (!_shimMiss(e.message)) rethrow;
        }
      } else {
        try {
          return await _runServe(
            key: servePoolSuffix == null
                ? '$key|real'
                : '$key|real$servePoolSuffix',
            java: java,
            classpath: classpath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '384m',
            timeout: Duration(seconds: site.timeout + 60),
            proxy: true,
            extraProps: baseProps,
            serveHostListener: serveHostListener,
          );
        } on ServeHostException {
          // 常驻起不来 → 一次性
        } on SourceException catch (e) {
          if (!_shimMiss(e.message)) rethrow;
        }
        try {
          return await _runJava(
            java: java,
            classpath: classpath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '384m',
            timeout: Duration(seconds: site.timeout + 60),
            jvmDir: jvmDir,
            extraProps: [...baseProps, ...await _proxyProps(jar)],
          );
        } on SourceException catch (e) {
          if (!_shimMiss(e.message)) rethrow;
        }
      }
    }

    // 加固壳：优先 shell-shim 纯 Java 快路径（payload 已解包过）。
    // 缓存里可能同时躺着多个版本的 payload（壳会从远端热更新），只有和本机兼容层
    // 匹配的那份才跑得起来；所以逐个候选试，成功即记为该类的可用包。
    final ownPayloads = await _payloadCandidates(
      key,
      className: className,
      preferAssets: true,
    );
    if (ownPayloads.isNotEmpty) {
      // 站点自己的 payload 可能缺少匿名类（桌面解包产物常见），失败后到其它
      // 壳缓存里找同一个真实实现；壳类只是委托，换包通常能直接跑通。
      // 回退搜索只在第一次遇到类不兼容错误时做，正常源不额外扫其它缓存。
      final payloads = <String>[...ownPayloads];
      var fallbackLoaded = false;
      final ownSet = ownPayloads.toSet();
      // 载荷类自带 ARM native（LoadNiMa / MyCrypto / GoProxy）：必须把原生桥挂在
      // 快路径上，并加载「解包时打好补丁」的合成 jar，否则 x64 JVM 一调 native 就
      // UnsatisfiedLinkError / 载荷桥未登记方法。
      final native = await _payloadBridge(java: java, jvmDir: jvmDir);
      final cp = [
        p.join(jvmDir, 'shims', 'shell-shim.jar'),
        if (aowu) p.join(jvmDir, 'shims', 'aowu-shim.jar'),
        ...await _baseShims(jvmDir),
        ...native.classpath,
      ];
      final heap = native.ready ? '768m' : '384m';
      for (var index = 0; index < payloads.length; index++) {
        final payload = payloads[index];
        final shim = native.ready
            ? await _payloadShim(
                payload,
                java: java,
                jvmDir: jvmDir,
                excludeAowuCrypto: aowu,
              )
            : null;
        final aowuShim = aowu ? await _aowuPayloadShim(payload) : null;
        final classes = shim?.path ?? aowuShim?.path ?? payload;
        final baseProps = [
          '-Dtvbox.shellShimClasses=${await _shimSpecWithProxyBridge(classes)}',
          '-Dtvbox.spiderCacheDir=$spiderDir',
          ...native.props,
        ];
        if (hold) {
          try {
            final text = await _runHold(
              java: java,
              classpath: cp,
              jar: jar,
              className: className,
              method: method,
              ext: ext,
              args: args,
              heap: heap,
              timeout: Duration(
                seconds: site.timeout + (native.ready ? 180 : 120),
              ),
              jvmDir: jvmDir,
              extraProps: [...baseProps, ...await _proxyProps(jar)],
              scanAttempt: scanAttempt,
              onActionHost: onActionHost,
            );
            if (text.trim().isNotEmpty) {
              final used = ownSet.contains(payload)
                  ? payload
                  : await _adoptForeignPayload(key, className, payload);
              await _rememberPayload(key, className, used);
            }
            return text;
          } on SourceException catch (e) {
            if (scanAttempt?.cancelled ?? false) rethrow;
            final incompatible = _payloadIncompatible(e.message);
            final candidateFailure =
                _shimMiss(e.message) ||
                incompatible ||
                _looksLikeAowuError(e.message);
            if (!candidateFailure) rethrow;
            if (incompatible) {
              _brokenPayloads.add(payload);
              if (ownSet.contains(payload)) {
                // 本壳的坏包（dex2jar NEW 抽象类误译等）当场隔离：留着只会让每次
                // 调用都白起一只 JVM。隔离后下次从 runtime_dex 收编修复后的新包，
                // 或走原生重解包（见 _quarantinePayload）。
                await _quarantinePayload(payload);
              }
              if (!fallbackLoaded) {
                fallbackLoaded = true;
                payloads.addAll(await _fallbackPayloads(key, className));
              }
            }
            _dropPayload(payload, e.message);
            continue;
          }
        }
        final poolKey =
            '${_servePoolKey(key, payload)}${shim == null ? '' : '|shim'}';
        final runKey = servePoolSuffix == null
            ? poolKey
            : '$poolKey$servePoolSuffix';
        try {
          final text = await _runServe(
            key: runKey,
            java: java,
            classpath: cp,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: heap,
            timeout: Duration(
              seconds: site.timeout + (native.ready ? 120 : 30),
            ),
            proxy: true,
            extraProps: baseProps,
            serveHostListener: serveHostListener,
          );
          if (text.trim().isNotEmpty) {
            final used = ownSet.contains(payload)
                ? payload
                : await _adoptForeignPayload(key, className, payload);
            await _rememberPayload(key, className, used);
          }
          return text;
        } on ServeHostException {
          // 常驻进程起不来（JVM 启动失败等）→ 退回一次性进程
          break;
        } on SourceException catch (e) {
          final incompatible = _payloadIncompatible(e.message);
          final candidateFailure =
              _shimMiss(e.message) ||
              incompatible ||
              _looksLikeAowuError(e.message);
          if (!candidateFailure) rethrow;
          if (incompatible) {
            _brokenPayloads.add(payload);
            if (ownSet.contains(payload)) await _quarantinePayload(payload);
            if (!fallbackLoaded) {
              fallbackLoaded = true;
              payloads.addAll(await _fallbackPayloads(key, className));
            }
          }
          _dropPayload(payload, e.message);
          await _closeServePool(runKey);
        }
      }
      // 所有候选都不行：一次性进程再试第一个未确认损坏的候选（类加载器不同，偶有差异）。
      // 坏包已全部隔离时不要再起一次性进程 —— 直接落到原生重解包。
      final available = payloads
          .where((p) => !_brokenPayloads.contains(p))
          .toList();
      if (available.isNotEmpty) {
        final first = available.first;
        final shim = native.ready
            ? await _payloadShim(
                first,
                java: java,
                jvmDir: jvmDir,
                excludeAowuCrypto: aowu,
              )
            : null;
        final aowuShim = aowu ? await _aowuPayloadShim(first) : null;
        final classes = shim?.path ?? aowuShim?.path ?? first;
        final baseProps = [
          '-Dtvbox.shellShimClasses=${await _shimSpecWithProxyBridge(classes)}',
          '-Dtvbox.spiderCacheDir=$spiderDir',
          ...native.props,
        ];
        try {
          final text = await _runJava(
            java: java,
            classpath: cp,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: heap,
            timeout: Duration(
              seconds: site.timeout + (native.ready ? 120 : 30),
            ),
            jvmDir: jvmDir,
            extraProps: [...baseProps, ...await _proxyProps(jar)],
          );
          if (text.trim().isNotEmpty) {
            final used = ownSet.contains(first)
                ? first
                : await _adoptForeignPayload(key, className, first);
            await _rememberPayload(key, className, used);
          }
          return text;
        } on SourceException catch (e) {
          final incompatible = _payloadIncompatible(e.message);
          final candidateFailure =
              _shimMiss(e.message) ||
              incompatible ||
              _looksLikeAowuError(e.message);
          if (!candidateFailure) rethrow;
          if (incompatible) {
            _brokenPayloads.add(first);
            if (ownSet.contains(first)) await _quarantinePayload(first);
            // 不再直接抛错：坏包已隔离，继续走下面的原生重解包，产出修复后的新包
          } else {
            _dropPayload(first, e.message);
            await _markNativeOnly(key, className);
          }
        }
      }
    }

    // 还没有 payload：只允许一个 unidbg 解包。搜索会并发派发多个加固壳源，
    // 同时起 3 只 768m 的模拟器进程就是「一搜内存就爆」的根因；排队后先到的
    // 解出整包，后面的直接用它的产物走 shell-shim 快路径。
    _checkSearchRound();
    final previousGate = _nativeGate;
    final unlock = Completer<void>();
    _nativeGate = unlock.future;
    await previousGate;
    try {
      _checkSearchRound();
      if (allowPayloadRetry &&
          (await _payloadCandidates(
            key,
            className: className,
            preferAssets: true,
          )).isNotEmpty) {
        unlock.complete();
        return await _invoke(
          site,
          method,
          args,
          hold: hold,
          allowPayloadRetry: false,
          serveHostListener: serveHostListener,
          servePoolSuffix: servePoolSuffix,
          onActionHost: onActionHost,
          forceAowu: forceAowu,
          scanAttempt: scanAttempt,
        );
      }
      final armReady = await ArmBridgeRuntime.instance.installed();
      if (!armReady) {
        final result = await RuntimeInstallPrompt.instance.ensure(
          RuntimeExtension.guard,
        );
        if (result != RuntimePromptResult.ready) {
          throw SourceException(result.messageFor(RuntimeExtension.guard));
        }
      }
      await _ensureNativeDirs();
      final bridge = await runtime.ensureBridgeJar();
      final uniJars = await ArmBridgeRuntime.instance.jarPaths();
      if (uniJars.isEmpty) throw SourceException('加固壳支持不完整，请重新安装应用后重试');
      final startedAt = DateTime.now().millisecondsSinceEpoch;
      final nativeProps = [
        '-Dtvbox.native.backend=dynarmic',
        '-Dtvbox.native.work=${p.join((await _cacheDir()).path, 'native', 'work')}',
        '-Dtvbox.native.patch=${p.join((await _cacheDir()).path, 'native', 'patch')}',
        '-Dtvbox.d2j.java=$java',
        '-Dtvbox.d2j.cp=${_d2jJars(jvmDir)}',
        '-Dtvbox.d2j.cache=${p.join((await _cacheDir()).path, 'native', 'runtime_dex')}',
        '-Dtvbox.spiderCacheDir=$spiderDir',
        ...await _proxyProps(jar),
      ];
      final nativeClasspath = [
        ...await _baseShims(jvmDir),
        bridge.path,
        ...uniJars,
      ];

      // 播放必须让「解包它的这只 JVM」常驻：壳的取流地址指向壳内多线程服务 / 宿主代理，
      // 一次性进程返回后模拟器与代理都已退出，地址必然连不上（用户侧「依赖模拟器进程」）。
      // 这里直接以原生桥跑 `--hold`，成功后地址在整个播放期间始终可达。
      if (hold) {
        String nativeError = '';
        try {
          final text = await _runHold(
            java: java,
            classpath: nativeClasspath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '768m',
            timeout: const Duration(seconds: 300),
            jvmDir: jvmDir,
            extraProps: nativeProps,
            scanAttempt: scanAttempt,
            onActionHost: onActionHost,
          );
          await _cachePayload(key, startedAt, className: className);
          if (onActionHost != null || text.trim().isNotEmpty) return text;
        } on SourceException catch (e) {
          if (scanAttempt?.cancelled ?? false) rethrow;
          nativeError = e.message;
          if (onActionHost == null) {
            await _releasePlayHostForAttempt(scanAttempt);
          }
        }
        // 原生常驻失败（模拟器兼容层/壳看门狗）时仍要跑一次**一次性**原生：
        // 它的结果地址不可用于播放，但这次调用会让壳把 payload 解出来并落进
        // runtime_dex（旧实现正是靠这一步），随后就能按 shell-shim 快路径常驻。
        try {
          await _runJava(
            java: java,
            classpath: nativeClasspath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '768m',
            timeout: const Duration(seconds: 300),
            jvmDir: jvmDir,
            extraProps: nativeProps,
          );
        } on SourceException catch (e) {
          if (scanAttempt?.cancelled ?? false) rethrow;
          if (nativeError.isEmpty) nativeError = e.message;
        } finally {
          await _cachePayload(key, startedAt, className: className);
        }
        // 刚解出的 payload 已进缓存：清掉 native-only 标记后按 shell-shim 快路径
        // 常驻重试一次（只重试一次，避免兼容包死循环）。
        _nativeOnly.remove('$key|$className');
        if (allowPayloadRetry &&
            (await _payloadCandidates(
              key,
              className: className,
              preferAssets: true,
            )).isNotEmpty) {
          unlock.complete();
          return await _invoke(
            site,
            method,
            args,
            hold: true,
            allowPayloadRetry: false,
            serveHostListener: serveHostListener,
            servePoolSuffix: servePoolSuffix,
            onActionHost: onActionHost,
            forceAowu: forceAowu,
            scanAttempt: scanAttempt,
          );
        }
        throw SourceException(
          nativeError.isEmpty
              ? '该加固壳的取流地址依赖模拟器进程，暂不支持播放；请重试一次（payload 已解包）'
              : '加固壳取流进程启动失败：$nativeError',
        );
      }

      String nativeResult;
      try {
        try {
          nativeResult = await _runJava(
            java: java,
            classpath: nativeClasspath,
            jar: jar,
            className: className,
            method: method,
            ext: ext,
            args: args,
            heap: '768m',
            timeout: const Duration(seconds: 300),
            jvmDir: jvmDir,
            extraProps: nativeProps,
          );
        } finally {
          await _cachePayload(key, startedAt, className: className);
          // 下次调用自动走 shell-shim；本次已返回原生结果
        }
        return nativeResult;
      } on SourceException {
        // 嗷呜系壳的专有原生加密库在桌面装不起来（awenc 只支持 64 位 Dalvik），
        // 但这次调用已经把真实实现解包落盘。立刻改走 shell-shim 快路径：标准
        // 加密（MD5/SHA/HMAC/AES）由纯 Java 影子类接管，不再整源失败。
        if (aowu &&
            allowPayloadRetry &&
            (await _payloadCandidates(
              key,
              className: className,
              preferAssets: true,
            )).isNotEmpty) {
          unlock.complete();
          return await _invoke(
            site,
            method,
            args,
            hold: hold,
            allowPayloadRetry: false,
            serveHostListener: serveHostListener,
            servePoolSuffix: servePoolSuffix,
            onActionHost: onActionHost,
            forceAowu: forceAowu,
            scanAttempt: scanAttempt,
          );
        }
        rethrow;
      }
    } finally {
      if (!unlock.isCompleted) unlock.complete();
    }
  }

  /// 常规壳路径失败后的嗷呜兜底：只在接口本身失败、包里确实带 awenc/awdm、
  /// 且本次壳类不是嗷呜系（`*Amns` / `Aowu`）时才重试一次。
  ///
  /// 这是「wex 先用 wex 的思路，失败后再借嗷呜的修复思路」，不是把所有壳都
  /// 当成嗷呜来解包。
  Future<String> _invokeWithAowuFallback(
    SourceBean site,
    String method,
    List<String> args, {
    bool hold = false,
    bool allowPayloadRetry = true,
    void Function(JarServeHost host, String key)? serveHostListener,
    String? servePoolSuffix,
    _PlaybackScanAttempt? scanAttempt,
    void Function(JarSpiderHost host, String text)? onActionHost,
  }) async {
    if (scanAttempt?.cancelled ?? false) {
      throw SourceException('播放已取消');
    }
    _checkSearchRound();
    try {
      return await _invoke(
        site,
        method,
        args,
        hold: hold,
        allowPayloadRetry: allowPayloadRetry,
        serveHostListener: serveHostListener,
        servePoolSuffix: servePoolSuffix,
        scanAttempt: scanAttempt,
        onActionHost: onActionHost,
      );
    } on SourceException catch (e) {
      if (scanAttempt?.cancelled ?? false) rethrow;
      if (supportsAListLogin(site) && e.message.contains(_alistExpired)) {
        _alistReady.remove(site.key);
      }
      if (!_looksLikeAowuError(e.message)) rethrow;
      final className = _className(site);
      if (_jarHasAowu(className)) rethrow;
      File? raw;
      try {
        raw = await acquireJar(site);
      } catch (_) {
        raw = null;
      }
      var hasLibs = false;
      if (raw != null) {
        try {
          hasLibs = await _jarHasAowuLibs(raw);
        } catch (_) {
          hasLibs = false;
        }
      }
      if (!hasLibs) rethrow;
      AppLog.w(
        'jar',
        '常规路径失败，按嗷呜思路重试 class=$className '
            'msg=${shorten(e.message, 160)}',
      );
      return await _invoke(
        site,
        method,
        args,
        hold: hold,
        allowPayloadRetry: false,
        serveHostListener: serveHostListener,
        servePoolSuffix: servePoolSuffix,
        onActionHost: onActionHost,
        forceAowu: true,
        scanAttempt: scanAttempt,
      );
    }
  }

  /// 常驻（`--hold`）：打完结果不退出，让壳内取流服务/宿主代理活着，供播放器取流。
  Future<String> _runHold({
    required String java,
    required List<String> classpath,
    required String jar,
    required String className,
    required String method,
    required String ext,
    required List<String> args,
    required String heap,
    required Duration timeout,
    required String jvmDir,
    List<String> extraProps = const [],
    _PlaybackScanAttempt? scanAttempt,
    void Function(JarSpiderHost host, String text)? onActionHost,
  }) async {
    final playbackScanDialogs =
        scanAttempt != null &&
        method == 'playerContent' &&
        args.isNotEmpty &&
        _usesWindowsNativePlaybackScan(args.first);
    final persistSpiderPreferences = _persistSpiderPreferences(classpath);
    final argv = <String>[
      '-noverify',
      '-Xms16m',
      '-Xmx$heap',
      '-XX:MaxMetaspaceSize=128m',
      '-XX:+UseSerialGC',
      '-XX:TieredStopAtLevel=1',
      // ExitGuard 依赖 SecurityManager 拦截载荷的 System.exit；JDK 17
      // 必须显式 allow，否则 setSecurityManager 直接抛 UnsupportedOperationException。
      '-Djava.security.manager=allow',
      '-Dfile.encoding=UTF-8',
      '-Dsun.stdout.encoding=UTF-8',
      '-Dsun.stderr.encoding=UTF-8',
      if (playbackScanDialogs) '-Dmisatv.spider.playbackScanDialogs=true',
      if (persistSpiderPreferences) '-Dmisatv.spider.persistPreferences=true',
      '--add-opens=java.base/java.lang=ALL-UNNAMED',
      '--add-opens=java.base/java.lang.reflect=ALL-UNNAMED',
      '--add-opens=java.base/java.lang.invoke=ALL-UNNAMED',
      '--add-opens=java.base/java.util=ALL-UNNAMED',
      '--add-opens=java.base/java.util.concurrent=ALL-UNNAMED',
      '--add-opens=java.base/java.io=ALL-UNNAMED',
      '--add-opens=java.base/java.net=ALL-UNNAMED',
      '--add-opens=java.base/java.nio=ALL-UNNAMED',
      '--add-opens=java.base/java.security=ALL-UNNAMED',
      '--add-opens=java.base/java.text=ALL-UNNAMED',
      '--add-opens=java.base/sun.net.www.protocol.jar=ALL-UNNAMED',
      ...extraProps,
      ...ProxyRuntime.instance.jvmProps,
      '-cp',
      classpath.join(';'),
      'SpiderHost',
      '--hold',
      jar,
      className,
      method,
      ext,
      ...args,
    ];
    argv.insert(0, await _jvmErrorFile());
    if (scanAttempt?.cancelled ?? false) {
      throw SourceException('播放已取消');
    }
    final environment = _spiderUtf8Environment(argv, [ext, ...args]);
    try {
      final host = await JarSpiderHost.start(
        java: java,
        argv: argv,
        environment: environment,
        timeout: timeout,
        allowEmptyResult: onActionHost != null,
      );
      if (scanAttempt?.cancelled ?? false) {
        await host.close();
        throw SourceException('播放已取消');
      }
      if (playbackScanDialogs) {
        _pendingPlayHost = host;
        host.onPlaybackUserCancel = () => scanAttempt.cancelled = true;
        final dialogs = _JarPlaybackDialogBridge(host);
        host.onEvent = dialogs.onEvent;
        host.onClosed = dialogs.close;
      }
      // JVM 会先在 stderr 报实际绑定端口（[host-proxy] listening port=）；
      // 还没报到时用确定性端口兜底，报到了就不覆盖（端口冲突会退化到临时端口）。
      //
      // ★ 兜底必须用**与 `_proxyProps` 完全相同的 key**（jar 的完整路径）。
      // `-Dtvbox.proxy.port` 是按 `_proxyPort(jarPath)` 算的；这里若拿
      // `basenameWithoutExtension` 再算一次，两者是不同的端口（实测同一份 jar：
      // 完整路径 → 19980，basename → 19976）。当 stubs 的 `com.github.catvod.Proxy`
      // 没能起监听、stderr 没有 `[host-proxy]` 那行时，`rewriteLocalProxy` 会把壳吐出的
      // `127.0.0.1:<壳端口>/proxy?do=bili…` 改写到这个**没人监听**的兜底端口，
      // 播放器拿到连接被拒 → 「invalid or unsupported media」（高中课堂 / B站线路实测）。
      if (host.proxyPort <= 0) {
        host.proxyPort = _proxyPort(jar);
      }
      String text;
      try {
        text = await host.firstResult(timeout);
      } catch (e) {
        final tail = host.errorTail;
        await host.close();
        if (identical(_pendingPlayHost, host)) _pendingPlayHost = null;
        if (scanAttempt?.cancelled ?? false) {
          throw SourceException('扫码授权已取消');
        }
        // 只有真正的 JVM 崩溃才算 payload 不兼容；蜘蛛自己的业务异常（如
        // JSONException: JSONObject["data"] not found）不能把候选包丢掉，
        // 否则整个会话都会退化成一次性进程（取流地址随进程退出立即失效）。
        if (_jvmCrashed(tail)) {
          AppLog.e(
            'jar',
            '--hold JVM 崩溃 class=$className method=$method ${_crashKind(tail)}',
          );
          throw SourceException(
            'JVM 崩溃（${_crashKind(tail)}），该 payload 与本机兼容层不匹配',
          );
        }
        final described = JarSpiderHost.describe(_lastHostErrors(host));
        final friendly = await _errorText('', tail);
        AppLog.e(
          'jar',
          '--hold 失败 class=$className method=$method: ${shorten(friendly, 300)}',
        );
        throw SourceException(
          friendly == 'JAR 蜘蛛执行失败' || friendly.isEmpty
              ? (described.isEmpty ? '取流进程启动失败' : described)
              : friendly,
        );
      }
      if (text.isEmpty && onActionHost == null) {
        final tail = host.errorTail;
        await host.close();
        if (identical(_pendingPlayHost, host)) _pendingPlayHost = null;
        final message = await _errorText('', tail);
        AppLog.e(
          'jar',
          '--hold 无输出 class=$className method=$method: ${shorten(message, 300)}',
        );
        throw SourceException(message);
      }
      if (scanAttempt?.cancelled ?? false) {
        await host.close();
        if (identical(_pendingPlayHost, host)) _pendingPlayHost = null;
        throw SourceException('扫码授权已取消');
      }
      AppLog.i(
        'jar',
        '--hold 就绪 class=$className method=$method pid=${host.pid} '
            'proxy=${host.proxyPort}',
      );
      if (onActionHost != null) {
        onActionHost(host, text);
      } else {
        _playHost = host;
      }
      if (identical(_pendingPlayHost, host)) _pendingPlayHost = null;
      return text;
    } on ProcessException catch (e) {
      throw SourceException('JVM 启动失败：${e.message}');
    }
  }

  List<String> _lastHostErrors(JarSpiderHost host) {
    final tail = host.errorTail;
    return tail.isEmpty ? const [] : tail.split('\n');
  }

  // ---------------------------------------------------------------------------
  // 常驻 browse / search host（`SpiderHost --serve`）
  // ---------------------------------------------------------------------------

  /// 走常驻 host 调一次方法。host 起不来时抛 [ServeHostException] 让上层退回一次性进程；
  /// 调用本身失败（超时 / 进程退出 / 蜘蛛异常）统一转成 [SourceException]。
  Future<String> _runServe({
    required String key,
    required String java,
    required List<String> classpath,
    required String jar,
    required String className,
    required String method,
    required String ext,
    required List<String> args,
    required String heap,
    required Duration timeout,
    required bool proxy,
    List<String> extraProps = const [],
    void Function(JarServeHost host, String key)? serveHostListener,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      _checkSearchRound();
      final host = await _acquireServeHost(
        key: key,
        java: java,
        classpath: classpath,
        jar: jar,
        heap: heap,
        proxy: proxy,
        extraProps: extraProps,
      );
      _checkSearchRound();
      _touchServe(key);
      final searchCall = Zone.current[searchRoundZoneKey] is int;
      if (searchCall) host.searchInflight++;
      ServeReply reply;
      try {
        reply = await host.call(
          className: className,
          method: method,
          args: [ext, ...args],
          timeout: _effectiveTimeout(timeout),
        );
      } on ServeHostException catch (e) {
        // 壳内的守护线程会自行退出（加固壳看门狗）/偶发崩溃：与 payload 无关。
        // 先做一次 __ping__ 健康复查：只是管道抖动就复用当前 host；确认半死
        // 才剔除并重建，避免一次偶发失败就丢掉已经解完挑战、拿到 Cookie 的实例。
        if (attempt == 0) {
          final healthy = await host.ping();
          if (!healthy) {
            AppLog.w(
              'jar',
              '常驻 spider host 健康检查失败，重建 key=$key pid=${host.pid}：${e.message}',
            );
            await _dropServeHost(key, host);
          }
          continue;
        }
        if (e.message.contains('已断开') || e.message.contains('已退出')) {
          rethrow;
        }
        throw SourceException('常驻蜘蛛调用失败：${e.message}');
      } finally {
        if (searchCall) host.searchInflight--;
      }
      _touchServe(key);
      if (!reply.ok) {
        throw SourceException(await _errorText(reply.data, host.errorTail));
      }
      final text = reply.data.trim();
      // 让播放回退拿到「真正执行过这次调用」的 host（同一个 SpiderPool 实例）。
      // 即使返回空串也要回调：预热用的 homeContent 可能返回空，但实例已经
      // 解完挑战、Cookie 也已就位。
      serveHostListener?.call(host, key);
      return text;
    }
    throw SourceException('常驻蜘蛛调用失败');
  }

  Future<JarServeHost> _acquireServeHost({
    required String key,
    required String java,
    required List<String> classpath,
    required String jar,
    required String heap,
    required bool proxy,
    required List<String> extraProps,
  }) async {
    _checkSearchRound();
    final pool = _servePools.putIfAbsent(key, () => <JarServeHost>[]);
    pool.removeWhere((host) => !host.alive || host.wedged);

    // 有空闲 host 就直接复用：顺序搜索（一次只派一个请求）不该反复冷启 JVM。
    // 只有全部在忙、且还没到上限时才多开一只换并行度。
    //
    // 空闲超过 15 秒的 host 先做一次 __ping__：进程可能还活着但主线程已经卡死，
    // 只按 alive 复用会把后续请求一起拖到超时。健康检查失败则剔除重建。
    for (final host in pool.toList()) {
      if (host.inflight != 0) continue;
      if (DateTime.now().difference(host.lastUsedAt) >
          const Duration(seconds: 15)) {
        final healthy = await host.ping();
        if (!healthy) {
          AppLog.w('jar', '常驻 spider host 健康检查失败，剔除 key=$key pid=${host.pid}');
          pool.remove(host);
          await host.killNow();
          continue;
        }
      }
      return host;
    }

    final starting = _serveStarting[key] ?? 0;
    final poolMax = _servePoolMaxFor(key);
    if (pool.length + starting < poolMax) {
      _serveStarting[key] = starting + 1;
      try {
        _checkSearchRound();
        final seq = _serveHostSeq[key] ?? 0;
        _serveHostSeq[key] = seq + 1;
        // 播放 host 占 _proxyPort(key)，serve host 从 +1 起错开，避免端口冲突。
        final port = _proxyPort(key) + 1 + (seq % 12) * 2;
        final argv = <String>[
          '-noverify',
          '-Xms16m',
          '-Xmx$heap',
          '-XX:MaxMetaspaceSize=128m',
          '-XX:+UseSerialGC',
          // ExitGuard 依赖 SecurityManager 拦截载荷的 System.exit；JDK 17
          // 必须显式 allow，否则 setSecurityManager 直接抛 UnsupportedOperationException。
          '-Djava.security.manager=allow',
          // 常驻 --serve 会连续处理浏览 / 搜索 / 详情，不再限制 C1-only：
          // 允许分层编译进入 C2，JSON / HTML 解析的稳态速度更好。一次性
          // 进程与 --hold 仍保留 TieredStopAtLevel=1，优先快启动。
          '-Dfile.encoding=UTF-8',
          '-Dsun.stdout.encoding=UTF-8',
          '-Dsun.stderr.encoding=UTF-8',
          if (_persistSpiderPreferences(classpath))
            '-Dmisatv.spider.persistPreferences=true',
          '--add-opens=java.base/java.lang=ALL-UNNAMED',
          '--add-opens=java.base/java.lang.reflect=ALL-UNNAMED',
          '--add-opens=java.base/java.lang.invoke=ALL-UNNAMED',
          '--add-opens=java.base/java.util=ALL-UNNAMED',
          '--add-opens=java.base/java.util.concurrent=ALL-UNNAMED',
          '--add-opens=java.base/java.io=ALL-UNNAMED',
          '--add-opens=java.base/java.net=ALL-UNNAMED',
          '--add-opens=java.base/java.nio=ALL-UNNAMED',
          '--add-opens=java.base/java.security=ALL-UNNAMED',
          '--add-opens=java.base/java.text=ALL-UNNAMED',
          '--add-opens=java.base/sun.net.www.protocol.jar=ALL-UNNAMED',
          ...extraProps,
          ...ProxyRuntime.instance.jvmProps,
          if (proxy) ...[
            '-Dtvbox.proxy.port=$port',
            '-Dtvbox.proxy.entry=http://127.0.0.1:$port/proxy',
          ],
          '-cp',
          classpath.join(';'),
          'SpiderHost',
          '--serve',
          jar,
        ];
        argv.insert(0, await _jvmErrorFile());
        final started = await JarServeHost.start(java: java, argv: argv);
        pool.add(started);
        _touchServe(key);
      } catch (e) {
        // 起不来就继续用池里已有的 host；池空时由下面抛错让上层回退
      } finally {
        final left = (_serveStarting[key] ?? 1) - 1;
        if (left <= 0) {
          _serveStarting.remove(key);
        } else {
          _serveStarting[key] = left;
        }
      }
    }

    if (pool.isEmpty) throw ServeHostException('常驻蜘蛛进程启动失败');
    // 池已满（或刚启动失败）：不再把请求塞给正忙的 JVM。
    //
    // 每只 host 的主线程是**串行**处理请求的，塞进去只会排在别人后面等；
    // 一旦前面那个请求超时，整只进程在过去会连带被杀，排队的所有源一起失败
    // —— 这就是「订阅里 JAR 源一多就丢结果」的根因。
    //
    // 现在改为等待池里出现空闲 host（下面 _waitServeIdle），让并发度真正
    // 等于池大小，而不是表面并发、实际串行。
    final idle = await _waitServeIdle(key, pool);
    if (idle == null) {
      // 等不到空闲（全部卡死 / 被取消）：报错让上层回退一次性进程。
      throw ServeHostException('常驻蜘蛛池繁忙，未取得可用进程');
    }
    return idle;
  }

  /// 等待池里出现一只空闲（`inflight == 0`）的 host。
  ///
  /// [timeout] 到点或当前搜索轮次作废时返回 null，由调用方决定怎么降级。
  /// 每 [_servePollInterval] 轮询一次：host 的 inflight 由 stdout 应答驱动，
  /// 没有现成的完成信号可订阅，轮询比给每个 host 挂监听器改动更小、也更稳。
  Future<JarServeHost?> _waitServeIdle(
    String key,
    List<JarServeHost> pool, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      _checkSearchRound();
      pool.removeWhere((host) => !host.alive || host.wedged);
      for (final host in pool) {
        if (host.inflight == 0) return host;
      }
      if (pool.isEmpty) return null;
      if (DateTime.now().isAfter(deadline)) {
        AppLog.w('jar', '等待常驻 host 空闲超时 key=$key，回退一次性进程');
        return null;
      }
      await Future<void>.delayed(_servePollInterval);
    }
  }

  /// 剔除一只确认不健康的 host：先从池里摘掉，再结束进程；
  /// 如果它正好是播放 pin 住的 host，同步解除 pin，避免后续继续引用死进程。
  Future<void> _dropServeHost(String key, JarServeHost host) async {
    final pool = _servePools[key];
    pool?.remove(host);
    if (pool != null && pool.isEmpty) {
      _servePools.remove(key);
      _serveIdleTimers.remove(key)?.cancel();
    }
    if (identical(_playServeHost, host)) {
      _playServeHost = null;
      _playServeKey = null;
      _playServeBorrowed = false;
      _playReaper?.cancel();
      _playReaper = null;
    }
    await host.killNow();
  }

  /// serve 池按「jar + payload 包」分开：不同 payload 起的 JVM 类路径不同，不能混用。
  String _servePoolKey(String key, String payload) =>
      '$key|${p.basename(payload)}';

  void _touchServe(String key) {
    _serveIdleTimers.remove(key)?.cancel();
    _serveIdleTimers[key] = Timer(_serveIdleTimeout, () {
      unawaited(_closeServePool(key));
    });
  }

  /// 空闲后释放 serve host：搜索结束一段时间就把内存还给系统；还有请求时不关。
  Future<void> _closeServePool(String key) async {
    _serveIdleTimers.remove(key)?.cancel();
    final pool = _servePools[key];
    if (pool == null) return;
    if (key == _playServeKey) {
      // 正在为播放提供 /chunk 取流：解除 pin 之前不能回收这只 JVM。
      _touchServe(key);
      return;
    }
    if (pool.any((host) => host.inflight > 0)) {
      _touchServe(key);
      return;
    }
    _servePools.remove(key);
    await Future.wait(pool.map((host) => host.close()));
  }

  /// 把已登录网盘凭据同步成 jar 系蜘蛛期望的落盘格式（不写就报「还没有配置夸克 Cookie」）。
  Future<void> _syncCreds(SourceBean site) async {
    try {
      final cache = await _cacheDir();
      await SpiderEnv.sync(
        spiderCacheDir: p.join(cache.path, 'spider'),
        cookies: driveTokens?.call() ?? const {},
        seed: driveSeed?.call() ?? const {},
        dataDir: p.dirname(cache.path),
        ext: site.ext,
      );
    } catch (e, s) {
      // 同步失败不阻断调用：没有凭据时蜘蛛会给出自己的提示文案
      AppLog.w('jar', '网盘凭据落盘失败（蜘蛛可能提示未登录）', e, s);
    }
  }

  /// 一次性 JVM 的统一入口：搜索轮次检查 + 全局并发闸门。
  ///
  /// 失效源会退回一次性进程；如果没有闸门，一轮搜索会同时起几十只 JVM，
  /// 每只都要重新加载 stubs / 蜘蛛 jar，磁盘和 CPU 会互相拖慢，表现为
  /// 「搜索越搜越慢、播放也跟着卡」。
  Future<String> _runJava({
    required String java,
    required List<String> classpath,
    required String jar,
    required String className,
    required String method,
    required String ext,
    required List<String> args,
    required String heap,
    required Duration timeout,
    required String jvmDir,
    List<String> extraProps = const [],
    Future<Map<String, String>?> Function(String)? alistPrompt,
  }) async {
    _checkSearchRound();
    await _acquireOneShotSlot();
    try {
      _checkSearchRound();
      return await _runJavaInner(
        java: java,
        classpath: classpath,
        jar: jar,
        className: className,
        method: method,
        ext: ext,
        args: args,
        heap: heap,
        timeout: _effectiveTimeout(timeout),
        jvmDir: jvmDir,
        extraProps: extraProps,
        alistPrompt: alistPrompt,
      );
    } finally {
      _releaseOneShotSlot();
    }
  }

  Future<String> _runJavaInner({
    required String java,
    required List<String> classpath,
    required String jar,
    required String className,
    required String method,
    required String ext,
    required List<String> args,
    required String heap,
    required Duration timeout,
    required String jvmDir,
    List<String> extraProps = const [],
    Future<Map<String, String>?> Function(String)? alistPrompt,
  }) async {
    final useHost = extraProps.any(
      (prop) => prop.startsWith('-Dmisatv.spider.credentialsDir='),
    );
    final argv = <String>[
      '-noverify',
      '-Xms16m',
      '-Xmx$heap',
      '-XX:MaxMetaspaceSize=128m',
      '-XX:+UseSerialGC',
      '-XX:TieredStopAtLevel=1',
      // ExitGuard 依赖 SecurityManager 拦截载荷的 System.exit；JDK 17
      // 必须显式 allow，否则 setSecurityManager 直接抛 UnsupportedOperationException。
      '-Djava.security.manager=allow',
      '-Dfile.encoding=UTF-8',
      '-Dsun.stdout.encoding=UTF-8',
      '-Dsun.stderr.encoding=UTF-8',
      if (_persistSpiderPreferences(classpath))
        '-Dmisatv.spider.persistPreferences=true',
      '--add-opens=java.base/java.lang=ALL-UNNAMED',
      '--add-opens=java.base/java.lang.reflect=ALL-UNNAMED',
      '--add-opens=java.base/java.lang.invoke=ALL-UNNAMED',
      '--add-opens=java.base/java.util=ALL-UNNAMED',
      '--add-opens=java.base/java.util.concurrent=ALL-UNNAMED',
      '--add-opens=java.base/java.io=ALL-UNNAMED',
      '--add-opens=java.base/java.net=ALL-UNNAMED',
      '--add-opens=java.base/java.nio=ALL-UNNAMED',
      '--add-opens=java.base/java.security=ALL-UNNAMED',
      '--add-opens=java.base/java.text=ALL-UNNAMED',
      '--add-opens=java.base/sun.net.www.protocol.jar=ALL-UNNAMED',
      ...extraProps,
      ...ProxyRuntime.instance.jvmProps,
      '-cp',
      classpath.join(';'),
      useHost ? 'SpiderHost' : 'SpiderRunner',
      jar,
      className,
      method,
      ext,
      ...args,
    ];
    argv.insert(0, await _jvmErrorFile());
    final environment = useHost
        ? _spiderUtf8Environment(argv, [ext, ...args])
        : null;
    try {
      final result = await _runProcess(
        java,
        argv,
        timeout: timeout,
        alistPrompt: alistPrompt,
        environment: environment,
      );
      final stdoutText = result.stdout.trim();
      if (result.timedOut) {
        AppLog.e('jar', '一次性进程超时 class=$className method=$method');
        throw SourceException('JAR 蜘蛛执行超时（$method）');
      }
      if (result.exitCode != 0) {
        // Source-only PRs still bundle the upstream host without the login bridge.
        if (method == 'alistLogin' &&
            result.stderr.contains('unknown method: alistLogin')) {
          return 'skipped';
        }
        if (_jvmCrashed(result.stderr)) {
          AppLog.e(
            'jar',
            '一次性进程崩溃 class=$className method=$method ${_crashKind(result.stderr)}',
          );
          throw SourceException(
            'JVM 崩溃（${_crashKind(result.stderr)}），该 payload 与本机兼容层不匹配',
          );
        }
        final message = await _errorText(stdoutText, result.stderr);
        AppLog.e(
          'jar',
          '一次性进程失败 class=$className method=$method: ${shorten(message, 300)}',
        );
        throw SourceException(message);
      }
      if (stdoutText.isEmpty) {
        throw SourceException(await _errorText('', result.stderr));
      }
      return stdoutText;
    } on ProcessException catch (e) {
      throw SourceException('JVM 启动失败：${e.message}');
    }
  }

  Map<String, String>? _spiderUtf8Environment(
    List<String> argv,
    List<String> invocation,
  ) {
    if (!Platform.isWindows) return null;
    // Windows JDK 17 decodes argv using the native code page. Send a lossless
    // copy of Unicode arguments while keeping argv compatible with older JARs.
    final environment = <String, String>{
      for (final (index, arg) in invocation.indexed)
        if (arg.codeUnits.any((unit) => unit > 0x7f))
          'MISATV_SPIDER_UTF8_ARG_$index': base64Encode(utf8.encode(arg)),
    };
    if (environment.isEmpty) return null;
    argv.insert(0, '-Dmisatv.spider.utf8Args=true');
    return environment;
  }

  Future<List<String>> _proxyProps(String jarPath) async {
    final port = _proxyPort(jarPath);
    // 入口直接指向**本 JVM 自己的宿主代理**（`com.github.catvod.Proxy` 在 stubs 里，
    // 绑 -Dtvbox.proxy.port，路径只认 /proxy）。旧版 Electron 宿主写的是
    // `http://127.0.0.1:9978/proxy/<port>`，再由 9978 转发回各 JVM —— 我们没有那层中继，
    // 直接自指即可：常驻进程活着期间地址始终可达。
    return [
      '-Dtvbox.proxy.port=$port',
      '-Dtvbox.proxy.entry=http://127.0.0.1:$port/proxy',
    ];
  }

  int _proxyPort(String key) {
    var h = 0;
    for (final c in key.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return 19970 + h % 30;
  }

  String _d2jJars(String jvmDir) {
    return Directory(p.join(jvmDir, 'd2j'))
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.jar'))
        .map((f) => f.path)
        .join(';');
  }

  Future<_ProcResult> _runProcess(
    String exe,
    List<String> args, {
    required Duration timeout,
    Future<Map<String, String>?> Function(String)? alistPrompt,
    Map<String, String>? environment,
  }) async {
    final proc = await Process.start(exe, args, environment: environment);
    final stdout = proc.stdout.transform(utf8.decoder);
    (Object, StackTrace)? promptError;
    const promptPrefix = '[AListLogin] ';
    final outFuture = alistPrompt == null
        ? stdout.join()
        : stdout.transform(const LineSplitter()).asyncMap((line) async {
            if (!line.startsWith(promptPrefix)) return '$line\n';
            try {
              final credentials = await alistPrompt(
                line.substring(promptPrefix.length),
              );
              proc.stdin.writeln(jsonEncode(credentials));
              await proc.stdin.flush();
            } catch (error, stack) {
              promptError = (error, stack);
              proc.kill();
            }
            return '';
          }).join();
    final errFuture = proc.stderr.transform(utf8.decoder).join();
    // d2j / dex 修复 / 一次性 SpiderRunner 都属于内部运行时：应用崩溃时
    // 跟着 Job Object 一起结束，避免残留 java.exe 锁住缓存目录。
    await ProcessJob.adopt(proc.pid);
    var timedOut = false;
    var exitCode = -1;
    try {
      exitCode = await proc.exitCode.timeout(timeout);
    } on TimeoutException {
      timedOut = true;
      try {
        proc.kill();
      } catch (_) {}
    }
    String out = '';
    String err = '';
    try {
      out = await outFuture.timeout(const Duration(seconds: 10));
    } catch (_) {}
    try {
      err = await errFuture.timeout(const Duration(seconds: 10));
    } catch (_) {}
    final failure = promptError;
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    return _ProcResult(
      exitCode: exitCode,
      stdout: out,
      stderr: err,
      timedOut: timedOut,
    );
  }

  /// 桌面 shell-shim 跑不动这份 payload 的典型类错误（缺匿名类 / 类版本不兼容）。
  /// 这类失败换一份 payload 通常就好了，不应直接放弃整个源。
  bool _payloadIncompatible(String message) {
    return message.contains(
          'Must only create direct subclasses of TypeToken',
        ) ||
        message.contains('InstantiationError') ||
        message.contains('AbstractMethodError') ||
        message.contains('IncompatibleClassChangeError');
  }

  /// 与 payload 兼容性相关的失败：换下一个候选包还有机会。
  bool _shimMiss(String message) {
    return isJarShimMissMessage(message) ||
        _payloadIncompatible(message) ||
        _payloadCrash(message);
  }

  /// payload 把 JVM 直接拖崩（hs_err / 进程消失 / 看门狗退出）。
  ///
  /// 这类失败换进程重试同一个包没有意义：只有换包（或重新解包）才可能恢复。
  bool _payloadCrash(String message) {
    return message.contains('常驻蜘蛛进程已退出') ||
        message.contains('常驻蜘蛛进程已断开') ||
        message.contains('JVM 崩溃') ||
        message.contains('EXCEPTION_ACCESS_VIOLATION') ||
        message.contains('SIGSEGV');
  }

  /// 确认是崩溃型失败的候选包，本会话内不再尝试。
  void _dropPayload(String path, String message) {
    if (_payloadCrash(message)) _brokenPayloads.add(path);
  }

  /// 把「本壳自己的坏 payload」移出候选目录（改名为 `<包>.bad`）。
  ///
  /// 触发场景（实测）：旧版解包产物在同一会话里没跑到 DexJarRepair（或修复失败，
  /// 但 `.fix.ok` 标记已写），缓存里留下 `NEW b1/g`（abstract）这类 dex2jar 误译；
  /// 每次调用都只能报 `InstantiationError` / `TypeToken`，而且换包回退会把它永久
  /// 留在候选里。隔离后下一次进源没有候选 → 走原生重解包，新产物会经
  /// `BaseDexClassLoader.finalizeProduct` → `DexJarRepair` 真正修好。
  ///
  /// 只隔离本 key 目录里的包：从别的壳借来的包失败后不能动别人的缓存。
  Future<void> _quarantinePayload(String path) async {
    _brokenPayloads.add(path);
    final key = p.basename(p.dirname(path));
    try {
      final file = File(path);
      if (file.existsSync()) {
        final bad = File('$path.bad');
        try {
          if (bad.existsSync()) bad.deleteSync();
        } catch (_) {}
        file.renameSync(bad.path);
      }
    } catch (_) {}
    try {
      final shim = File('$path.shim.jar');
      if (shim.existsSync()) shim.deleteSync();
    } catch (_) {}
    // 同一产物在 native/runtime_dex 里还有一份（同名 md5）：一并移走，
    // 否则 _adoptRuntimePayloads 收编时又会把坏包捞回来。
    try {
      final source = File(
        p.join(
          (await _cacheDir()).path,
          'native',
          'runtime_dex',
          p.basename(path),
        ),
      );
      if (source.existsSync()) {
        final bad = File('${source.path}.bad');
        try {
          if (bad.existsSync()) bad.deleteSync();
        } catch (_) {}
        source.renameSync(bad.path);
      }
    } catch (_) {}
    // 索引里指向坏包的名字一并清掉，避免下一次又被排到最前面。
    final index = await _payloadIndex(key);
    final name = p.basename(path);
    var changed = false;
    index.removeWhere((_, value) {
      if (value != name) return false;
      changed = true;
      return true;
    });
    if (!changed) return;
    try {
      final dir = Directory(p.join((await _cacheDir()).path, 'payloads', key));
      await File(p.join(dir.path, 'index.json'))
          .writeAsString(jsonEncode(index), flush: true);
    } catch (_) {
      // 索引写失败只影响下次选择，不阻断调用
    }
  }

  /// JVM 自己的 hs_err 会先往 stderr 打一行 fatal error 头：exitCode 非 0 且命中即崩。
  bool _jvmCrashed(String stderr) =>
      stderr.contains('A fatal error has been detected') ||
      stderr.contains('EXCEPTION_ACCESS_VIOLATION') ||
      stderr.contains('SIGSEGV');

  String _crashKind(String stderr) {
    if (stderr.contains('EXCEPTION_ACCESS_VIOLATION')) {
      return 'EXCEPTION_ACCESS_VIOLATION';
    }
    if (stderr.contains('SIGSEGV')) return 'SIGSEGV';
    return 'fatal error';
  }

  Future<String> _fileMd5(File file) async {
    final digest = await crypto.md5.bind(file.openRead()).first;
    return digest.toString();
  }

  Future<String> _errorText(String stdout, String stderr) async {
    final text = '${stderr.trim()}\n${stdout.trim()}'.trim();
    if (text.isEmpty) return 'JAR 蜘蛛执行失败';
    final lines = text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .where((e) => !e.startsWith('OpenJDK 64-Bit Server VM warning'))
        .where((e) => !e.contains('-noverify were deprecated'))
        .where((e) => !e.startsWith('WARNING: System::setSecurityManager'))
        .where(
          (e) => !e.startsWith(
            'WARNING: Please consider reporting this to the maintainers',
          ),
        )
        .where((e) => !e.contains('BouncyCastle provider unavailable'))
        .where((e) => !e.startsWith('at '))
        .where((e) => !e.startsWith('Caused by:'))
        .where((e) => !e.startsWith('... '))
        .where((e) => !e.startsWith('[android.'))
        .where((e) => !e.startsWith('[native-bridge]'))
        // 宿主自己的日志行要丢，但 `.ERROR]` 那条是唯一可读结论，必须留下。
        .where(
          (e) =>
              !(e.startsWith('[SpiderRunner]') &&
                  !e.contains('[SpiderRunner.ERROR]')),
        )
        .where(
          (e) =>
              !(e.startsWith('[SpiderHost]') &&
                  !e.contains('[SpiderHost.ERROR]')),
        )
        .where((e) => !e.startsWith('[go-shim]'))
        .where((e) => !e.contains('PanDebug'))
        .where((e) => !e.contains('SpiderLog:'))
        .where((e) => !e.contains('Cannot run program "chmod"'))
        .where((e) => !e.contains('Cannot run program "getprop"'))
        .toList();
    for (final line in lines) {
      for (final tag in const ['[SpiderRunner.ERROR]', '[SpiderHost.ERROR]']) {
        if (line.contains(tag)) return line.replaceFirst(tag, '').trim();
      }
    }
    if (text.contains('JSONObject["data"] not found') ||
        text.contains('org.json.JSONException')) {
      return '网盘接口没有返回数据（分享可能已失效或登录态过期），请重新登录对应网盘后重试';
    }
    // 只按「主错误」判断 Go 代理，避免后台 Go 日志把真正的类加载错误盖掉。
    if (stdout.contains(
          '载荷桥未就绪或未登记方法: com/github/catvod/spider/GoProxy.startServer',
        ) ||
        stdout.contains('Go proxy health check failed')) {
      return '该源依赖 Android 专用 Go 取流组件，桌面端暂不支持播放；请换用其他线路或源';
    }
    if (text.contains('需要加固壳原生库')) {
      return '该源使用加固壳的专有原生加密算法（桌面缺少原生库），暂不支持；请换用其它源或线路';
    }
    if (text.contains('载荷桥未就绪或未登记方法')) {
      // 嗷呜系壳的专有加密（extDe/get 等）最终落到这里：桌面已经用纯 Java 接管
      // 标准算法，只剩这部分必须依赖 Android 原生库，给出可操作的说明。
      if (text.contains('MyCrypto.')) {
        return '该源使用加固壳的专有原生加密算法（桌面缺少原生库），暂不支持；请换用其它源或线路';
      }
      final armReady = await ArmBridgeRuntime.instance.installed();
      return armReady
          ? '加固壳的原生库没有装载成功（可重试一次；仍失败请重新安装应用）'
          : '加固壳支持不完整，首次调用会自动准备；若持续失败请重新安装应用';
    }
    if (text.contains('DexNative') || text.contains('BaseSpiderGuard')) {
      final armReady = await ArmBridgeRuntime.instance.installed();
      return armReady
          ? '加固壳解包失败（DexNative / BaseSpiderGuard），请重试或查看设置中的加固壳支持'
          : '加固壳支持不完整，首次调用会自动准备；若持续失败请重新安装应用';
    }
    final noClass = RegExp(r'NoClassDefFoundError: ([^\s]+)').firstMatch(text);
    if (noClass != null &&
        noClass.group(1)!.startsWith('com/github/catvod/spider/')) {
      return '加固壳支持不完整（${noClass.group(1)}），首次调用会自动准备；若持续失败请重新安装应用';
    }
    final missing = RegExp(r'Could not find or load main class (\S+)')
        .firstMatch(text);
    if (missing != null) return 'JVM 运行时不完整：找不到 ${missing.group(1)}（请重新安装）';
    return lines.isEmpty ? text : lines.last;
  }

  void _throwIfError(String text) {
    final t = text.trim();
    if (!t.startsWith('{')) return;
    try {
      final decoded = jsonDecode(t);
      if (decoded is Map && decoded['__error'] != null) {
        throw SourceException('蜘蛛返回错误：${decoded['__error']}');
      }
    } on SourceException {
      rethrow;
    } catch (_) {
      // 非 JSON 文本交给上层解析
    }
  }
}

class _ProcResult {
  const _ProcResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.timedOut,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;
}

/// DEX 超限字符串预修补的临时产物：转换输入 jar + 还原用 sidecar。
class _DexPrepatch {
  const _DexPrepatch(this.jar, this.sidecar);

  final File jar;
  final File sidecar;

  /// 清理临时文件；占用中就留到下次启动的缓存清理。
  void dispose() {
    for (final f in [jar, sidecar]) {
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
}

/// 一次 `action` 调用的完整结果。
///
/// [hasAction]：蜘蛛类是否实现了 `action(String)`（没实现就什么都不该发生）。
/// [dialogShown]：调用后进程里是否新增了窗口，即蜘蛛自己弹了原生对话框。
/// [activityAvailable]：壳的 `Init.getActivity()` 能否拿到当前 Activity（诊断用：
/// 拿不到时蜘蛛弹不出对话框）。
class JarActionOutcome {
  const JarActionOutcome({
    required this.text,
    required this.hasAction,
    required this.dialogShown,
    this.activityAvailable = false,
  });

  /// `action` 的原始返回（web / msg 就在里面）。
  final String text;

  final bool hasAction;
  final bool dialogShown;
  final bool activityAvailable;
}

class _PlaybackScanAttempt {
  _PlaybackScanAttempt({
    required this.sourceKey,
    required this.interactiveScan,
  });

  final String sourceKey;
  final bool interactiveScan;
  bool cancelled = false;
}

class _JarPlaybackDialogBridge {
  _JarPlaybackDialogBridge(this._host);

  final JarSpiderHost _host;
  final Map<String, Completer<void>> _dismissals = {};
  Future<void> _presentationTail = Future<void>.value();
  bool _closed = false;

  void onEvent(Map<String, dynamic> event) {
    if (_closed || !_host.alive) {
      close();
      return;
    }
    final type = (event['ev'] ?? '').toString();
    if (type == 'dialog') {
      final dialog = SpiderDialogEvent.fromJson(event);
      if (dialog.id.isEmpty) return;
      // Playback authorization is the only native dialog exposed from a hold.
      // Notices/progress dialogs must be dismissed so they cannot strand a source
      // waiting for an interaction the desktop intentionally does not render.
      if (dialog.image.isEmpty) {
        unawaited(_host.sendUiCommand({'cmd': 'dismiss', 'dlg': dialog.id}));
        return;
      }
      _host.markScanDialogUsed();
      _host.extendFirstResultTimeout(const Duration(minutes: 2));
      _host.extendPlaybackResultTimeout(const Duration(minutes: 2));
      final dismissed = Completer<void>();
      _dismissals[dialog.id] = dismissed;
      final presenter = _spiderPlaybackDialogPresenter;
      if (presenter == null) {
        _host.onPlaybackUserCancel?.call();
        unawaited(_host.sendUiCommand({'cmd': 'cancel', 'dlg': dialog.id}));
        dismissed.complete();
        return;
      }
      _presentationTail = _presentationTail
          .then((_) async {
            // A fast native dismissal or host exit can arrive before this queued route opens.
            if (_closed || !_host.alive || dismissed.isCompleted) return;
            await presenter(
              dialog,
              _JarDialogHost(_host, dialog.id),
              dismissed.future,
            );
          })
          .catchError((Object error, StackTrace stack) {
            AppLog.w('jar', '播放授权对话框显示失败：$error');
            _host.onPlaybackUserCancel?.call();
            unawaited(_host.sendUiCommand({'cmd': 'cancel', 'dlg': dialog.id}));
          });
      return;
    }
    if (type == 'dialogDismissed') {
      final id = (event['id'] ?? '').toString();
      final dismissed = _dismissals.remove(id);
      if (dismissed != null && !dismissed.isCompleted) dismissed.complete();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final dismissed in _dismissals.values) {
      if (!dismissed.isCompleted) dismissed.complete();
    }
    _dismissals.clear();
  }
}

class _JarDialogHost implements SpiderDialogHost {
  _JarDialogHost(this._host, this._dialogId, {this.dismissAfterButton = false});

  final JarSpiderHost _host;
  final String _dialogId;
  final bool dismissAfterButton;
  bool _cancelSent = false;

  @override
  Future<void> click(String nodeId) => _send({'cmd': 'click', 'node': nodeId});

  @override
  Future<void> input(String nodeId, String text) =>
      _send({'cmd': 'input', 'node': nodeId, 'text': text});

  @override
  Future<void> check(String nodeId, bool checked) =>
      _send({'cmd': 'check', 'node': nodeId, 'checked': checked});

  @override
  Future<void> button(int which) async {
    await _send({'cmd': 'button', 'dlg': _dialogId, 'which': which});
    // Android's AlertDialog buttons dismiss after invoking their listeners.
    if (dismissAfterButton) await dismiss(_dialogId);
  }

  @override
  Future<void> dismiss(String dialogId) =>
      _send({'cmd': 'dismiss', 'dlg': dialogId});

  @override
  Future<void> cancel(String dialogId) async {
    if (dialogId != _dialogId || _cancelSent) return;
    _cancelSent = true;
    _host.onPlaybackUserCancel?.call();

    await _send({'cmd': 'cancel', 'dlg': _dialogId});
    // Older hosts only support dismiss. New hosts already removed the ID.
    await dismiss(_dialogId);
  }

  Future<void> _send(Map<String, dynamic> command) =>
      _host.sendUiCommand(command);
}

/// 配置中心原生对话框会话：把宿主推来的对话框事件转成流，并把用户操作回传宿主。
///
/// action 本身很快返回，对话框之后才异步弹出；本会话在「没有活动对话框且静默一小段」
/// 后自动收尾（[dialogs] 流关闭），调用方 `await for` 渲染完即可 [close]。
typedef JarConfigurationDialog = ({
  SpiderDialogEvent event,
  SpiderDialogHost host,
  Future<void> dismissed,
});

class JarDialogSession {
  JarDialogSession(this._host, this.resultText, {this.reloadLoginList});

  final Future<JarDialogSession> Function()? reloadLoginList;
  SpiderDialogEvent? _loginList;
  final _scanIds = <String>{};
  int _revision = 0;

  // LoginShow builds its account rows once. Read them again from a fresh
  // spider after the QR closes, keeping the original route and click IDs.
  Future<void> _refreshLoginList(SpiderDialogEvent list, int revision) async {
    bool current() =>
        !_closed && revision == _revision && _dismissals.containsKey(list.id);
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!current()) return;
    JarDialogSession? fresh;
    try {
      fresh = await reloadLoginList!();
      if (!current()) return;
      final next = await fresh.dialogs.first.timeout(
        const Duration(seconds: 6),
      );
      if (!current()) return;
      final updates = <String, String>{};
      bool collect(SpiderDialogNode old, SpiderDialogNode latest) {
        if (old.type != latest.type ||
            old.children.length != latest.children.length) {
          return false;
        }
        if (old.isText && old.type != 'EditText') {
          updates[old.id] = fresh!.nodeTexts.value[latest.id] ?? latest.text;
        }
        for (var i = 0; i < old.children.length; i++) {
          if (!collect(old.children[i], latest.children[i])) return false;
        }
        return true;
      }

      final tree = next.event.tree;
      if (tree != null && collect(list.tree!, tree)) {
        _nodeTexts.value = {..._nodeTexts.value, ...updates};
        AppLog.i('spider-action', '已重新读取 LoginShow 账号列表');
      }
    } catch (error) {
      AppLog.w('spider-action', '刷新 LoginShow 失败：${error.runtimeType}');
    } finally {
      await fresh?.close();
    }
  }

  final JarSpiderHost _host;
  final String resultText;
  final _dialogs = StreamController<JarConfigurationDialog>();
  final _dismissals = <String, Completer<void>>{};
  final _nodeTexts = ValueNotifier<Map<String, String>>(const {});

  ValueListenable<Map<String, String>> get nodeTexts => _nodeTexts;
  Timer? _idleTimer;
  Future<void>? _closing;

  bool get _closed => _closing != null;

  Stream<JarConfigurationDialog> get dialogs => _dialogs.stream;

  String get errorTail => _host.errorTail;

  void start() {
    _host.onEvent = _onEvent;
    _host.onClosed = () => unawaited(close());
    _scheduleIdleClose();
  }

  void _onEvent(Map<String, dynamic> event) {
    if (_closed) return;
    final type = event['ev'];
    if (type == 'dialog') {
      final dialog = SpiderDialogEvent.fromJson(event);
      if (dialog.id.isEmpty || _dismissals.containsKey(dialog.id)) return;
      _idleTimer?.cancel();
      if (reloadLoginList != null) {
        if (dialog.image.isNotEmpty) {
          // A plain success message must not invalidate a pending refresh.
          _revision++;
          _scanIds.add(dialog.id);
        } else if (dialog.tree != null) {
          _loginList ??= dialog;
        }
      }
      final dismissed = Completer<void>();
      _dismissals[dialog.id] = dismissed;
      _dialogs.add((
        event: dialog,
        host: _JarDialogHost(_host, dialog.id, dismissAfterButton: true),
        dismissed: dismissed.future,
      ));
    } else if (type == 'dialogTextChanged') {
      final nodes = event['nodes'];
      final text = event['text'];
      if (nodes is! List || text is! String) return;
      final changes = {
        for (final id in nodes.whereType<String>())
          if (_nodeTexts.value[id] != text) id: text,
      };
      if (changes.isNotEmpty) {
        _nodeTexts.value = {..._nodeTexts.value, ...changes};
      }
    } else if (type == 'dialogDismissed') {
      final id = event['id'];
      _dismissals.remove(id)?.complete();
      if (id == _loginList?.id) _loginList = null;
      final list = _loginList;
      if (_scanIds.remove(id) && list != null && _scanIds.isEmpty) {
        unawaited(_refreshLoginList(list, ++_revision));
      }
      _scheduleIdleClose();
    }
  }

  void _scheduleIdleClose() {
    _idleTimer?.cancel();
    if (_closed || _dismissals.isNotEmpty) return;
    _idleTimer = Timer(const Duration(seconds: 5), () => unawaited(close()));
  }

  Future<void> close() => _closing ??= Future<void>.microtask(_close);

  Future<void> _close() async {
    _idleTimer?.cancel();
    _host.onEvent = null;
    _host.onClosed = null;
    for (final dismissed in _dismissals.values) {
      dismissed.complete();
    }
    _dismissals.clear();
    _nodeTexts.dispose();
    unawaited(_dialogs.close());
    await _host.close();
  }
}
