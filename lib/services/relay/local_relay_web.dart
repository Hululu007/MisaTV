/// Web 预览版没有本地 HTTP 服务；播放继续用原地址直连。
class LocalRelay {
  LocalRelay._();
  static final LocalRelay instance = LocalRelay._();
  static Future<LocalRelay> forLive(Object client) async =>
      throw UnsupportedError('Web 版不支持本机直播代理');

  bool get running => false;
  bool isRelayUrl(String url) => false;
  int get port => 0;
  String get baseUrl => '';

  /// 仅调试口使用；Web 版不启动本地服务，保留可赋值字段保持接口一致。
  dynamic debugService;
  dynamic spiderDebugRunner;

  Future<void> start({
    required String fileRoot,
    required Map<String, String> Function() driveTokens,
    required List<dynamic> Function() rules,
    required bool Function() purifyEnabled,
    String Function(String id)? davAuth,
    dynamic btSource,
    int Function()? jvmProxyPort,
    Future<int> Function(String id)? catVodPort,
    String Function()? cacheDir,
    bool Function()? cacheEnabled,
    int Function()? cacheLimitMb,
    bool Function()? guestDriveEnabled,
    Future<String?> Function(String token, int index)? externalEpisodeResolver,
  }) async {}

  Future<void> stop() async {}

  Future<int> streamCacheBytes() async => 0;

  Future<int> streamCacheEntryCount() async => 0;

  String get streamCacheDir => '';

  /// Web 没有磁盘缓存；宿主页面传入 null 即可。
  dynamic get streamCache => null;
  bool get caching => false;
  Future<void> trimStreamCache({bool rescan = false}) async {}

  /// 与桌面版保持同一 API；Web 不启用边播缓存。
  String Function()? cacheOwnerProvider;

  Future<void> clearStreamCache() async {}

  void clearPlaySession([String? provider]) {}

  int releasePlaySessions({String? keepUrl}) => 0;

  void revivePlayTarget(String url) {}

  bool isDeadPlayTarget(String url) => false;

  void markDeadPlayTarget(String url) {}

  String playUrl(
    String url, {
    Map<String, String> headers = const {},
    String provider = '',
    bool guest = false,
    bool hls = false,
  }) => url;
}
