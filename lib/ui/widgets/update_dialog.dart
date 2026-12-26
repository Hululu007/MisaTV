import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/app_version.dart';
import '../../core/app_variant.dart';
import '../../core/errors/app_error.dart';
import '../../core/logging/app_log.dart';
import '../../services/update/update_download.dart';
import '../../services/update/update_service.dart';

/// 弹出「发现新版本」对话框：看更新内容，然后下载 / 走网盘 / 稍后提醒。
Future<void> showUpdateDialog(BuildContext context, AppRelease release) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => UpdateDialog(release: release),
  );
}

class UpdateDialog extends StatefulWidget {
  const UpdateDialog({super.key, required this.release});

  final AppRelease release;

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog>
    with WidgetsBindingObserver {
  final _installFocus = FocusNode(debugLabel: 'tv-install-update');
  bool _waitingForPermission = false;
  bool _compatibility = false;

  @override
  void initState() {
    super.initState();
    if (kMisaTv) WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    if (kMisaTv) WidgetsBinding.instance.removeObserver(this);
    _installFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _waitingForPermission &&
        ModalRoute.of(context)?.isCurrent == true) {
      _waitingForPermission = false;
      _openDownloaded(afterPermission: true, compatibility: _compatibility);
    }
  }

  void _focusInstall() {
    if (!kMisaTv) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          ModalRoute.of(context)?.isCurrent == true &&
          _savedPath != null) {
        _installFocus.requestFocus();
      }
    });
  }

  bool _downloading = false;
  bool _opening = false;
  bool _cancelRequested = false;
  int _received = 0;
  int _total = 0;
  String? _error;
  String? _savedPath;

  AppRelease get _release => widget.release;
  bool get _canDownload => _release.downloadUrl.trim().isNotEmpty;

  Future<void> _open(String url) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final ok = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
      if (!ok) throw '系统没有可用的浏览器';
    } catch (e) {
      AppLog.w('update', '打开下载地址失败：$e');
      messenger?.showSnackBar(SnackBar(content: Text('打不开链接：$e')));
    }
  }

  Future<void> _startDownload() async {
    if (_downloading) return;
    // Web 版没有文件系统，也没有可执行的应用内替换流程，直接打开发布页。
    if (!_canDownload || kIsWeb) {
      await _open(_release.openUrl);
      return;
    }
    setState(() {
      _downloading = true;
      _cancelRequested = false;
      _received = 0;
      _total = _release.assetSize;
      _error = null;
      _savedPath = null;
    });
    try {
      final path = await UpdateDownloader.download(
        _release,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            if (total > 0) _total = total;
          });
        },
        isCancelled: () => _cancelRequested,
      );
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _savedPath = path;
      });
      _focusInstall();
    } on UpdateDownloadCancelled {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _cancelRequested = false;
      });
    } catch (e) {
      AppLog.w('update', '下载更新包失败：$e');
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _openDownloaded({
    bool afterPermission = false,
    bool compatibility = false,
  }) async {
    final path = _savedPath;
    if (path == null || _opening) return;
    setState(() {
      _opening = true;
      _waitingForPermission = false;
      _compatibility = compatibility;
      _error = null;
    });
    try {
      await UpdateDownloader.openDownloaded(
        path,
        afterPermission: afterPermission,
        compatibility: compatibility,
      );
    } catch (e) {
      _waitingForPermission =
          kMisaTv && !afterPermission && e is UpdateInstallPermissionRequired;
      AppLog.w('update', '打开更新包失败：$e');
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) {
        setState(() => _opening = false);
        _focusInstall();
      }
    }
  }

  static String _formatBytes(int value) {
    if (value <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var size = value.toDouble();
    var unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
      size /= 1024;
      unit++;
    }
    return '${size.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
  }

  Widget _progress(ThemeData theme) {
    final ratio = _total > 0 ? (_received / _total).clamp(0.0, 1.0) : null;
    final percent = ratio == null
        ? ''
        : ' · ${(ratio * 100).toStringAsFixed(0)}%';
    final size = _total > 0
        ? '${_formatBytes(_received)} / ${_formatBytes(_total)}$percent'
        : '已下载 ${_formatBytes(_received)}';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          LinearProgressIndicator(value: ratio),
          const SizedBox(height: 6),
          Text(
            size,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isAndroid =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    final notes = _release.notes.isEmpty ? '本次发布没有填写更新说明。' : _release.notes;
    final savedPath = _savedPath;
    return AlertDialog(
      scrollable: kMisaTv,
      title: Row(
        children: [
          Icon(
            Icons.system_update_alt_rounded,
            size: 20,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Flexible(child: Text('发现新版本 v${_release.version}')),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '当前版本 v$kAppVersion  ·  最新 v${_release.version}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
              ),
            ),
            const SizedBox(height: 10),
            const Divider(height: 1),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: SingleChildScrollView(
                child: SelectableText(
                  notes,
                  style: theme.textTheme.bodySmall?.copyWith(height: 1.6),
                ),
              ),
            ),
            if (_downloading) _progress(theme),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  kMisaTv && savedPath != null
                      ? _error!
                      : '${savedPath == null ? '下载失败' : '打开更新包失败'}：${describeAppError(_error).message}\n'
                            '可重试，或用「网盘下载」手动获取。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                    height: 1.5,
                  ),
                ),
              ),
            if (savedPath != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Row(
                  children: [
                    Icon(
                      Icons.check_circle_rounded,
                      size: 16,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: SelectableText(
                        kMisaTv
                            ? '下载完成，请选择「安装更新」。没有弹出确认或提示解析失败时，请选「兼容安装」。'
                            : '已下载到 $savedPath',
                        style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
      actions: [
        if (_downloading)
          TextButton(
            onPressed: () => setState(() => _cancelRequested = true),
            child: const Text('取消下载'),
          )
        else
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('稍后提醒'),
          ),
        if (!_downloading && savedPath == null)
          TextButton.icon(
            onPressed: () => _open(kUpdateNetdiskUrl),
            icon: const Icon(Icons.cloud_outlined, size: 18),
            label: const Text('网盘下载'),
          ),
        if (kMisaTv && isAndroid && savedPath != null)
          TextButton(
            onPressed: _opening
                ? null
                : () => _openDownloaded(compatibility: true),
            child: const Text('兼容安装'),
          ),
        if (savedPath != null)
          FilledButton.icon(
            focusNode: kMisaTv ? _installFocus : null,
            onPressed: _opening ? null : _openDownloaded,
            icon: Icon(
              isAndroid
                  ? Icons.install_mobile_rounded
                  : Icons.folder_open_rounded,
              size: 18,
            ),
            label: Text(
              _opening ? '正在打开…' : UpdateDownloader.openDownloadedLabel,
            ),
          )
        else if (_downloading)
          const FilledButton(onPressed: null, child: Text('下载中…'))
        else
          FilledButton.icon(
            autofocus: kMisaTv,
            onPressed: _startDownload,
            icon: const Icon(Icons.download_rounded, size: 18),
            label: Text(
              !_canDownload ? '打开发布页' : (_error == null ? '下载' : '重试下载'),
            ),
          ),
      ],
    );
  }
}
