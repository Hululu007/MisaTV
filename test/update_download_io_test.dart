import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/services/update/update_download_io.dart';
import 'package:kniephos/services/update/update_service.dart';

class _LocalHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.kniephos.kniephos/update_install');

  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('安卓下载完成后调用原生安装器', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return 'opened';
        });

    expect(UpdateDownloader.openDownloadedLabel, '安装更新');
    await UpdateDownloader.openDownloaded(
      '/downloads/MisaTV-android-arm64.apk',
    );

    expect(calls, hasLength(1));
    expect(calls.single.method, 'installApk');
    expect(calls.single.arguments, {
      'path': '/downloads/MisaTV-android-arm64.apk',
    });
  });

  test('TV32 和 TV64 从授权页返回后重试同一文件，不再次跳转授权', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.arguments['afterPermission'] == true
              ? 'opened'
              : 'permission_required';
        });
    for (final name in ['TV32-armeabi-v7a', 'TV-arm64']) {
      final path = '/cache/updates/MisaTV-$name.apk';
      await expectLater(
        UpdateDownloader.openDownloaded(path),
        throwsA(isA<UpdateInstallPermissionRequired>()),
      );
      await UpdateDownloader.openDownloaded(path, afterPermission: true);
      expect(calls.last.arguments, {'path': path, 'afterPermission': true});
      await UpdateDownloader.openDownloaded(
        path,
        afterPermission: true,
        compatibility: true,
      );
      expect(calls.last.arguments, {
        'path': path,
        'afterPermission': true,
        'compatibility': true,
      });
    }
    expect(calls, hasLength(6));
  });

  test('拒绝把非 APK 文件交给安装器', () async {
    var called = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          called = true;
          return 'opened';
        });

    await expectLater(
      UpdateDownloader.openDownloaded('/downloads/MisaTV-windows-x64.zip'),
      throwsStateError,
    );
    expect(called, isFalse);
  });

  test('未知来源权限不足时返回明确提示', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => 'permission_required');

    await expectLater(
      UpdateDownloader.openDownloaded('/downloads/MisaTV-TV-arm64.apk'),
      throwsA(isA<UpdateInstallPermissionRequired>()),
    );
  });

  test('TV32 和 TV64 遇到无效断点、代理异常后切换直连，校验通过才替换', () async {
    final dir = await Directory.systemTemp.createTemp('misatv-update-http-');
    addTearDown(() => dir.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final root = 'http://127.0.0.1:${server.port}';
    final bytes = [1, 2, 3, 4, 5];
    final requests = <String>[];
    server.listen((request) async {
      final range = request.headers.value('range');
      final path = request.uri.path;
      requests.add('$path $range');
      if (path == '/resume' && range == 'bytes=2-') {
        request.response.statusCode = 206;
        request.response.headers.set('Content-Range', 'bytes 2-4/5');
        request.response.add(bytes.sublist(2));
      } else if (range != null) {
        request.response.statusCode = 416;
      } else if (path == '/bad') {
        request.response.add([1, 1, 1, 1, 1]);
      } else if (path == '/proxy') {
        request.response.statusCode = 503;
      } else {
        request.response.add(bytes);
      }
      await request.response.close();
    });
    final release = AppRelease(
      version: '1.7.3',
      tag: 'v1.7.3',
      notes: '',
      htmlUrl: '',
      assetSize: bytes.length,
      assetDigest: 'sha256:${sha256.convert(bytes)}',
    );
    await HttpOverrides.runWithHttpOverrides(() async {
      for (final abi in ['TV32-armeabi-v7a', 'TV-arm64']) {
        requests.clear();
        final target = File('${dir.path}/MisaTV-$abi.apk');
        await File('${target.path}.part').writeAsBytes([7, 8]);
        await UpdateDownloader.downloadTo(release, target, [
          '$root/proxy',
          '$root/direct',
        ], onProgress: (_, _) {});
        expect(requests, ['/proxy bytes=2-', '/proxy null', '/direct null']);
        expect(await target.readAsBytes(), bytes);
        if (kMisaTv) {
          requests.clear();
          await UpdateDownloader.downloadTo(release, target, [
            '$root/direct',
          ], onProgress: (_, _) {});
          expect(requests, isEmpty);
        }
        await target.writeAsBytes([42]);
        await expectLater(
          UpdateDownloader.downloadTo(release, target, [
            '$root/bad',
          ], onProgress: (_, _) {}),
          throwsStateError,
        );
        expect(await target.readAsBytes(), [42]);
        expect(await File('${target.path}.part').exists(), isFalse);
        requests.clear();
        await File('${target.path}.part').writeAsBytes(bytes.sublist(0, 2));
        await UpdateDownloader.downloadTo(release, target, [
          '$root/resume',
        ], onProgress: (_, _) {});
        expect(requests, ['/resume bytes=2-']);
        expect(await target.readAsBytes(), bytes);
      }
    }, _LocalHttp());
  });
}
