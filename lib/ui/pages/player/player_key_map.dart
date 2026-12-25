import 'package:flutter/services.dart';

import '../../immersive/tv_keys.dart';

/// 播放器按键处理的三个层级。
///
/// 遥控器进播放器后可能停在三种位置，语义完全不同：
///   · [panel]：有面板打开 —— 只认返回键（关掉最上层面板），其余交给面板；
///   · [chrome]：焦点在控制栏里 —— 方向键交回焦点遍历，菜单键开聚合面板；
///   · [root]：焦点在画面上 —— 左右快进快退，TV 上下进入进度条。
enum PlayerKeyLayer { panel, chrome, root }

/// 播放器按键最终落到哪个动作上。
enum PlayerKeyAction {
  /// 不归播放器管：交回框架默认处理（焦点遍历 / 面板内的控件）。
  none,

  focusTimeline,

  /// 关闭最上层面板。
  closePanel,

  /// 播放 / 暂停（TV 语义下同时唤出控制栏）。
  togglePlay,

  /// 暂停（媒体停止键）。
  stop,

  seekBackward,
  seekForward,
  volumeUp,
  volumeDown,
  toggleMute,
  toggleFullscreen,

  /// 返回：全屏则退出全屏，否则请求退出播放器。
  back,

  /// 打开聚合面板（选集 / 线路 / 画面比例 / 音轨 / 字幕 / 弹幕 / 倍速 / 跳过 / 设置）。
  openMenu,

  showHelp,
  nextEpisode,
  previousEpisode,
}

/// 把物理按键翻译成播放器动作。
///
/// 抽成纯函数的原因：TV 与桌面两套语义、三层分派的组合很多，只有能单测
/// 才敢说「普通版行为没变」。[tvSemantics] 为假时**不新增任何按键**，
/// 旧快捷键（空格 / 方向键 / M / F / Enter / Esc / H / F1）逐条保持原语义。
PlayerKeyAction playerKeyActionOf(
  LogicalKeyboardKey key, {
  required bool tvSemantics,
  required PlayerKeyLayer layer,
  bool tvRemote = false,
}) {
  final intent = tvIntentOf(key, tvSemantics: tvSemantics);

  // 面板层：返回键关掉最上层面板，其余全部交给面板自己的焦点与激活。
  if (layer == PlayerKeyLayer.panel) {
    return intent == TvIntent.back
        ? PlayerKeyAction.closePanel
        : PlayerKeyAction.none;
  }

  // 控制栏层：方向键必须交回焦点遍历 —— 旧实现无条件吞掉方向键，
  // 遥控器永远只能在画面上 seek / 调音量，进不了控制栏。
  if (layer == PlayerKeyLayer.chrome) {
    if (tvRemote && intent == TvIntent.ok) return PlayerKeyAction.none;
    switch (intent) {
      case TvIntent.up:
      case TvIntent.down:
      case TvIntent.left:
      case TvIntent.right:
        return PlayerKeyAction.none;
      case TvIntent.menu:
        if (tvSemantics) return PlayerKeyAction.openMenu;
        return PlayerKeyAction.none;
      default:
        break; // 其余按键继续按根焦点处理
    }
  }

  // 专用音量键交给系统，避免同时改变系统和播放器音量。
  switch (intent) {
    case TvIntent.playPause:
      return PlayerKeyAction.togglePlay;
    case TvIntent.stop:
      return PlayerKeyAction.stop;
    case TvIntent.next:
      return PlayerKeyAction.nextEpisode;
    case TvIntent.previous:
      return PlayerKeyAction.previousEpisode;
    case TvIntent.fastForward:
      return PlayerKeyAction.seekForward;
    case TvIntent.rewind:
      return PlayerKeyAction.seekBackward;
    case TvIntent.volumeUp:
    case TvIntent.volumeDown:
    case TvIntent.mute:
      return PlayerKeyAction.none;
    default:
      break;
  }

  // 空格在两种语义下都是播放 / 暂停（桌面键盘习惯不能退化）。
  // 必须排在确定键之前：非 TV 语义下 tvIntentOf 会把空格也当成确定键。
  if (key == LogicalKeyboardKey.space) return PlayerKeyAction.togglePlay;

  switch (intent) {
    case TvIntent.up:
      return tvRemote
          ? PlayerKeyAction.focusTimeline
          : PlayerKeyAction.volumeUp;
    case TvIntent.down:
      return tvRemote
          ? PlayerKeyAction.focusTimeline
          : PlayerKeyAction.volumeDown;
    case TvIntent.left:
      return PlayerKeyAction.seekBackward;
    case TvIntent.right:
      return PlayerKeyAction.seekForward;
    case TvIntent.ok:
      // TV 语义：OK = 播放 / 暂停并唤出控制栏。
      // 桌面：Enter / 小键盘 Enter 仍是全屏，遥控器 OK 与手柄 A 不改行为。
      if (tvSemantics) return PlayerKeyAction.togglePlay;
      return key == LogicalKeyboardKey.enter ||
              key == LogicalKeyboardKey.numpadEnter
          ? PlayerKeyAction.toggleFullscreen
          : PlayerKeyAction.none;
    case TvIntent.menu:
      // 普通版不新增菜单键：聚合面板是 TV 遥控器语义的一部分。
      return tvSemantics ? PlayerKeyAction.openMenu : PlayerKeyAction.none;
    case TvIntent.back:
      // 桌面只认 Esc；遥控器返回键 / 手柄 B 留给 TV 语义。
      return tvSemantics || key == LogicalKeyboardKey.escape
          ? PlayerKeyAction.back
          : PlayerKeyAction.none;
    default:
      break;
  }

  if (key == LogicalKeyboardKey.keyF) return PlayerKeyAction.toggleFullscreen;
  if (key == LogicalKeyboardKey.keyM) return PlayerKeyAction.toggleMute;
  if (key == LogicalKeyboardKey.keyH || key == LogicalKeyboardKey.f1) {
    return PlayerKeyAction.showHelp;
  }
  return PlayerKeyAction.none;
}
