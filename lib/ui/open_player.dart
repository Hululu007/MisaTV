import 'package:material_ui/material_ui.dart';

import '../core/logging/app_log.dart';
import '../core/platform/player_window.dart';
import '../models/live.dart';
import '../models/site_config.dart';
import '../models/user_data.dart';
import '../models/vod.dart';
import '../services/live/epg.dart';
import '../services/player/external_players.dart';
import '../services/player/player_window_session.dart';
import '../state/app_state.dart';
import 'default_external_player.dart';
import 'parse_play.dart';
import 'pages/live_player_page.dart';
import 'pages/player_page.dart';

/// 内置播放器是否应该开在独立窗口里。
///
/// 沉浸观影模式始终用主窗口内嵌播放器；Web / 移动端没有多窗口能力。
bool shouldUseStandalonePlayer(AppState app) =>
    supportsStandalonePlayerWindow && app.playerSettings.effectivePopOutPlayer;

/// 统一的点播播放入口。
///
/// **顺序很重要**：先尝试「设置里的默认播放器」（外部播放器 / MPV），
/// 只有它明确拒绝时才开内置播放器。
///
/// 以前这段判断只写在详情页，历史页 / 收藏页 / raw_play 这些入口直接调
/// 本函数，于是无论设置选了什么都会开内置播放器 —— 用户感受就是
/// 「外部播放器设置不生效」。现在所有入口共用同一条判断。
Future<void> openVodPlayer(
  BuildContext context,
  AppState app,
  PlayerSession session, {
  bool rootNavigator = false,
  bool forceEmbedded = false,
  Future<void> Function(String, List<String>) startExternalProcess =
      startExternalPlayerProcess,
}) async {
  final historyIndex = session.persistentEpisodeIndex(
    session.episodes,
    session.episodeIndex,
  );
  // 一起看观众必须用内嵌播放器：外部播放器 / 独立窗口没有房间状态监听，
  // 进度不会跟随房主，聊天和成员管理也不在。
  final viewer = app.activeViewerId;
  final profile = app.activeProfileId;
  bool active() =>
      context.mounted &&
      viewer == app.activeViewerId &&
      profile == app.activeProfileId;
  bool useExternal() =>
      !forceEmbedded &&
      normalizeDefaultPlayer(app.playerSettings.defaultPlayer) !=
          kDefaultPlayerBuiltin;
  var attempted = false;
  Future<bool> tryExternal(
    PlayResult play,
    bool Function() isCurrent,
    VoidCallback? onLaunched,
  ) async {
    bool valid() => active() && isCurrent() && useExternal();
    if (attempted || !valid()) return false;
    attempted = true;
    var launched = false;
    try {
      return await DefaultExternalPlayer.tryOpen(
        app: app,
        site: session.site,
        detail: session.detail,
        flag: session.flag,
        index: session.episodeIndex,
        historyEpisodeIndex: historyIndex,
        episodes: session.episodes,
        play: play,
        startMs: session.startPositionMs,
        ephemeral: session.ephemeral,
        legacyDirectUrl:
            session.loadFullDetail != null && session.initialPlay != null,
        onMessage: (m) => _showPlayerMessage(context, m),
        isAlive: valid,
        onLaunched: () {
          launched = true;
          onLaunched?.call();
        },
        startProcess: startExternalProcess,
      );
    } catch (e) {
      if (launched) return true;
      AppLog.w('external', '外部播放器准备失败，改用内置播放器', e);
      return false;
    }
  }

  PlayResult? preResolved;
  var deferred = false;
  if (useExternal()) {
    final route = ModalRoute.of(context);
    bool current() => route?.isCurrent ?? true;
    final index = session.episodeIndex;
    final serverMedia = session.detail.sourceKey.startsWith('media:');
    if (session.initialPlay == null &&
        session.resolveEpisode == null &&
        !serverMedia &&
        index >= 0 &&
        index < session.episodes.length) {
      // 历史快开只带原始集数描述符，收藏/追片也可能只有已核对的选集。
      // 仅为外部播放器预取当前集；内置回退复用结果，避免重复请求蜘蛛。
      _showPlayerMessage(context, '正在获取播放地址…');
      try {
        preResolved = await resolveSubscriptionEpisode(
          context,
          app,
          session.site,
          session.flag,
          session.episodes[index].url,
        );
      } catch (e) {
        preResolved = PlayResult(url: '', message: '取链失败：$e');
      }
      if (!active() || !current()) return;
    }
    var play = session.initialPlay ?? preResolved;
    // 独立窗口有自己的引擎和取流服务，无法把回调传过去。先在主窗口
    // 完成需要嗅探的解析，只有外部播放器不能接手时才创建内置窗口。
    if (play != null &&
        play.parse != 0 &&
        play.externalLink.isEmpty &&
        !serverMedia &&
        index >= 0 &&
        index < session.episodes.length &&
        shouldUseStandalonePlayer(app)) {
      if (!context.mounted) return;
      try {
        final parsed = await resolveParsedPlay(
          context,
          app,
          session.site,
          play,
          rawUrl: session.episodes[index].url,
        );
        if (!active() || !current()) return;
        preResolved = play = await app.unwrapPlayPage(parsed);
      } catch (e) {
        AppLog.w('external', '主窗口解析失败，交给内置播放器处理', e);
      }
      if (!active() || !current()) return;
    }
    if (play != null && (serverMedia || (play.parse == 0 && play.playable))) {
      if (await tryExternal(play, current, null)) return;
      if (!active() || !current()) return;
    } else if (!serverMedia && session.resolveEpisode == null) {
      // 嗅探或登录需要播放器页面；只在首播解析结束后尝试一次。
      deferred = true;
    }
  }
  if (!forceEmbedded && shouldUseStandalonePlayer(app)) {
    // 首播地址可能已经指向主窗口 JVM 的本机 /chunk：子窗口播放期间不能回收。
    app.sourceService.jar.holdPlaybackForExternal();
    // 打开时绑定成员/会话：子窗口初始化前主窗口切成员也不会改变归属。
    final binding = await app.prepareStandalonePlaybackBinding(
      detail: session.detail,
      site: session.site,
      flag: session.flag,
      episodeIndex: historyIndex,
      episodeName:
          session.episodeIndex >= 0 &&
              session.episodeIndex < session.episodes.length
          ? session.episodes[session.episodeIndex].name
          : '',
      totalEpisodes: session.episodes.length,
    );
    final opened = await openStandalonePlayerWindow(
      payload: PlayerWindowPayload.vod(
        VodWindowSession(
          detail: session.detail,
          site: session.site,
          flag: session.flag,
          episodeIndex: session.episodeIndex,
          episodes: session.episodes,
          initialPlay: preResolved ?? session.initialPlay,
          initialFromEpisode:
              preResolved != null && session.initialPlay == null,
          startPositionMs: session.startPositionMs,
          ephemeral: session.ephemeral,
          versionId: session.versionId,
          loadFullDetail: session.loadFullDetail != null,
          historyEpisodeIndex: session.historyEpisodeIndex,
          viewerId: binding?.viewerId,
          viewerSessionId: binding?.sessionId,
        ),
      ),
    );
    if (opened) return;
    // 窗口创建失败时退回原来的内嵌播放器，不能让点击没有反应。
  }
  if (!context.mounted) return;
  await Navigator.of(context, rootNavigator: rootNavigator).push(
    MaterialPageRoute(
      builder: (_) => PlayerPage(
        session: session,
        preResolvedPlay: preResolved,
        onInitialPlayResolved: deferred ? tryExternal : null,
      ),
    ),
  );
}

/// 播放器提示：优先用 ScaffoldMessenger，没有 Scaffold 时静默忽略。
void _showPlayerMessage(BuildContext context, String message) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.showSnackBar(
    SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
  );
}

Future<void> openLivePlayer(
  BuildContext context,
  AppState app, {
  required LiveBean bean,
  required LiveChannel channel,
  required LiveLine initialLine,
  EpgEntry? epg,
  List<LiveGroup> groups = const [],
  Map<String, EpgEntry> epgEntries = const {},
  String initialGroup = '',
}) async {
  if (shouldUseStandalonePlayer(app)) {
    final opened = await openStandalonePlayerWindow(
      payload: PlayerWindowPayload.live(
        LiveWindowSession(
          bean: bean,
          channel: channel,
          initialLine: initialLine,
          epg: epg,
          groups: groups,
          epgEntries: epgEntries,
          initialGroup: initialGroup,
        ),
      ),
    );
    if (opened) return;
  }
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => LivePlayerPage(
        bean: bean,
        channel: channel,
        initialLine: initialLine,
        epg: epg,
        groups: groups,
        epgEntries: epgEntries,
        initialGroup: initialGroup,
      ),
    ),
  );
}
