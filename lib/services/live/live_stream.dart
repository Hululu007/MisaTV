import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../../core/net/proxy_config.dart';
import '../../core/net/proxy_runtime.dart';
import '../../models/vod.dart';
import '../parse/parse_service.dart';
import '../relay/local_relay.dart';
import '../relay/relay_access.dart';
import 'live_ua_policy.dart';

/// 直播单把选路参数追加在原始地址后，甚至可能没有问号。不要重编码签名。
({String url, ProxyConfig? proxy}) splitLiveProxy(String raw) {
  final m = RegExp(
    r'[?&]socks5=((?:\d{1,3}\.){3}\d{1,3}):(\d{1,5})$',
    caseSensitive: false,
  ).firstMatch(raw);
  if (m == null) return (url: raw, proxy: null);
  final url = raw.substring(0, m.start);
  final target = Uri.tryParse(url);
  final host = m[1]!;
  final config = ProxyConfig(
    enabled: true,
    type: 'socks5',
    host: host,
    port: int.parse(m[2]!),
  );
  if (!config.valid ||
      InternetAddress.tryParse(host) == null ||
      RelayAccessPolicy.isPrivateHost(host) ||
      target == null ||
      RelayAccessPolicy.isPrivateHost(target.host)) {
    throw SourceException('直播代理地址无效或指向内网');
  }
  if (target.scheme != 'http' && target.scheme != 'https') {
    throw SourceException('此线路需要代理，目前仅支持 HTTP 和 HTTPS 直播代理');
  }
  return (url: url, proxy: config);
}

typedef LivePlayback = ({String url, Map<String, String> headers, bool hls});

/// 一次切台的网络资源，旧请求不能覆盖新频道，也不改全局代理配置。
class LiveStreamSession {
  HttpClient? _client;
  ProxyBridge? _bridge;
  LocalRelay? _relay;
  bool get relaying => _relay != null;
  bool _closed = false;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _client?.close(force: true);
    await _relay?.stop();
    await _bridge?.stop();
  }

  void _check() {
    if (_closed) throw SourceException('已切换频道');
  }

  HttpClient _openClient() {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    final bridge = _bridge;
    if (bridge != null) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:${bridge.port}';
    }
    return _client = client;
  }

  Future<LivePlayback> prepare(
    String raw, {
    required Map<String, String> headers,
    required SniffFn sniff,
    required Future<bool> Function(ProxyConfig) allowProxy,
    bool hlsHint = false,
  }) async {
    _check();
    headers = Map.of(headers);
    final input = splitLiveProxy(raw);
    var url = input.url;
    final proxy = input.proxy;
    if (proxy != null) {
      if (!await allowProxy(proxy)) throw SourceException('未启用该直播单提供的代理');
      _check();
      final bridge = await ProxyBridge.start(proxy);
      if (_closed) await bridge.stop();
      _check();
      _bridge = bridge;
      // 频道清单提供的第三方代理不应接收账号信息。
      headers.removeWhere(_credential);
    }
    var hls = hlsHint;
    if (url.startsWith('webview://')) {
      final page = url.substring('webview://'.length);
      final uri = Uri.tryParse(page);
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty) {
        throw SourceException('网页直播地址无效');
      }
      final hit = await sniff(page);
      _check();
      if (hit == null || !_httpUrl(hit.url)) {
        throw SourceException('网页中没有找到可播放的直播流');
      }
      url = hit.url;
      headers = Map.of(hit.headers);
      if (proxy != null) headers.removeWhere(_credential);
      hls = hit.webMediaKind == WebMediaKind.hls;
    }
    if (!_httpUrl(url)) return (url: url, headers: headers, hls: false);
    applyLiveStreamUa(headers, url);
    if (!kIsWeb && !hls && !_known(Uri.parse(url))) {
      final probe = _openClient();
      try {
        final result = await _resolve(probe, Uri.parse(url), headers);
        _check();
        url = result.url;
        hls = result.hls;
      } finally {
        // 取到重定向或响应头就停止探测，不继续下载正在播放的直播流。
        probe.close(force: true);
        _client = null;
      }
    }
    final uri = Uri.parse(url);
    hls = hls || uri.path.toLowerCase().endsWith('.m3u8');
    applyLiveStreamUa(headers, url);
    if (proxy != null ||
        (ProxyRuntime.instance.enabled &&
            !RelayAccessPolicy.isPrivateHost(uri.host))) {
      if (RelayAccessPolicy.isPrivateHost(uri.host)) {
        throw SourceException('直播代理不支持内网地址');
      }
      final client = _openClient()..autoUncompress = false;
      final relay = await LocalRelay.forLive(client);
      if (_closed) await relay.stop();
      _check();
      _relay = relay;
      return (
        url: relay.playUrl(url, headers: headers, hls: hls),
        headers: const <String, String>{},
        hls: hls,
      );
    }
    return (url: url, headers: headers, hls: hls);
  }

  static bool _credential(String k, String _) => const {
    'cookie',
    'cookie2',
    'authorization',
    'proxy-authorization',
    'x-api-key',
  }.contains(k.toLowerCase());

  static bool _httpUrl(String text) {
    final u = Uri.tryParse(text);
    return u != null &&
        (u.scheme == 'http' || u.scheme == 'https') &&
        u.host.isNotEmpty;
  }

  static bool _known(Uri uri) {
    final path = uri.path.toLowerCase();
    return const [
      '.m3u8',
      '.m3u',
      '.mpd',
      '.flv',
      '.ts',
      '.mp4',
      '.mkv',
      '.avi',
      '.mov',
      '.m4a',
      '.mp3',
      '.aac',
      '.ism',
    ].any(path.endsWith);
  }

  // PHP / JS 接口可能重定向、返回播放地址或直接返回没有后缀的 HLS。
  // 只读有界文本；绝不把直播单的远程脚本当代码执行。
  Future<({String url, bool hls})> _resolve(
    HttpClient client,
    Uri initial,
    Map<String, String> headers,
  ) async {
    var current = initial;
    final timer = Stopwatch()..start();
    Duration budget() => const Duration(seconds: 5) - timer.elapsed;
    for (var hop = 0; hop < 4 && budget() > Duration.zero; hop++) {
      _check();
      if (_known(current)) break;
      if (_bridge != null && RelayAccessPolicy.isPrivateHost(current.host)) {
        throw SourceException('直播代理不支持内网地址');
      }
      HttpClientRequest? request;
      try {
        final req = await client.getUrl(current).timeout(budget());
        request = req;
        req.followRedirects = false;
        applyLiveStreamUa(headers, current.toString());
        for (final e in headers.entries) {
          if (const {
            'host',
            'connection',
            'content-length',
            'transfer-encoding',
            'range',
          }.contains(e.key.toLowerCase())) {
            continue;
          }
          req.headers.set(e.key, e.value);
        }
        if (liveHeaderValue(headers, 'user-agent').isEmpty) {
          req.headers.set('user-agent', 'okhttp/3.12.0');
          headers['User-Agent'] = 'okhttp/3.12.0';
        }
        final res = await req.close().timeout(budget());
        final type = res.headers.contentType?.mimeType.toLowerCase() ?? '';
        String? location;
        if (res.isRedirect) {
          location = res.headers.value(HttpHeaders.locationHeader);
        } else if (res.statusCode >= 200 && res.statusCode < 300) {
          if (type.contains('mpegurl')) {
            return (url: current.toString(), hls: true);
          }
          if (type.startsWith('video/') || type.startsWith('audio/')) break;
          final text = await _prefix(res).timeout(budget());
          if (text.startsWith('#EXTM3U')) {
            return (url: current.toString(), hls: true);
          }
          location = _address(text);
          if (location == null &&
              type == 'application/json' &&
              text.startsWith('{')) {
            throw SourceException('直播接口没有返回播放地址，请检查线路是否可用或已限流');
          }
        } else if (res.statusCode == 404 || res.statusCode == 410) {
          throw SourceException('直播地址已失效（HTTP ${res.statusCode}），请更换线路');
        }
        if (location == null || location.isEmpty) break;
        final next = current.resolve(location);
        if (!_httpUrl(next.toString()) || next == current) break;
        if (next.origin != current.origin) headers.removeWhere(_credential);
        current = next;
      } on TimeoutException {
        break;
      } on IOException {
        break;
      } on FormatException {
        break;
      } finally {
        request?.abort();
      }
    }
    return (url: current.toString(), hls: false);
  }

  static Future<String> _prefix(HttpClientResponse res) async {
    final data = <int>[];
    const limit = 64 * 1024;
    await for (final chunk in res) {
      data.addAll(chunk.take(limit - data.length));
      if (data.length >= limit ||
          data.contains(0) ||
          (data.length >= 7 &&
              utf8
                  .decode(data.take(16).toList(), allowMalformed: true)
                  .trimLeft()
                  .startsWith('#EXTM3U'))) {
        break;
      }
    }
    return utf8.decode(data, allowMalformed: true).trim();
  }

  static String? _address(String text) {
    if (text.isEmpty || text.contains('\x00')) return null;
    if (text.startsWith('{')) {
      final obj = jsonDecode(text);
      if (obj is! Map) return null;
      final data = obj['data'];
      final url =
          obj['url'] ?? obj['playUrl'] ?? (data is Map ? data['url'] : data);
      if (url is String && _httpUrl(url)) return url;
    }
    if (RegExp(r'^https?://[^\s<>"\x27]+$').hasMatch(text) && _httpUrl(text)) {
      return text;
    }
    return null;
  }
}
