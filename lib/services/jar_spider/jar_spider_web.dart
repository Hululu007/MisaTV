import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../models/site_config.dart';
import '../../models/spider_dialog.dart';
import '../../models/vod.dart';

typedef SpiderPlaybackDialogPresenter = Future<void> Function(
  SpiderDialogEvent dialog,
  SpiderDialogHost host,
  Future<void> dismissed,
);

/// Web has no local JVM playback dialog bridge; keep the conditional-export API compatible.
void setSpiderPlaybackDialogPresenter(
  SpiderPlaybackDialogPresenter presenter,
) {}

/// 按平台创建 jar/DEX 蜘蛛服务：Web 版没有原生运行时，返回空桩。
JarSpiderService createJarSpiderService({
  Object? runtime,
  required Map<String, String> Function() driveTokens,
  required Map<String, String> Function() driveSeed,
  Object? http,
}) => JarSpiderService(
  driveTokens: driveTokens,
  driveSeed: driveSeed,
  http: http,
);

class JarActionOutcome {
  const JarActionOutcome({
    required this.text,
    required this.hasAction,
    required this.dialogShown,
    this.activityAvailable = false,
  });

  final String text;
  final bool hasAction;
  final bool dialogShown;
  final bool activityAvailable;
}

typedef JarConfigurationDialog = ({
  SpiderDialogEvent event,
  SpiderDialogHost host,
  Future<void> dismissed,
});

class JarDialogSession {
  JarDialogSession({
    this.resultText = '',
    Stream<JarConfigurationDialog>? dialogs,
    this.errorTail = '',
  }) : dialogs = dialogs ?? const Stream<JarConfigurationDialog>.empty();

  final String resultText;
  final Stream<JarConfigurationDialog> dialogs;
  final String errorTail;
  final ValueNotifier<Map<String, String>> nodeTexts = ValueNotifier({});

  Future<void> close() async {
    nodeTexts.dispose();
  }
}

/// Web 版没有 JVM，JAR 蜘蛛不可用；接口保持与 IO 版一致。
class JarSpiderService {
  JarSpiderService({
    Object? runtime,
    Map<String, String> Function()? driveTokens,
    Map<String, String> Function()? driveSeed,
    Object? http,
    this.refreshDriveSession,
  });

  Future<void> Function(String provider)? refreshDriveSession;

  /// 网盘「免登录直链」开关（Web 版没有蜘蛛，保持接口一致）。
  bool Function()? guestDriveEnabled;

  /// 当前常驻取流代理端口（Web 无进程）。
  int get activeHostProxyPort => 0;

  Future<void> resetDriveState() async {}

  Future<void> resetForNetworkChange() async {}

  Future<void> stopPlayback() async {}

  Future<void> shutdown() async {}

  void holdPlaybackForExternal() {}

  void beginSearchRound(int round) {}

  void cancelSearchRound(int round) {}

  void setKeepHostsWarm(bool value) {}

  /// 桌面端共用 JVM 的搜索并发上限；其他运行时由各自的执行器调度。
  int? get searchPoolLimit => null;

  void setServePoolSize(int value) {}

  bool supportsWindowsNativePlaybackScan(String flag) => false;

  String globalJar = '';

  bool supportsAListLogin(SourceBean site) => false;

  Future<bool> prepareAListLogin(
    SourceBean site,
    Future<Map<String, String>?> Function(String origin) prompt,
  ) async => true;

  Future<CmsResult> home(SourceBean site) async => const CmsResult();

  Future<CmsResult> category(
    SourceBean site,
    String tid,
    String pg,
    Map<String, String> filters,
  ) async => const CmsResult();

  Future<VodDetail?> detail(SourceBean site, String id) async => null;

  Future<List<VodItem>> search(SourceBean site, String keyword) async =>
      const [];

  Future<PlayResult?> play(
    SourceBean site,
    String flag,
    String id, {
    List<String> vipFlags = const [],
  }) async => null;

  Future<PlayResult?> replayViaServe(
    SourceBean site,
    String flag,
    String id, {
    List<String> vipFlags = const [],
  }) async => null;

  Future<String> live(SourceBean site, String url) async => '';

  Future<String> action(SourceBean site, String action) async => '';

  Future<JarActionOutcome> actionOutcome(
    SourceBean site,
    String action,
  ) async =>
      const JarActionOutcome(text: '', hasAction: false, dialogShown: false);

  Future<JarDialogSession> actionDialogSession(
    SourceBean site,
    String action,
  ) async => JarDialogSession();

  Set<String> jarKeysOf(SiteConfig config) => const {};

  Future<void> purgeJarCaches(Set<String> keepKeys) async {}

  Future<void> refreshCachedJars(
    SiteConfig config, {
    bool force = true,
  }) async {}

  Future<bool> warmUpSite(
    SourceBean site, {
    required bool runtimeReady,
    Duration? timeout,
  }) async => false;

  /// Web 版没有壳内取流进程，探针直接视为就绪。
  Future<bool> warmUpLocalPlayUrl(
    String url, {
    Duration timeout = const Duration(seconds: 20),
  }) async => true;
}
