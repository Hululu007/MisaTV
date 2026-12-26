import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/services/update/update_service.dart';
import 'package:kniephos/ui/widgets/update_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.dir);
  final Directory dir;

  @override
  Future<String> getTemporaryPath() async => dir.path;
}

// 仅连接测试在本机创建的 HTTP 服务。
class _LocalHttp extends HttpOverrides {}

void main() {
  testWidgets(
    '电视下载后焦点落在安装按钮，授权返回重试一次',
    (tester) async {
      final paths = PathProviderPlatform.instance;
      final dir = Directory.systemTemp.createTempSync('misa-tv-update-');
      PathProviderPlatform.instance = _Paths(dir);
      addTearDown(() {
        PathProviderPlatform.instance = paths;
        dir.deleteSync(recursive: true);
      });
      const channel = MethodChannel('com.kniephos.kniephos/update_install');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return 'permission_required';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          request.response.contentLength = 3;
          request.response.add([1, 2, 3]);
          await request.response.close();
        });
        return server;
      }))!;
      addTearDown(() => server.close(force: true));
      const file = 'MisaTV-TV32-armeabi-v7a.apk';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: UpdateDialog(
              release: AppRelease(
                version: '2.0',
                tag: 'v2.0',
                notes: '测试',
                htmlUrl: '',
                assetName: file,
                assetSize: 3,
                downloadUrl: 'http://127.0.0.1:${server.port}/$file',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final download = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '下载'),
      );
      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          await (download.onPressed as Future<void> Function())();
        }, _LocalHttp()),
      );
      await tester.pumpAndSettle();
      expect(primaryFocus?.debugLabel, 'tv-install-update');
      expect(calls, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(
        calls.single.arguments['path'],
        endsWith('updates${Platform.pathSeparator}$file'),
      );
      for (var i = 0; i < 2; i++) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
      }
      expect(calls, hasLength(2));
      expect(calls.last.arguments['afterPermission'], isTrue);
      expect(find.textContaining('请允许 MisaTV'), findsOneWidget);
      expect(primaryFocus?.debugLabel, 'tv-install-update');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(calls, hasLength(3));
      expect(calls.last.arguments['compatibility'], isTrue);
      expect(calls.last.arguments['path'], calls.first.arguments['path']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(calls, hasLength(4));
      expect(calls.last.arguments['compatibility'], isTrue);
      expect(calls.last.arguments['afterPermission'], isTrue);
    },
    skip: !kMisaTv,
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
