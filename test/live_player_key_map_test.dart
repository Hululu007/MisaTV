import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/ui/pages/player/live_player_key_map.dart';

/// 直播播放器按键 → 动作：TV 遥控器语义与桌面键盘语义两套映射。
void main() {
  LiveKeyAction of(
    LogicalKeyboardKey key, {
    bool tv = true,
    LiveKeyLayer layer = LiveKeyLayer.root,
  }) => liveKeyActionOf(key, tvSemantics: tv, layer: layer);

  test('桌面和 TV 的专用音量键与静音键交给系统', () {
    for (final tv in [false, true]) {
      for (final layer in LiveKeyLayer.values) {
        for (final key in [
          LogicalKeyboardKey.audioVolumeUp,
          LogicalKeyboardKey.audioVolumeDown,
          LogicalKeyboardKey.audioVolumeMute,
        ]) {
          expect(of(key, tv: tv, layer: layer), LiveKeyAction.none);
        }
      }
    }
  });

  group('根焦点 · TV 语义', () {
    test('OK = 呼出频道面板', () {
      expect(of(LogicalKeyboardKey.enter), LiveKeyAction.openChannels);
      expect(of(LogicalKeyboardKey.numpadEnter), LiveKeyAction.openChannels);
      expect(of(LogicalKeyboardKey.select), LiveKeyAction.openChannels);
      expect(of(LogicalKeyboardKey.gameButtonA), LiveKeyAction.openChannels);
    });

    test('菜单键 = 聚合面板', () {
      expect(of(LogicalKeyboardKey.contextMenu), LiveKeyAction.openMenu);
      expect(of(LogicalKeyboardKey.keyC), LiveKeyAction.openMenu);
    });

    test('上下键 = 上一台 / 下一台，左右键 = 音量', () {
      expect(of(LogicalKeyboardKey.arrowUp), LiveKeyAction.channelUp);
      expect(of(LogicalKeyboardKey.arrowDown), LiveKeyAction.channelDown);
      expect(of(LogicalKeyboardKey.arrowLeft), LiveKeyAction.volumeDown);
      expect(of(LogicalKeyboardKey.arrowRight), LiveKeyAction.volumeUp);
    });

    test('返回键 = 逐层关闭面板后再退出', () {
      expect(of(LogicalKeyboardKey.escape), LiveKeyAction.back);
      expect(of(LogicalKeyboardKey.goBack), LiveKeyAction.back);
      expect(of(LogicalKeyboardKey.browserBack), LiveKeyAction.back);
      expect(of(LogicalKeyboardKey.gameButtonB), LiveKeyAction.back);
    });

    test('数字键换台保留', () {
      expect(of(LogicalKeyboardKey.digit1), LiveKeyAction.digit);
      expect(of(LogicalKeyboardKey.numpad7), LiveKeyAction.digit);
    });

    test('媒体键直通', () {
      expect(of(LogicalKeyboardKey.mediaPlayPause), LiveKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.mediaPlay), LiveKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.mediaPause), LiveKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.mediaStop), LiveKeyAction.stop);
      // 遥控器频道键：直播里就是上一台 / 下一台。
      expect(of(LogicalKeyboardKey.mediaTrackNext), LiveKeyAction.channelDown);
      expect(
        of(LogicalKeyboardKey.mediaTrackPrevious),
        LiveKeyAction.channelUp,
      );
    });

    test('桌面快捷键不丢', () {
      expect(of(LogicalKeyboardKey.keyM), LiveKeyAction.toggleMute);
      expect(of(LogicalKeyboardKey.keyH), LiveKeyAction.showHelp);
      expect(of(LogicalKeyboardKey.f1), LiveKeyAction.showHelp);
    });
  });

  group('根焦点 · 桌面语义（行为不变）', () {
    test('上下键仍是音量，左右键仍不做任何事', () {
      expect(of(LogicalKeyboardKey.arrowUp, tv: false), LiveKeyAction.volumeUp);
      expect(
        of(LogicalKeyboardKey.arrowDown, tv: false),
        LiveKeyAction.volumeDown,
      );
      expect(of(LogicalKeyboardKey.arrowLeft, tv: false), LiveKeyAction.none);
      expect(of(LogicalKeyboardKey.arrowRight, tv: false), LiveKeyAction.none);
    });

    test('Enter / 小键盘 Enter 仍是全屏', () {
      expect(
        of(LogicalKeyboardKey.enter, tv: false),
        LiveKeyAction.toggleFullscreen,
      );
      expect(
        of(LogicalKeyboardKey.numpadEnter, tv: false),
        LiveKeyAction.toggleFullscreen,
      );
    });

    test('空格 / 遥控器 OK / 手柄 A 不新增行为', () {
      expect(of(LogicalKeyboardKey.space, tv: false), LiveKeyAction.none);
      expect(of(LogicalKeyboardKey.select, tv: false), LiveKeyAction.none);
      expect(of(LogicalKeyboardKey.gameButtonA, tv: false), LiveKeyAction.none);
    });

    test('菜单键不新增行为', () {
      expect(of(LogicalKeyboardKey.contextMenu, tv: false), LiveKeyAction.none);
      expect(of(LogicalKeyboardKey.keyC, tv: false), LiveKeyAction.none);
    });

    test('只有 Esc 算返回键', () {
      expect(of(LogicalKeyboardKey.escape, tv: false), LiveKeyAction.back);
      expect(of(LogicalKeyboardKey.goBack, tv: false), LiveKeyAction.none);
      expect(of(LogicalKeyboardKey.browserBack, tv: false), LiveKeyAction.none);
      expect(of(LogicalKeyboardKey.gameButtonB, tv: false), LiveKeyAction.none);
    });

    test('数字键 / M / H / F1 保持', () {
      expect(of(LogicalKeyboardKey.digit3, tv: false), LiveKeyAction.digit);
      expect(of(LogicalKeyboardKey.numpad0, tv: false), LiveKeyAction.digit);
      expect(of(LogicalKeyboardKey.keyM, tv: false), LiveKeyAction.toggleMute);
      expect(of(LogicalKeyboardKey.keyH, tv: false), LiveKeyAction.showHelp);
      expect(of(LogicalKeyboardKey.f1, tv: false), LiveKeyAction.showHelp);
    });
  });

  group('控制栏焦点层', () {
    test('方向键交回焦点遍历（两种语义都一样）', () {
      for (final tv in const [true, false]) {
        for (final key in const <LogicalKeyboardKey>[
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
        ]) {
          expect(
            of(key, tv: tv, layer: LiveKeyLayer.chrome),
            LiveKeyAction.none,
            reason: '$key 应交回焦点遍历',
          );
        }
      }
    });

    test('其余按键继续按根焦点处理', () {
      expect(
        of(LogicalKeyboardKey.escape, layer: LiveKeyLayer.chrome),
        LiveKeyAction.back,
      );
      expect(
        of(LogicalKeyboardKey.contextMenu, layer: LiveKeyLayer.chrome),
        LiveKeyAction.openMenu,
      );
      expect(
        of(LogicalKeyboardKey.digit5, layer: LiveKeyLayer.chrome),
        LiveKeyAction.digit,
      );
      expect(
        of(LogicalKeyboardKey.keyM, layer: LiveKeyLayer.chrome),
        LiveKeyAction.toggleMute,
      );
    });
  });

  group('面板层', () {
    test('返回键关闭最上层面板', () {
      for (final tv in const [true, false]) {
        expect(
          of(LogicalKeyboardKey.escape, tv: tv, layer: LiveKeyLayer.panel),
          LiveKeyAction.closePanel,
        );
        expect(
          of(LogicalKeyboardKey.goBack, tv: tv, layer: LiveKeyLayer.panel),
          LiveKeyAction.closePanel,
        );
      }
    });

    test('其余按键交给面板自己', () {
      for (final key in const <LogicalKeyboardKey>[
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.digit1,
        LogicalKeyboardKey.keyM,
        LogicalKeyboardKey.contextMenu,
        LogicalKeyboardKey.mediaPlayPause,
      ]) {
        expect(
          of(key, layer: LiveKeyLayer.panel),
          LiveKeyAction.none,
          reason: '$key 应交给面板',
        );
      }
    });
  });
}
