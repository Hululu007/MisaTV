import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException, rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/app_variant.dart';
import '../../core/logging/log_redact.dart';
import '../../core/platform/process_job.dart';
import '../../models/site_config.dart';
import '../../models/vod.dart';
import '../bundled_runtime.dart';
import 'js_spider_script.dart';

/// 仅移除 URL 路径末尾的校验扩展名，签名参数和片段保持原样。
String? catVodScriptUrl(String input) {
  final text = input.trim();
  final uri = Uri.tryParse(text);
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      !uri.path.toLowerCase().endsWith('.js.md5')) {
    return null;
  }
  final end = text.indexOf(RegExp(r'[?#]'));
  final cut = end < 0 ? text.length : end;
  return text.replaceRange(cut - 4, cut, '');
}

typedef _NodeRuntime = ({String executable, Map<String, String> environment});

/// 从猫源错误响应里只取可读结论，不把完整 JSON / 堆栈 / 带凭据地址抛给上层。
String nodeCatErrorDetail(String body, String error) {
  var detail = error.trim();
  final text = body.trim();
  if (text.isNotEmpty) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        for (final key in const ['error', 'message', 'msg', 'detail']) {
          final value = decoded[key];
          if (value is String && value.trim().isNotEmpty) {
            detail = value.trim();
            break;
          }
        }
      }
    } catch (_) {
      // 非 JSON 文本通常就是远端返回的一句话。
      if (detail.isEmpty) detail = text;
    }
  }
  if (detail.isEmpty) return '';
  if (RegExp(r'^https?://', caseSensitive: false).hasMatch(detail)) {
    return redactUrl(detail);
  }
  final withoutUserInfo = detail.replaceAllMapped(
    RegExp(r'(https?://)[^/@\s]+@', caseSensitive: false),
    (match) => '${match.group(1)}<redacted>@',
  );
  return errorBrief(withoutUserInfo);
}

/// 把 CatVodOpen 的 `/config` 压平成 TVBox 订阅配置，并把 `api` 改写成
/// `nodecat://<id>/spider/...`。
///
/// 真实猫源返回的是**分区结构**：
/// ```json
/// {"video":{"sites":[{"key":"nodejs_douban","type":3,"api":"/spider/douban/3"}]},
///  "read":{"sites":[]}, "comic":{"sites":[]}, "music":{"sites":[]}, "pan":{"sites":[]}}
/// ```
/// 而 App 的 [ConfigParser] 只认根级 `sites`。不压平的话解析会抛
/// 「返回的 JSON 不是 TVBox 订阅配置」，用户看到的就是「导入转圈后失败」。
///
/// 同时兼容两种非标准形态：
/// - 已经压平过的根级 `sites`；
/// - `{config:{sites:{list:[...]}}}` 的包装配置（这类条目通常没有 `api`，
///   按 `key` 去掉 `nodejs_` 前缀后补 `/spider/<key>/<type>`）。
@visibleForTesting
Map<String, dynamic> flattenCatVodConfig(
  Map<String, dynamic> config,
  String id,
) {
  const sectionKeys = ['video', 'read', 'comic', 'music', 'pan'];
  const passthroughKeys = [
    'parses',
    'lives',
    'live',
    'spider',
    'flags',
    'hosts',
    'headers',
    'wallpaper',
    'danmaku',
    'doh',
    'ads',
    'proxy',
    'rules',
    'jarCache',
  ];

  final sites = <Map<String, dynamic>>[];
  final seen = <String>{};

  void addSite(dynamic raw) {
    if (raw is! Map) return;
    final site = Map<String, dynamic>.from(raw);
    final key = (site['key'] ?? '').toString().trim();
    if (key.isEmpty || !seen.add(key)) return;
    sites.add(site);
  }

  void addSites(dynamic raw) {
    if (raw is List) {
      for (final item in raw) {
        addSite(item);
      }
    }
  }

  // 1) 标准猫源：video / read / comic / music / pan 各有一份 sites。
  for (final section in sectionKeys) {
    final value = config[section];
    if (value is Map) addSites(value['sites']);
  }
  // 2) 已经压平过的配置。
  addSites(config['sites']);
  // 3) 包装形态：{config:{sites:{list:[...]}}}。
  final wrapper = config['config'];
  if (wrapper is Map) {
    final raw = wrapper['sites'];
    if (raw is List) {
      addSites(raw);
    } else if (raw is Map) {
      addSites(raw['list']);
    }
  }

  for (final site in sites) {
    var api = (site['api'] ?? '').toString().trim();
    // /full-config 会把 api 拼成 http://127.0.0.1:<port>/spider/...，只保留路径。
    final absolute = RegExp(
      r'^https?://(?:127\.0\.0\.1|localhost):\d+(/spider/.*)$',
      caseSensitive: false,
    ).firstMatch(api);
    if (absolute != null) api = absolute.group(1)!.trim();
    if (api.isEmpty) {
      var key = (site['key'] ?? '').toString().trim();
      if (key.startsWith('nodejs_')) key = key.substring('nodejs_'.length);
      final rawType = site['type'];
      final type = rawType is num
          ? rawType.toInt()
          : int.tryParse('$rawType') ?? 3;
      if (key.isNotEmpty) api = '/spider/$key/$type';
    }
    if (api.startsWith('/spider/')) {
      api = 'nodecat://$id$api';
    }
    if (api.isNotEmpty) site['api'] = api;
    site.putIfAbsent('type', () => 3);
  }

  final out = <String, dynamic>{
    for (final key in passthroughKeys)
      if (config.containsKey(key)) key: config[key],
  };
  out['sites'] = sites;
  return out;
}

/// 按猫源 id 派生稳定端口：同一个猫源每次都监听同一个端口。
///
/// bundle 会把 `http://127.0.0.1:<端口>/imageProxy?…` 这类**自指绝对地址**写进
/// 响应（封面、播放代理）。端口随机时，应用重启 / 脚本更新后旧地址全部失效；
/// 端口按 id 固定后，只要进程被重新拉起，旧地址继续可用。
///
/// 段位 19870–19929，避开取流 JVM 的 19970–19999 与本机中继的 9978。
@visibleForTesting
int catVodStablePort(String id) {
  var hash = 0;
  for (final unit in id.codeUnits) {
    hash = (hash * 31 + unit) & 0x7fffffff;
  }
  return 19870 + hash % 60;
}

/// 把 bundle 返回的、指向它自己端口的绝对地址改写成稳定的本机中继地址。
///
/// 改写后形如 `<中继>/nodecat/<id>/imageProxy?…`，由中继按**当前**进程端口转发，
/// 因此地址跨重启、跨端口漂移都稳定。`relayBase` 为空时原样返回（Web / 未起中继）。
@visibleForTesting
String rewriteCatVodLoopbackUrls(
  String body, {
  required String relayBase,
  required String id,
  required int port,
}) {
  final base = relayBase.trim();
  if (body.isEmpty || base.isEmpty || port <= 0 || id.isEmpty) return body;
  final stable = '$base/nodecat/$id';
  return body
      .replaceAll('http://127.0.0.1:$port', stable)
      .replaceAll('http://localhost:$port', stable);
}

/// CatVodOpen `dist/index.js` 的 Node.js 宿主。
///
/// 这类 `.js.md5` 并不是 QuickJS 蜘蛛，而是一个完整的 Node 服务包。这里把它
/// 交给随包 Node：runner 以 bundle 为主脚本启动其自带 HTTP 服务，再通过
/// stdin/stdout 的 JSON 协议转发 `config` 与 `/spider/...` 调用；服务只监听
/// 127.0.0.1，且每个进程独立分配端口，避免多份猫源互相抢 9988。
/// 账号密码不会写进订阅配置。
///
/// Windows / macOS 使用随包 Node；普通 Android（ARM64 / Android 10+）使用 APK
/// 内解压到 nativeLibraryDir 的 Node 启动器；TV 包不包含该运行时。
class NodeCatVodService {
  NodeCatVodService._({required this.rootOverride, required this.nodeOverride});

  static const _androidChannel = MethodChannel('com.kniephos.kniephos/node');

  /// 动作 → bundle 注册的子路由（CatVodOpen 的 `/spider/<key>/<type>` 只注册
  /// `/home`、`/category` 等子路径，POST 基础路径会 404）。
  static const _actionRoutes = <String, String>{
    'home': '/home',
    'homeVod': '/homeVod',
    'homeVideo': '/homeVideo',
    'category': '/category',
    'detail': '/detail',
    'search': '/search',
    'play': '/play',
    'action': '/action',
  };

  static final NodeCatVodService shared = NodeCatVodService._(
    rootOverride: null,
    nodeOverride: null,
  );

  @visibleForTesting
  NodeCatVodService.forTesting({required Directory root, required String node})
    : rootOverride = root,
      nodeOverride = node;

  final Directory? rootOverride;
  final String? nodeOverride;
  final Map<String, _NodeCatProcess> _processes = {};
  final Map<String, Future<_NodeCatProcess>> _starting = {};

  /// 本机中继基地址（`http://127.0.0.1:9978`），由 main 注入。
  ///
  /// 非空时把 bundle 返回的自指绝对地址改写成 `<中继>/nodecat/<id>/…`，
  /// 让封面 / 播放代理地址跨进程重启保持有效。
  String Function()? relayBaseUrl;

  /// 供本机中继 `/nodecat/<id>/…` 转发用：返回该猫源当前监听端口。
  ///
  /// 进程没起来但本地已有脚本缓存时顺手拉起（不联网）；拿不到就返回 0。
  Future<int> ensurePort(String id) async {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) return 0;
    final ready = _processes[id];
    if (ready != null) return ready.port;
    try {
      final process = await _ensureProcess(id);
      return process.port;
    } catch (_) {
      return 0;
    }
  }

  String _rewrite(String body, String id, int port) {
    final base = relayBaseUrl?.call() ?? '';
    if (base.isEmpty) return body;
    return rewriteCatVodLoopbackUrls(body, relayBase: base, id: id, port: port);
  }

  /// 已分配给 Node 子进程的本地端口：每个猫源独立监听，避免两份包都抢 9988。
  static final Set<int> _usedPorts = <int>{};

  static void _releasePort(int port) => _usedPorts.remove(port);
  Future<Directory>? _rootFuture;
  Future<File>? _runnerFuture;

  /// 下载并校验猫源脚本，启动 Node 后读取其完整 `/config`。
  Future<String> loadConfig(String md5Url) async {
    final scriptUrl = catVodScriptUrl(md5Url);
    if (scriptUrl == null) {
      throw SourceException('猫源地址必须是 http(s) 的 .js.md5 地址');
    }
    if (kMisaTv && Platform.isAndroid && nodeOverride == null) {
      throw SourceException('TV 版未内置 Node.js，无法运行 .js.md5 猫源。请改用普通订阅或直播列表。');
    }
    final (bytes, actual) = await _verifiedScript(md5Url.trim(), scriptUrl);

    final id = crypto.md5.convert(utf8.encode(scriptUrl)).toString();
    final root = await _root();
    final scriptFile = File(p.join(root.path, '$id.js'));
    await scriptFile.writeAsBytes(bytes, flush: true);
    final existing = _processes[id] ?? await _starting[id];
    if (existing != null && existing.sourceHash != actual) {
      await existing.close();
      _processes.remove(id);
    }
    final process = await _ensureProcess(id);
    final reply = await process.request({'op': 'config'});
    final Object? decoded;
    try {
      decoded = jsonDecode(reply.body);
    } on FormatException {
      throw SourceException('猫源 Node 服务未返回有效的 JSON 配置');
    }
    if (decoded is! Map) {
      throw SourceException('猫源 Node 服务返回的配置格式无效');
    }
    // 先把本机 /spider/... 转成可调用的 nodecat:// 接口，再为封面等资源
    // 改写中继地址。相反顺序会把站点接口也改成普通 HTTP 地址。
    final config = _rewriteConfig(Map<String, dynamic>.from(decoded), id);
    return _rewrite(
      const JsonEncoder.withIndent('  ').convert(config),
      id,
      process.port,
    );
  }

  Future<(Uint8List, String)> _verifiedScript(
    String md5Url,
    String scriptUrl,
  ) async {
    // 摘要对应下载文件的原始字节，先解码再编码会丢掉 UTF-8 BOM。
    // 两个地址的 CDN 缓存可能在不同时间更新，失配时只重新核对一轮。
    for (final recheck in [false, true]) {
      final digest = await _download(md5Url, recheck: recheck);
      final checksum = RegExp(r'(?:^|[\s=:])([0-9a-fA-F]{32})(?=\s|$)')
          .firstMatch(utf8.decode(digest, allowMalformed: true).trim())
          ?.group(1);
      if (checksum == null) {
        throw SourceException('猫源 .md5 返回的不是 32 位校验摘要');
      }
      final bytes = await _download(scriptUrl, recheck: recheck);
      final actual = crypto.md5.convert(bytes).toString();
      if (actual != checksum.toLowerCase()) continue;
      try {
        validateCatVodScript(utf8.decode(bytes), scriptUrl);
      } on FormatException {
        throw SourceException('猫源 JS 不是有效的 UTF-8 脚本');
      }
      return (bytes, actual);
    }
    throw SourceException('猫源 JS 与 .md5 校验不一致，已停止加载');
  }

  Future<String> invoke(
    SourceBean site,
    String action,
    List<dynamic> args,
  ) async {
    final uri = Uri.tryParse(site.api);
    if (uri == null || uri.scheme != 'nodecat') {
      throw SourceException('猫源站点地址无效，请重新导入订阅');
    }
    final id = uri.host;
    if (id.isEmpty || !uri.path.startsWith('/spider/')) {
      throw SourceException('猫源站点地址无效，请重新导入订阅');
    }
    final process = await _ensureProcess(id);
    final route = _actionRoutes[action];
    if (route == null) {
      throw SourceException('猫源不支持的操作：$action');
    }
    var path = uri.path;
    if (!path.endsWith(route)) {
      path = '${path.replaceFirst(RegExp(r'/+$'), '')}$route';
    }
    final reply = await process.request(
      {'op': 'invoke', 'path': path, 'body': _bodyFor(action, args)},
      // 这些动作是「有则用之」的兜底：真实 CatVod bundle 大量不注册对应子路由，
      // 路由不存在（404）时按「没有结果」返回空串，不能当硬错误把首页 / 搜索拖垮。
      // action 同理：bundle 不实现 action 时条目点击应回落到自建面板，而不是报错。
      optional:
          action == 'homeVod' ||
          action == 'homeVideo' ||
          action == 'search' ||
          action == 'action',
    );
    return _rewrite(reply.body, id, process.port);
  }

  /// 关闭由该服务启动的 Node 进程（主要用于测试和应用退出）。
  Future<void> dispose() async {
    final processes = List<_NodeCatProcess>.from(_processes.values);
    _processes.clear();
    for (final process in processes) {
      await process.close();
    }
  }

  /// 重启指定猫源的进程：关掉当前进程并清掉缓存，下次调用重新拉起。
  ///
  /// 配置页（`/website`）写完 `default.db.json` 后调用 —— bundle 可能把配置缓存在
  /// 内存里，不重启的话猫源自己的播放链路仍按旧配置走。
  Future<void> restart(String id) async {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) return;
    final process = _processes.remove(id);
    _starting.remove(id);
    if (process == null) return;
    try {
      await process.close();
    } catch (_) {
      // 关不掉也无妨：进程退出时会经 onExit 自己摘掉缓存。
    }
  }

  Map<String, dynamic> _bodyFor(String action, List<dynamic> args) {
    String str(int i) => i < args.length ? '${args[i]}' : '';
    switch (action) {
      case 'home':
        return const {};
      case 'category':
        final filters = args.length > 3 && args[3] is Map
            ? Map<String, dynamic>.from(args[3] as Map)
            : <String, dynamic>{};
        return {
          'id': str(0),
          'tid': str(0),
          'pg': str(1),
          'page': str(1),
          'filters': filters,
          'extend': filters,
        };
      case 'detail':
        return {'id': str(0), 'vid': str(0)};
      case 'search':
        return {'wd': str(0), 'keyword': str(0), 'pg': str(2), 'page': str(2)};
      case 'play':
        return {
          'flag': str(0),
          'id': str(1),
          'vipFlags': args.length > 2 ? args[2] : const [],
        };
      case 'live':
        return {'url': str(0), 'id': str(0)};
      case 'action':
        return {
          'action': str(0),
          'args': [str(0)],
        };
      default:
        return {'args': args};
    }
  }

  Map<String, dynamic> _rewriteConfig(Map<String, dynamic> config, String id) =>
      flattenCatVodConfig(config, id);

  Future<Directory> _root() async {
    final override = rootOverride;
    if (override != null) {
      override.createSync(recursive: true);
      return override;
    }
    final running = _rootFuture;
    if (running != null) return running;
    final task = () async {
      final support = await getApplicationSupportDirectory();
      final dir = Directory(p.join(support.path, 'nodecat'))
        ..createSync(recursive: true);
      return dir;
    }();
    _rootFuture = task;
    return task;
  }

  Future<File> _runner() async {
    final running = _runnerFuture;
    if (running != null) return running;
    final task = () async {
      final root = await _root();
      final file = File(p.join(root.path, 'catvod_runner.mjs'));
      final source = await rootBundle.loadString(
        'assets/node_runner/catvod_runner.mjs',
      );
      await file.writeAsString(source, flush: true);
      return file;
    }();
    _runnerFuture = task;
    return task;
  }

  Future<_NodeCatProcess> _ensureProcess(String id) async {
    final ready = _processes[id];
    if (ready != null) return ready;
    final starting = _starting[id];
    if (starting != null) return starting;
    final task = _start(id);
    _starting[id] = task;
    try {
      final process = await task;
      _processes[id] = process;
      return process;
    } finally {
      _starting.remove(id);
    }
  }

  Future<_NodeCatProcess> _start(String id) async {
    final root = await _root();
    final script = File(p.join(root.path, '$id.js'));
    if (!script.existsSync()) {
      throw SourceException('猫源脚本缓存不存在，请重新导入订阅');
    }
    final runner = await _runner();
    final runtime = await _nodeRuntime();
    final data = Directory(p.join(root.path, 'data_$id'))
      ..createSync(recursive: true);
    final port = await _stablePort(id);
    final _NodeCatProcess process;
    try {
      process = await _NodeCatProcess.start(
        node: runtime.executable,
        runner: runner.path,
        script: script.path,
        dataDir: data.path,
        port: port,
        environment: runtime.environment,
        sourceHash: crypto.md5.convert(await script.readAsBytes()).toString(),
      );
    } catch (_) {
      _releasePort(port);
      rethrow;
    }
    process.onExit = () {
      _processes.remove(id);
    };
    return process;
  }

  /// 优先用按 id 派生的稳定端口（同一猫源每次同端口，自指地址跨重启有效）；
  /// 被占用时依次往后试，全部占用才退回随机空闲端口。
  Future<int> _stablePort(String id) async {
    final preferred = catVodStablePort(id);
    for (var offset = 0; offset < 8; offset++) {
      final candidate = preferred + offset;
      if (candidate > 19929) break;
      if (!_usedPorts.add(candidate)) continue;
      if (await _portFree(candidate)) return candidate;
      _usedPorts.remove(candidate);
    }
    return _freePort();
  }

  Future<bool> _portFree(int port) async {
    try {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await socket.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 让系统分配一个空闲的本地端口；关闭监听后再交给 Node。
  ///
  /// 猫源 bundle 默认写死 9988，两份不同猫源同时运行时会抢端口：
  /// 第二份 listen 失败或连到第一份的服务，表现为「导入后站点全是别人的 /
  /// 直接超时」。这里每次启动都分配独立端口，通过 PORT 环境变量传给 runner。
  Future<int> _freePort() async {
    for (var attempt = 0; attempt < 8; attempt++) {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      if (_usedPorts.add(port)) return port;
    }
    throw SourceException('无法为猫源分配本地端口，请稍后重试');
  }

  Future<_NodeRuntime> _nodeRuntime() async {
    final override = nodeOverride;
    if (override != null && override.isNotEmpty) {
      return (executable: override, environment: const <String, String>{});
    }
    if (Platform.isAndroid) {
      try {
        final reply = await _androidChannel.invokeMapMethod<String, dynamic>(
          'nodeRuntime',
        );
        final executable = reply?['executable'] as String?;
        final libraryDir = reply?['libraryDir'] as String?;
        if (reply == null ||
            executable == null ||
            executable.isEmpty ||
            libraryDir == null ||
            libraryDir.isEmpty) {
          throw SourceException('安卓 Node 猫源运行库不可用，请更新或重装 APK');
        }
        return (
          executable: executable,
          environment: {'LD_LIBRARY_PATH': libraryDir},
        );
      } on PlatformException catch (e) {
        throw SourceException(e.message ?? '安卓 Node 猫源运行库不可用，请更新或重装 APK');
      } on MissingPluginException {
        throw SourceException('当前 APK 未包含安卓 Node 猫源支持，请更新或重装');
      }
    }
    final bundled = BundledRuntime.locate('node');
    if (bundled != null) {
      for (final name in ['node.exe', 'bin/node.exe', 'node', 'bin/node']) {
        final file = File(p.join(bundled.path, name));
        if (file.existsSync()) {
          return (executable: file.path, environment: const <String, String>{});
        }
      }
    }
    for (final candidate in [
      if (Platform.isMacOS) '/opt/homebrew/bin/node',
      if (Platform.isMacOS) '/usr/local/bin/node',
      if (Platform.isLinux) '/usr/bin/node',
      'node',
    ]) {
      if (await _probeNode(candidate)) {
        return (executable: candidate, environment: const <String, String>{});
      }
    }
    throw SourceException(
      '猫源需要 Node.js 运行时。Windows / macOS 正式包应自带 runtime/node；'
      '其他平台请先安装 Node.js 18 或更高版本',
    );
  }

  Future<bool> _probeNode(String executable) async {
    try {
      final result = await Process.run(executable, const [
        '--version',
      ]).timeout(const Duration(seconds: 5));
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List> _download(String url, {required bool recheck}) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..badCertificateCallback = (certificate, host, port) => false;
    try {
      var current = Uri.parse(url);
      String? auth;
      final original = current;
      if (original.userInfo.isNotEmpty) {
        auth =
            'Basic ${base64.encode(utf8.encode(Uri.decodeComponent(original.userInfo)))}';
      }
      for (var hop = 0; hop < 5; hop++) {
        final request = await client
            .getUrl(current)
            .timeout(const Duration(seconds: 25));
        request.followRedirects = false;
        request.headers.set(HttpHeaders.userAgentHeader, 'okhttp/4.12.0');
        if (recheck) {
          request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        }
        if (auth != null && current.origin == original.origin) {
          request.headers.set(HttpHeaders.authorizationHeader, auth);
        }
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode >= 300 && response.statusCode < 400) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          await response.drain<void>();
          if (location == null || location.isEmpty) {
            throw SourceException('猫源下载返回了无效重定向');
          }
          current = current.resolve(location);
          continue;
        }
        if (response.statusCode != 200) {
          await response.drain<void>();
          throw SourceException('猫源下载失败（HTTP ${response.statusCode}）');
        }
        // Content-Type 仅由上游/CDN 声明，不能作为脚本格式依据。部分猫源会把
        // 完整的 Node bundle 以 image/jpeg 返回；只要后续 MD5 与内容校验通过，
        // 就应按实际字节加载，不能在这里误拒。
        return await consolidateHttpClientResponseBytes(response)
            .timeout(const Duration(minutes: 2));
      }
      throw SourceException('猫源下载重定向次数过多');
    } on SourceException {
      rethrow;
    } catch (e) {
      throw SourceException('猫源下载失败：${nodeCatErrorDetail('', '$e')}');
    } finally {
      client.close(force: true);
    }
  }
}

class _NodeCatReply {
  const _NodeCatReply(this.body);
  final String body;
}

/// 一次在途请求：记录它是否属于「可选动作」。
class _PendingRequest {
  _PendingRequest(this.completer, this.optional);

  final Completer<_NodeCatReply> completer;

  /// true = 路由不存在（404）时按「没有结果」返回空串，而不是抛错。
  final bool optional;
}

class _NodeCatProcess {
  _NodeCatProcess._(
    this.process,
    this.ready,
    this.stderr,
    this.sourceHash,
    this.port,
  );

  final Process process;
  final Completer<void> ready;
  final StringBuffer stderr;
  final String sourceHash;

  /// 本进程 bundle 监听的本地端口（由 Dart 侧分配，避免多份猫源抢 9988）。
  final int port;
  final Map<int, _PendingRequest> _pending = {};
  int _seq = 0;
  void Function()? onExit;

  static Future<_NodeCatProcess> start({
    required String node,
    required String runner,
    required String script,
    required String dataDir,
    required int port,
    required Map<String, String> environment,
    required String sourceHash,
  }) async {
    final process = await Process.start(
      node,
      [runner, script, dataDir],
      workingDirectory: dataDir,
      environment: {
        ...environment,
        if (Platform.isAndroid) 'HOME': dataDir,
        if (Platform.isAndroid) 'TMPDIR': dataDir,
        'PORT': '$port',
        'NODE_ENV': 'production',
        'HOST': '127.0.0.1',
      },
      includeParentEnvironment: true,
    );
    // 应用退出时由 Job Object 兜底结束 Node 树，避免残留 node.exe。
    try {
      await ProcessJob.adopt(process.pid);
    } catch (_) {
      // 非 Windows / 通道不可用时忽略：进程仍会在 dispose 里被关闭。
    }
    final handle = _NodeCatProcess._(
      process,
      Completer<void>(),
      StringBuffer(),
      sourceHash,
      port,
    );
    handle._listen();
    await handle.ready.future.timeout(
      const Duration(seconds: 90),
      onTimeout: () {
        handle.process.kill();
        throw SourceException('猫源 Node 服务启动超时${handle._errorTail()}');
      },
    );
    return handle;
  }

  void _listen() {
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            Map<String, dynamic>? message;
            try {
              final decoded = jsonDecode(line);
              if (decoded is Map) message = Map<String, dynamic>.from(decoded);
            } catch (_) {
              // bundle 的非 JSON 输出不应中断协议。
            }
            if (message == null) return;
            if (message['ready'] == true && !ready.isCompleted) {
              ready.complete();
              return;
            }
            final id = (message['id'] as num?)?.toInt();
            final pending = id == null ? null : _pending.remove(id);
            if (pending == null || pending.completer.isCompleted) return;
            if (message['ok'] == true) {
              pending.completer.complete(
                _NodeCatReply('${message['body'] ?? ''}'),
              );
              return;
            }
            final status = message['status'];
            // 可选动作的子路由不存在：按「没有结果」处理，不抛错。
            if (pending.optional && status == 404) {
              pending.completer.complete(const _NodeCatReply(''));
              return;
            }
            final body = '${message['body'] ?? ''}';
            final error = '${message['error'] ?? ''}';
            final detail = nodeCatErrorDetail(body, error);
            pending.completer.completeError(
              SourceException(
                '猫源 Node 服务调用失败'
                '${status == null ? '' : '（HTTP $status）'}'
                '${detail.isEmpty ? '' : '：$detail'}',
              ),
            );
          },
          onError: (Object error) {
            _fail(error);
          },
        );
    process.stderr.transform(utf8.decoder).listen((chunk) {
      if (stderr.length < 16000) stderr.write(chunk);
    });
    process.exitCode.then((code) {
      NodeCatVodService._releasePort(port);
      _fail(StateError('猫源 Node 服务已退出（$code）'));
      onExit?.call();
    });
  }

  void _fail(Object error) {
    if (!ready.isCompleted) {
      ready.completeError(
        SourceException('猫源 Node 服务启动失败：$error${_errorTail()}'),
      );
    }
    final pending = List<_PendingRequest>.from(_pending.values);
    _pending.clear();
    for (final item in pending) {
      if (!item.completer.isCompleted) {
        item.completer.completeError(
          SourceException('猫源 Node 服务异常：$error${_errorTail()}'),
        );
      }
    }
  }

  String _errorTail() {
    final text = redactUrl(stderr.toString().trim());
    if (text.isEmpty) return '';
    return '：${text.length > 800 ? text.substring(text.length - 800) : text}';
  }

  Future<void> close() async {
    try {
      await request({'op': 'close'}).timeout(const Duration(seconds: 5));
      await process.exitCode.timeout(const Duration(seconds: 5));
    } catch (_) {
      process.kill();
      try {
        await process.exitCode.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  Future<_NodeCatReply> request(
    Map<String, dynamic> payload, {
    bool optional = false,
  }) async {
    if (!ready.isCompleted) await ready.future;
    final id = ++_seq;
    final completer = Completer<_NodeCatReply>();
    _pending[id] = _PendingRequest(completer, optional);
    try {
      process.stdin.writeln(jsonEncode({'id': id, ...payload}));
      return await completer.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () {
          _pending.remove(id);
          process.kill();
          throw SourceException('猫源 Node 服务调用超时');
        },
      );
    } finally {
      _pending.remove(id);
    }
  }
}
