import 'package:material_ui/material_ui.dart';

import '../../core/app_variant.dart';

/// 播放器按键提示：点播 / 直播共用，按 H 或 F1 打开。
///
/// [tv] 为真时列出遥控器键位（OK / 菜单 / 返回 / 媒体键 / 音量键），
/// 否则保持桌面键盘的快捷键文案。
Future<void> showPlayerKeyHelp(
  BuildContext context, {
  required bool live,
  bool tv = false,
}) {
  final entries = live
      ? (tv
            ? const <(String, String)>[
                ('OK', '呼出频道面板（选台）'),
                ('菜单键', '聚合面板（频道 / 线路 / 音量 / 静音 / 按键提示）'),
                ('↑ / ↓', '上一台 / 下一台'),
                ('← / →', '音量'),
                ('返回键', '逐层关闭面板，再退出'),
                ('数字键', '输入频道号换台'),
                ('媒体键', '播放 / 暂停 / 停止'),
                ('音量键', '系统音量 / 静音'),
                ('H / F1', '按键提示'),
              ]
            : const <(String, String)>[
                ('↑ / ↓', '音量'),
                ('M', '静音'),
                ('数字键', '输入频道号换台'),
                ('Enter', '全屏切换'),
                ('Esc', '退出全屏 / 返回'),
                ('H / F1', '按键提示'),
              ])
      : tv
      ? const <(String, String)>[
          ('OK', '播放 / 暂停并唤出控制栏'),
          ('菜单键', '聚合面板（选集 / 线路 / 比例 / 音轨 / 字幕 / 弹幕 / 倍速 / 跳过 / 设置）'),
          (
            '方向键',
            kMisaTv
                ? '上下进入进度条，向下选弹幕等工具，左右快进快退或切换按钮'
                : '控制栏内移动焦点；进度条上左右 = ±10 秒',
          ),
          ('返回键', '逐层关闭面板，再退出'),
          ('媒体键', '播放 / 暂停 / 上一集 / 下一集 / 快进 / 快退'),
          ('音量键', '系统音量 / 静音'),
          ('空格', '播放 / 暂停'),
          ('F', '全屏切换'),
          ('H / F1', '按键提示'),
        ]
      : const <(String, String)>[
          ('空格', '播放 / 暂停'),
          ('← / →', '快退 / 快进 10 秒'),
          ('↑ / ↓', '音量'),
          ('M', '静音'),
          ('F / Enter', '全屏切换'),
          ('Esc', '退出全屏 / 返回'),
          ('H / F1', '按键提示'),
        ];
  return showDialog<void>(
    context: context,
    builder: (context) {
      final theme = Theme.of(context);
      return AlertDialog(
        title: Text(live ? '直播播放器按键' : '播放器按键'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final entry in entries)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 110,
                          child: Text(
                            entry.$1,
                            style: theme.textTheme.labelLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ),
                        Expanded(child: Text(entry.$2)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      );
    },
  );
}
