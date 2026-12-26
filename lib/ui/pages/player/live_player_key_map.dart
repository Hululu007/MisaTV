import 'package:flutter/services.dart';

import '../../immersive/tv_keys.dart';

/// 直播播放器按键处理的三个层级。
///
///   · [panel]：有面板打开 —— 只认返回键（关掉最上层面板），其余交给面板；
///   · [chrome]：焦点在控制栏里 —— 方向键交回焦点遍历；
///   · [root]：焦点在画面上 —— 完整快捷键。
enum LiveKeyLayer { panel, chrome, root }

/// 直播播放器按键最终落到哪个动作上。
enum LiveKeyAction {
  /// 不归播放器管：交回框架默认处理（焦点遍历 / 面板内的控件）。
  none,

  /// 关闭最上层面板。
  closePanel,

  /// 数字键换台：具体数字由页面自己取。
  digit,

  /// 呼出频道面板（遥控器 OK）。
  openChannels,

  /// 呼出聚合面板（菜单键）。
  openMenu,

  /// 上一台 / 下一台（TV 语义的上下键）。
  channelUp,
  channelDown,

  volumeUp,
  volumeDown,
  toggleMute,
  toggleFullscreen,

  /// 返回：全屏则退出全屏，否则退出播放器。
  back,

  showHelp,
  togglePlay,
  stop,
}

/// 把物理按键翻译成直播播放器动作。
///
/// 抽成纯函数的原因与点播播放器一致：TV 与桌面两套语义、三层分派的组合只有
/// 能单测才敢说「桌面习惯没变」。[tvSemantics] 为假时**不新增任何按键**，
/// 原有快捷键（数字键 / ↑↓ 音量 / M / Enter / Esc / H·F1）逐条保持原语义。
LiveKeyAction liveKeyActionOf(
  LogicalKeyboardKey key, {
  required bool tvSemantics,
  required LiveKeyLayer layer,
}) {
  final intent = tvIntentOf(key, tvSemantics: tvSemantics);

  // 面板层：返回键关掉最上层面板，其余全部交给面板自己的焦点与激活。
  if (layer == LiveKeyLayer.panel) {
    return intent == TvIntent.back
        ? LiveKeyAction.closePanel
        : LiveKeyAction.none;
  }

  // 控制栏层：方向键必须交回焦点遍历，否则遥控器进得去却出不来。
  if (layer == LiveKeyLayer.chrome) {
    switch (intent) {
      case TvIntent.up:
      case TvIntent.down:
      case TvIntent.left:
      case TvIntent.right:
        return LiveKeyAction.none;
      default:
        break; // 其余按键继续按根焦点处理
    }
  }

  // 数字键换台在两种语义下都保留（面板层已在上面拦掉）。
  if (tvDigitOf(key) != null) return LiveKeyAction.digit;

  // 专用音量键交给系统，避免同时改变系统和播放器音量。
  switch (intent) {
    case TvIntent.playPause:
      return LiveKeyAction.togglePlay;
    case TvIntent.stop:
      return LiveKeyAction.stop;
    case TvIntent.next:
      // 遥控器上的「下一曲 / 频道+」键：直播里就是下一台。
      return LiveKeyAction.channelDown;
    case TvIntent.previous:
      return LiveKeyAction.channelUp;
    case TvIntent.volumeUp:
    case TvIntent.volumeDown:
    case TvIntent.mute:
      return LiveKeyAction.none;
    default:
      break;
  }

  switch (intent) {
    case TvIntent.up:
      // TV：上下键换台；桌面：上下键调音量（原行为）。
      return tvSemantics ? LiveKeyAction.channelUp : LiveKeyAction.volumeUp;
    case TvIntent.down:
      return tvSemantics ? LiveKeyAction.channelDown : LiveKeyAction.volumeDown;
    case TvIntent.left:
      // 桌面版左右键原本不做任何事，保持不变。
      return tvSemantics ? LiveKeyAction.volumeDown : LiveKeyAction.none;
    case TvIntent.right:
      return tvSemantics ? LiveKeyAction.volumeUp : LiveKeyAction.none;
    case TvIntent.ok:
      // TV：OK = 呼出频道面板；桌面：Enter / 小键盘 Enter 仍是全屏，
      // 空格 / 遥控器 OK / 手柄 A 不新增行为。
      if (tvSemantics) return LiveKeyAction.openChannels;
      return key == LogicalKeyboardKey.enter ||
              key == LogicalKeyboardKey.numpadEnter
          ? LiveKeyAction.toggleFullscreen
          : LiveKeyAction.none;
    case TvIntent.menu:
      // 普通版不新增菜单键：聚合面板是 TV 遥控器语义的一部分。
      return tvSemantics ? LiveKeyAction.openMenu : LiveKeyAction.none;
    case TvIntent.back:
      // 桌面只认 Esc；遥控器返回键 / 手柄 B 留给 TV 语义。
      return tvSemantics || key == LogicalKeyboardKey.escape
          ? LiveKeyAction.back
          : LiveKeyAction.none;
    default:
      break;
  }

  if (key == LogicalKeyboardKey.keyM) return LiveKeyAction.toggleMute;
  if (key == LogicalKeyboardKey.keyH || key == LogicalKeyboardKey.f1) {
    return LiveKeyAction.showHelp;
  }
  return LiveKeyAction.none;
}
