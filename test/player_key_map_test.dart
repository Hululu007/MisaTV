import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/ui/pages/player/player_key_map.dart';

/// 播放器按键 → 动作：TV 遥控器语义与桌面键盘语义两套映射。
void main() {
  PlayerKeyAction of(
    LogicalKeyboardKey key, {
    bool tv = true,
    PlayerKeyLayer layer = PlayerKeyLayer.root,
  }) => playerKeyActionOf(key, tvSemantics: tv, layer: layer);

  test('桌面和 TV 的专用音量键与静音键交给系统', () {
    for (final tv in [false, true]) {
      for (final layer in PlayerKeyLayer.values) {
        for (final key in [
          LogicalKeyboardKey.audioVolumeUp,
          LogicalKeyboardKey.audioVolumeDown,
          LogicalKeyboardKey.audioVolumeMute,
        ]) {
          expect(of(key, tv: tv, layer: layer), PlayerKeyAction.none);
        }
      }
    }
  });

  group('根焦点 · TV 语义', () {
    test('OK = 播放 / 暂停并唤出控制栏', () {
      expect(of(LogicalKeyboardKey.enter), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.numpadEnter), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.select), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.gameButtonA), PlayerKeyAction.togglePlay);
    });

    test('菜单键 = 聚合面板', () {
      expect(of(LogicalKeyboardKey.contextMenu), PlayerKeyAction.openMenu);
      expect(of(LogicalKeyboardKey.keyC), PlayerKeyAction.openMenu);
    });

    test('返回键 = 退出全屏 / 退出播放器', () {
      expect(of(LogicalKeyboardKey.escape), PlayerKeyAction.back);
      expect(of(LogicalKeyboardKey.goBack), PlayerKeyAction.back);
      expect(of(LogicalKeyboardKey.browserBack), PlayerKeyAction.back);
      expect(of(LogicalKeyboardKey.gameButtonB), PlayerKeyAction.back);
    });

    test('方向键仍是 seek / 音量', () {
      expect(of(LogicalKeyboardKey.arrowLeft), PlayerKeyAction.seekBackward);
      expect(of(LogicalKeyboardKey.arrowRight), PlayerKeyAction.seekForward);
      expect(of(LogicalKeyboardKey.arrowUp), PlayerKeyAction.volumeUp);
      expect(of(LogicalKeyboardKey.arrowDown), PlayerKeyAction.volumeDown);
    });

    test('媒体键直通', () {
      expect(of(LogicalKeyboardKey.mediaPlayPause), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.mediaPlay), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.mediaPause), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.mediaStop), PlayerKeyAction.stop);
      expect(
        of(LogicalKeyboardKey.mediaTrackNext),
        PlayerKeyAction.nextEpisode,
      );
      expect(
        of(LogicalKeyboardKey.mediaTrackPrevious),
        PlayerKeyAction.previousEpisode,
      );
      expect(
        of(LogicalKeyboardKey.mediaFastForward),
        PlayerKeyAction.seekForward,
      );
      expect(of(LogicalKeyboardKey.mediaRewind), PlayerKeyAction.seekBackward);
    });

    test('桌面快捷键不丢', () {
      expect(of(LogicalKeyboardKey.space), PlayerKeyAction.togglePlay);
      expect(of(LogicalKeyboardKey.keyF), PlayerKeyAction.toggleFullscreen);
      expect(of(LogicalKeyboardKey.keyM), PlayerKeyAction.toggleMute);
      expect(of(LogicalKeyboardKey.keyH), PlayerKeyAction.showHelp);
      expect(of(LogicalKeyboardKey.f1), PlayerKeyAction.showHelp);
    });

    test('数字键不拦截', () {
      expect(of(LogicalKeyboardKey.digit1), PlayerKeyAction.none);
      expect(of(LogicalKeyboardKey.keyQ), PlayerKeyAction.none);
    });
  });

  group('根焦点 · 桌面语义（普通版行为不变）', () {
    test('Enter / 小键盘 Enter 仍是全屏', () {
      expect(
        of(LogicalKeyboardKey.enter, tv: false),
        PlayerKeyAction.toggleFullscreen,
      );
      expect(
        of(LogicalKeyboardKey.numpadEnter, tv: false),
        PlayerKeyAction.toggleFullscreen,
      );
    });

    test('遥控器 OK / 手柄 A 不新增行为', () {
      expect(of(LogicalKeyboardKey.select, tv: false), PlayerKeyAction.none);
      expect(
        of(LogicalKeyboardKey.gameButtonA, tv: false),
        PlayerKeyAction.none,
      );
    });

    test('菜单键不新增行为', () {
      expect(
        of(LogicalKeyboardKey.contextMenu, tv: false),
        PlayerKeyAction.none,
      );
      expect(of(LogicalKeyboardKey.keyC, tv: false), PlayerKeyAction.none);
    });

    test('只有 Esc 算返回键', () {
      expect(of(LogicalKeyboardKey.escape, tv: false), PlayerKeyAction.back);
      expect(of(LogicalKeyboardKey.goBack, tv: false), PlayerKeyAction.none);
      expect(
        of(LogicalKeyboardKey.browserBack, tv: false),
        PlayerKeyAction.none,
      );
      expect(
        of(LogicalKeyboardKey.gameButtonB, tv: false),
        PlayerKeyAction.none,
      );
    });

    test('原有快捷键逐条保持', () {
      expect(
        of(LogicalKeyboardKey.space, tv: false),
        PlayerKeyAction.togglePlay,
      );
      expect(
        of(LogicalKeyboardKey.arrowLeft, tv: false),
        PlayerKeyAction.seekBackward,
      );
      expect(
        of(LogicalKeyboardKey.arrowRight, tv: false),
        PlayerKeyAction.seekForward,
      );
      expect(
        of(LogicalKeyboardKey.arrowUp, tv: false),
        PlayerKeyAction.volumeUp,
      );
      expect(
        of(LogicalKeyboardKey.arrowDown, tv: false),
        PlayerKeyAction.volumeDown,
      );
      expect(
        of(LogicalKeyboardKey.keyM, tv: false),
        PlayerKeyAction.toggleMute,
      );
      expect(
        of(LogicalKeyboardKey.keyF, tv: false),
        PlayerKeyAction.toggleFullscreen,
      );
      expect(of(LogicalKeyboardKey.keyH, tv: false), PlayerKeyAction.showHelp);
      expect(of(LogicalKeyboardKey.f1, tv: false), PlayerKeyAction.showHelp);
    });
  });

  group('控制栏焦点层', () {
    test('方向键交回焦点遍历', () {
      for (final tv in const [true, false]) {
        expect(
          of(
            LogicalKeyboardKey.arrowLeft,
            tv: tv,
            layer: PlayerKeyLayer.chrome,
          ),
          PlayerKeyAction.none,
        );
        expect(
          of(
            LogicalKeyboardKey.arrowRight,
            tv: tv,
            layer: PlayerKeyLayer.chrome,
          ),
          PlayerKeyAction.none,
        );
        expect(
          of(LogicalKeyboardKey.arrowUp, tv: tv, layer: PlayerKeyLayer.chrome),
          PlayerKeyAction.none,
        );
        expect(
          of(
            LogicalKeyboardKey.arrowDown,
            tv: tv,
            layer: PlayerKeyLayer.chrome,
          ),
          PlayerKeyAction.none,
        );
      }
    });

    test('菜单键在 TV 语义下打开聚合面板', () {
      expect(
        of(LogicalKeyboardKey.contextMenu, layer: PlayerKeyLayer.chrome),
        PlayerKeyAction.openMenu,
      );
    });

    test('其余按键继续按根焦点处理', () {
      expect(
        of(LogicalKeyboardKey.space, layer: PlayerKeyLayer.chrome),
        PlayerKeyAction.togglePlay,
      );
      expect(
        of(LogicalKeyboardKey.escape, layer: PlayerKeyLayer.chrome),
        PlayerKeyAction.back,
      );
      expect(
        of(LogicalKeyboardKey.keyF, layer: PlayerKeyLayer.chrome),
        PlayerKeyAction.toggleFullscreen,
      );
      expect(
        of(LogicalKeyboardKey.mediaTrackNext, layer: PlayerKeyLayer.chrome),
        PlayerKeyAction.nextEpisode,
      );
    });
  });

  group('面板层', () {
    test('返回键关闭最上层面板', () {
      for (final tv in const [true, false]) {
        expect(
          of(LogicalKeyboardKey.escape, tv: tv, layer: PlayerKeyLayer.panel),
          PlayerKeyAction.closePanel,
        );
        expect(
          of(LogicalKeyboardKey.goBack, tv: tv, layer: PlayerKeyLayer.panel),
          PlayerKeyAction.closePanel,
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
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.keyF,
        LogicalKeyboardKey.keyM,
        LogicalKeyboardKey.contextMenu,
        LogicalKeyboardKey.mediaPlayPause,
      ]) {
        expect(
          of(key, layer: PlayerKeyLayer.panel),
          PlayerKeyAction.none,
          reason: '$key 应交给面板',
        );
      }
    });
  });
}
