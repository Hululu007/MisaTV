import 'dart:convert';

import '../../models/live.dart';
import '../../models/site_config.dart';
import '../../models/vod.dart';
import '../live/epg.dart';

/// 交给独立播放器窗口的一次点播会话快照。
///
/// 子窗口有独立的 Flutter 引擎与 AppState，不能直接共享主窗口对象，
/// 所以把详情、线路、选集与已经取好的首播地址序列化过去。
class VodWindowSession {
  const VodWindowSession({
    required this.detail,
    required this.site,
    required this.flag,
    required this.episodeIndex,
    required this.episodes,
    this.initialPlay,
    this.initialFromEpisode = false,
    this.startPositionMs = 0,
    this.ephemeral = false,
    this.loadFullDetail = false,
    this.historyEpisodeIndex,
    this.viewerId,
    this.viewerSessionId,
    this.versionId,
  });

  final VodDetail detail;
  final SourceBean site;
  final String flag;
  final int episodeIndex;
  final List<Episode> episodes;
  final PlayResult? initialPlay;

  /// 主窗口预取了原始剧集地址，历史中仍需保留该地址以便下次重新取链。
  final bool initialFromEpisode;
  final int startPositionMs;
  final bool ephemeral;

  /// 主窗口传入的可信剪辑版本（null = 未知）。
  final String? versionId;

  /// 快速起播会话只有当前一集，子窗口启动后自行补全完整选集。
  final bool loadFullDetail;
  final int? historyEpisodeIndex;

  /// 主窗口在载荷生成时绑定的成员/会话：子窗口晚启动或主窗口切换成员后
  /// 仍按打开时的归属记录进度。
  final String? viewerId;
  final String? viewerSessionId;

  Map<String, dynamic> toJson() => {
    'detail': detail.toJson(),
    'site': site.toJson(),
    'flag': flag,
    'episodeIndex': episodeIndex,
    if (initialFromEpisode) 'initialFromEpisode': true,
    'episodes': episodes.map((e) => e.toJson()).toList(),
    'initialPlay': initialPlay == null
        ? null
        : {
            ...initialPlay!.toJson(includeAlternatives: true),
            // 仅传给独立播放器，带服务端鉴权或本地权限回调的字幕必须由原入口重新解析。
            if (initialPlay!.sidecars.isNotEmpty)
              'subs': [
                for (final item in initialPlay!.sidecars)
                  if (item.allowed == null &&
                      item.headers.isEmpty &&
                      ['http', 'https'].contains(item.uri.scheme))
                    {'name': item.name, 'url': item.uri.toString()},
              ],
          },
    'startPositionMs': startPositionMs,
    'ephemeral': ephemeral,
    'loadFullDetail': loadFullDetail,
    if (historyEpisodeIndex != null) 'historyEpisodeIndex': historyEpisodeIndex,
    if (viewerId != null) 'viewerId': viewerId,
    if (viewerSessionId != null) 'viewerSessionId': viewerSessionId,
    if (versionId != null) 'versionId': versionId,
  };

  factory VodWindowSession.fromJson(
    Map<String, dynamic> json,
  ) => VodWindowSession(
    detail: VodDetail.fromJson(
      Map<String, dynamic>.from(json['detail'] as Map? ?? const {}),
    ),
    site: SourceBean.fromJson(
      Map<String, dynamic>.from(json['site'] as Map? ?? const {}),
    ),
    flag: (json['flag'] ?? '').toString(),
    episodeIndex: (json['episodeIndex'] as num?)?.toInt() ?? 0,
    initialFromEpisode: json['initialFromEpisode'] == true,
    episodes: [
      for (final item
          in (json['episodes'] is List ? json['episodes'] as List : const []))
        if (item is Map) Episode.fromJson(Map<String, dynamic>.from(item)),
    ],
    initialPlay: json['initialPlay'] is Map
        ? PlayResult.fromJson(
            Map<String, dynamic>.from(json['initialPlay'] as Map),
          )
        : null,
    startPositionMs: (json['startPositionMs'] as num?)?.toInt() ?? 0,
    ephemeral: (json['ephemeral'] as bool?) ?? false,
    loadFullDetail: (json['loadFullDetail'] as bool?) ?? false,
    historyEpisodeIndex: (json['historyEpisodeIndex'] as num?)?.toInt(),
    viewerId: json['viewerId'] is String ? json['viewerId'] as String : null,
    viewerSessionId: json['viewerSessionId'] is String
        ? json['viewerSessionId'] as String
        : null,
    versionId: json['versionId'] is String ? json['versionId'] as String : null,
  );
}

/// 交给独立播放器窗口的一次直播会话快照。
class LiveWindowSession {
  const LiveWindowSession({
    required this.bean,
    required this.channel,
    required this.initialLine,
    this.epg,
    this.groups = const [],
    this.epgEntries = const {},
    this.initialGroup = '',
  });

  final LiveBean bean;
  final LiveChannel channel;
  final LiveLine initialLine;
  final EpgEntry? epg;
  final List<LiveGroup> groups;
  final Map<String, EpgEntry> epgEntries;
  final String initialGroup;

  Map<String, dynamic> toJson() => {
    'bean': bean.toJson(),
    'channel': channel.toJson(),
    'initialLine': initialLine.toJson(),
    if (epg != null) 'epg': epg!.toJson(),
    'groups': groups.map((e) => e.toJson()).toList(),
    'epgEntries': {
      for (final entry in epgEntries.entries) entry.key: entry.value.toJson(),
    },
    'initialGroup': initialGroup,
  };

  factory LiveWindowSession.fromJson(
    Map<String, dynamic> json,
  ) => LiveWindowSession(
    bean: LiveBean.fromJson(
      Map<String, dynamic>.from(json['bean'] as Map? ?? const {}),
    ),
    channel: LiveChannel.fromJson(
      Map<String, dynamic>.from(json['channel'] as Map? ?? const {}),
    ),
    initialLine: LiveLine.fromJson(
      Map<String, dynamic>.from(json['initialLine'] as Map? ?? const {}),
    ),
    epg: json['epg'] is Map
        ? EpgEntry.fromJson(Map<String, dynamic>.from(json['epg'] as Map))
        : null,
    groups: [
      for (final item
          in (json['groups'] is List ? json['groups'] as List : const []))
        if (item is Map) LiveGroup.fromJson(Map<String, dynamic>.from(item)),
    ],
    epgEntries: {
      for (final entry
          in (json['epgEntries'] is Map ? json['epgEntries'] as Map : const {})
              .entries)
        if (entry.value is Map)
          entry.key.toString(): EpgEntry.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          ),
    },
    initialGroup: (json['initialGroup'] ?? '').toString(),
  );
}

/// 独立播放器窗口的启动参数前缀；后面跟载荷 JSON 文件的绝对路径。
const standalonePlayerWindowArgPrefix = 'misa-player:';

/// 从窗口参数里取出载荷文件路径。
///
/// 子窗口是 `desktop_multi_window` 用 `multi_window <id> <argument>` 重跑同一
/// 入口的，参数里带着 [standalonePlayerWindowArgPrefix]；直接把它当文件路径读
/// 会得到「载荷无效」，所以两条入口都必须先过这里。不是独立播放器窗口时返回 null。
String? standalonePlayerPayloadPath(String? raw) {
  final text = (raw ?? '').trim();
  if (!text.startsWith(standalonePlayerWindowArgPrefix)) return null;
  final path = text.substring(standalonePlayerWindowArgPrefix.length).trim();
  return path.isEmpty ? null : path;
}

/// 独立播放器窗口的载荷：`kind` 决定子窗口渲染点播还是直播播放器。
class PlayerWindowPayload {
  const PlayerWindowPayload._({required this.kind, this.vod, this.live});

  factory PlayerWindowPayload.vod(VodWindowSession session) =>
      PlayerWindowPayload._(kind: 'vod', vod: session);

  factory PlayerWindowPayload.live(LiveWindowSession session) =>
      PlayerWindowPayload._(kind: 'live', live: session);

  final String kind;
  final VodWindowSession? vod;
  final LiveWindowSession? live;

  String encode() => jsonEncode({
    'kind': kind,
    if (vod != null) 'vod': vod!.toJson(),
    if (live != null) 'live': live!.toJson(),
  });

  static PlayerWindowPayload? decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final kind = (decoded['kind'] ?? '').toString();
      if (kind == 'vod' && decoded['vod'] is Map) {
        return PlayerWindowPayload.vod(
          VodWindowSession.fromJson(
            Map<String, dynamic>.from(decoded['vod'] as Map),
          ),
        );
      }
      if (kind == 'live' && decoded['live'] is Map) {
        return PlayerWindowPayload.live(
          LiveWindowSession.fromJson(
            Map<String, dynamic>.from(decoded['live'] as Map),
          ),
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}
