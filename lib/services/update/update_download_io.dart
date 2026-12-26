import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/app_variant.dart';
import '../../core/logging/app_log.dart';
import '../../core/net/github_proxy.dart';
import 'update_service.dart';

class UpdateDownloadCancelled implements Exception {
  const UpdateDownloadCancelled();
  @override
  String toString() => '已取消下载';
}

/// 安卓尚未允许本应用安装未知来源应用；原生侧已打开系统设置。
class UpdateInstallPermissionRequired implements Exception {
  const UpdateInstallPermissionRequired();
  @override
  String toString() => '请允许 MisaTV 安装未知应用，然后返回重试';
}

/// 应用内更新下载：支持断点续传、大小与 SHA-256 校验。
class UpdateDownloader {
  static const _installChannel = MethodChannel(
    'com.kniephos.kniephos/update_install',
  );
  static Future<String> download(
    AppRelease release, {
    required void Function(int received, int total) onProgress,
    bool Function()? isCancelled,
  }) async {
    final raw = release.downloadUrl.trim();
    if (raw.isEmpty) throw StateError('该版本没有可直下的安装包');
    final dir = await _downloadDir();
    final name = _safeName(release.assetName, release.version);
    final target = File(p.join(dir.path, name));
    return downloadTo(
      release,
      target,
      ghProxyCandidates(raw),
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  @visibleForTesting
  static Future<String> downloadTo(
    AppRelease release,
    File target,
    List<String> urls, {
    required void Function(int received, int total) onProgress,
    bool Function()? isCancelled,
  }) async {
    final part = File('${target.path}.part');
    // 电视切到系统授权页时进程可能被回收，重新进入后可复用已校验的同版 APK。
    if (kMisaTv &&
        release.assetDigest.toLowerCase().startsWith('sha256:') &&
        await target.exists() &&
        await _validFile(target, release)) {
      final size = await target.length();
      onProgress(size, size);
      return target.path;
    }

    for (final url in urls) {
      if (isCancelled?.call() ?? false) throw const UpdateDownloadCancelled();
      try {
        var existing = await part.exists() ? await part.length() : 0;
        if (release.assetSize > 0 && existing >= release.assetSize) {
          await part.delete();
          existing = 0;
        }
        // 部分镜像拒绝 Range 或返回错误的分段。清掉坏断点，同线路从头重试一次。
        if (!await _transfer(url, part, existing, onProgress, isCancelled)) {
          await part.delete();
          await _transfer(url, part, 0, onProgress, isCancelled);
        }
        if (!await _validFile(part, release)) {
          await part.delete();
          throw StateError('安装包大小或 SHA-256 校验失败，请重试');
        }
        if (isCancelled?.call() ?? false) throw const UpdateDownloadCancelled();
        if (await target.exists()) await target.delete();
        await part.rename(target.path);
        AppLog.i('update', '更新包已下载：${target.path}');
        return target.path;
      } on UpdateDownloadCancelled {
        rethrow;
      } on FileSystemException {
        rethrow;
      } catch (e) {
        if (url == urls.last) rethrow;
        AppLog.w('update', '加速线路下载失败，切换直连（${e.runtimeType}）');
      }
    }
    throw StateError('该版本没有可直下的安装包');
  }

  static Future<bool> _validFile(File file, AppRelease release) async {
    final size = await file.length();
    if (size == 0 || (release.assetSize > 0 && size != release.assetSize)) {
      return false;
    }
    final digest = release.assetDigest.trim().toLowerCase();
    if (!digest.startsWith('sha256:')) return true;
    final actual = await sha256.bind(file.openRead()).first;
    return actual.toString() == digest.substring(7).trim();
  }

  static Future<bool> _transfer(
    String url,
    File part,
    int existing,
    void Function(int received, int total) onProgress,
    bool Function()? isCancelled,
  ) async {
    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers
        ..set(HttpHeaders.userAgentHeader, 'MisaTV-updater')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (existing > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (existing > 0 && response.statusCode == 416) return false;
      if (response.statusCode == 206) {
        final range =
            response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        if (!range.startsWith('bytes $existing-')) {
          if (existing > 0) return false;
          throw const HttpException('更新包分段起点错误');
        }
      } else if (response.statusCode != 200) {
        throw HttpException('下载失败 HTTP ${response.statusCode}');
      }
      final append = response.statusCode == 206 && existing > 0;
      final total =
          (response.contentLength >= 0 ? response.contentLength : 0) +
          (append ? existing : 0);
      final sink = part.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      var received = append ? existing : 0;
      try {
        onProgress(received, total);
        await sink.addStream(
          response.timeout(const Duration(seconds: 30)).map((chunk) {
            if (isCancelled?.call() ?? false) {
              throw const UpdateDownloadCancelled();
            }
            received += chunk.length;
            onProgress(received, total);
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      return true;
    } finally {
      client.close(force: true);
    }
  }

  /// 下载完成后的主操作：安卓调起系统安装器，桌面端打开发布包所在目录。
  static String get openDownloadedLabel =>
      defaultTargetPlatform == TargetPlatform.android ? '安装更新' : '打开文件夹';

  static Future<void> openDownloaded(
    String path, {
    bool afterPermission = false,
    bool compatibility = false,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      await revealDownload(path);
      return;
    }
    if (!path.toLowerCase().endsWith('.apk')) {
      throw StateError('下载文件不是安卓安装包（APK）');
    }
    try {
      final status = await _installChannel.invokeMethod<String>('installApk', {
        'path': path,
        if (afterPermission) 'afterPermission': true,
        if (compatibility) 'compatibility': true,
      });
      if (status == 'permission_required') {
        throw const UpdateInstallPermissionRequired();
      }
      if (kMisaTv && status != 'opened') {
        throw StateError('电视没有启动安装器，请检查安装权限后重试');
      }
    } on PlatformException catch (e) {
      throw StateError(e.message ?? '无法打开安卓安装器');
    }
  }

  static Future<void> revealDownload(String path) async {
    try {
      if (Platform.isWindows) {
        await Process.run('explorer', ['/select,', path]);
      } else if (Platform.isMacOS) {
        await Process.run('open', ['-R', path]);
      } else {
        await Process.run('xdg-open', [p.dirname(path)]);
      }
    } catch (e) {
      AppLog.w('update', '打开下载目录失败：$e');
    }
  }

  static Future<Directory> _downloadDir() async {
    if (kMisaTv && defaultTargetPlatform == TargetPlatform.android) {
      // 有些电视的下载目录只读，或位于 FileProvider 无法共享的外接盘。
      final dir = Directory(
        p.join((await getTemporaryDirectory()).path, 'updates'),
      );
      return dir.create(recursive: true);
    }
    try {
      final dir = await getDownloadsDirectory();
      if (dir != null) return dir;
    } catch (_) {
      // 某些平台没有下载目录，回落到临时目录。
    }
    return Directory.systemTemp;
  }

  static String _safeName(String assetName, String version) {
    final raw = assetName.trim().isEmpty
        ? 'MisaTV-$version.zip'
        : assetName.trim();
    return raw.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  }
}
