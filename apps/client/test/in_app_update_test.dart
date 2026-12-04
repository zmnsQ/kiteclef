import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/state/mac_update.dart';
import 'package:remote_desktop/state/update_checker.dart';
import 'package:remote_desktop/ui/update_dialog.dart';

const channel = MethodChannel('dev.remotedesktop/updater');
const url =
    'https://github.com/zmnsQ/kiteclef/releases/download/v9.0.0/Kiteclef-9.0.0-macos-universal.dmg';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  for (final platform in ['macos_x64', 'macos_arm64']) {
    test(
      'Universal DMG preferred or found under legacy key on $platform',
      () async {
        for (final downloads in [
          {'macos_arm64': url},
          {
            'macos_arm64': 'https://dl.test/old-arm64.dmg',
            'macos_universal': url,
          },
        ]) {
          final checker = UpdateChecker(
            platform: platform,
            read: (_) async => {
              'latest_release': {'version': '9.0.0', 'downloads': downloads},
            },
          );
          expect(
            (await checker.check('https://test/v1')).release!.download
                .toString(),
            url,
          );
        }
        final checker = UpdateChecker(
          platform: platform,
          read: (uri) async => uri != githubLatest
              ? {}
              : {
                  'tag_name': 'v9.0.0',
                  'assets': [
                    {
                      'name': 'Kiteclef-9.0.0-macos-arm64.dmg',
                      'browser_download_url': 'https://dl.test/arm64.dmg',
                    },
                    {
                      'name': 'Kiteclef-9.0.0-macos-universal.dmg',
                      'browser_download_url': url,
                    },
                  ],
                },
        );
        expect(
          (await checker.check('https://test/v1')).release!.download.toString(),
          url,
        );
      },
    );
  }

  for (final version in [desktopVersion, 'v9.0.0']) {
    testWidgets('Launch checks silently before login ($version)', (t) async {
      t.view.physicalSize = const Size(1100, 760);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final calls = <MethodCall>[];
      final download = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'prepare') return download.future;
        return null;
      });
      var checks = 0;
      final checker = UpdateChecker(
        platform: 'macos_x64',
        read: (_) async {
          checks++;
          return {
            'latest_release': {
              'version': version,
              'downloads': {'macos_arm64': url},
            },
          };
        },
      );
      final desk = DeskController(initial: NodeConfig());
      await t.pumpWidget(
        DeskApp(
          controller: desk,
          autoCheckUpdates: true,
          updateChecker: checker,
        ),
      );
      await t.pumpAndSettle();
      expect(checks, 1);
      expect(desk.signedIn, isFalse);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已是最新版本'), findsNothing);
      expect(calls, isEmpty);
      if (version != desktopVersion) {
        await t.tap(find.text('可更新至 $version'));
        await t.pumpAndSettle();
        await t.tap(find.text('下载更新'));
        await t.pump();
        expect(calls.single.method, 'prepare');
        expect(calls.single.arguments, {'url': url, 'version': '9.0.0'});
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(
            const MethodCall('progress', {'received': 5, 'total': 10}),
          ),
          (_) {},
        );
        await t.pump();
        expect(find.text('已下载 50%'), findsOneWidget);
        await t.tap(find.text('后台下载'));
        await t.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        download.complete(true);
        await t.pumpAndSettle();
        await t.tap(find.text('更新已就绪 · $version'));
        await t.pumpAndSettle();
        await t.tap(find.text('重启并更新'));
        await t.pump();
        expect(calls.map((e) => e.method), ['prepare', 'install']);
        expect(calls.last.arguments, {'version': '9.0.0'});
      } else {
        expect(find.textContaining('可更新至'), findsNothing);
      }
      await t.pumpWidget(const SizedBox.shrink());
      desk.dispose();
    });
  }

  testWidgets(
    'Verification failure allows retry; active session holds restart',
    (t) async {
      final mac = MacUpdate();
      final active = ValueNotifier(true);
      var attempts = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'prepare' && attempts++ == 0) {
          throw PlatformException(code: 'verify', message: '签名验证失败');
        }
        return true;
      });
      await t.pumpWidget(
        MaterialApp(
          home: UpdateDialog(
            currentVersion: desktopVersion,
            release: DesktopRelease('v9.0.0', '', null, Uri.parse(url), null),
            mac: mac,
            sessions: active,
            hasSession: () => active.value,
            openLink: (_) async {},
          ),
        ),
      );
      await t.tap(find.text('下载更新'));
      await t.pumpAndSettle();
      expect(find.text('签名验证失败'), findsOneWidget);
      expect(find.text('重启并更新'), findsNothing);
      await t.tap(find.text('下载更新'));
      await t.pumpAndSettle();
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '重启并更新'))
            .onPressed,
        isNull,
      );
      active.value = false;
      await t.pump();
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '重启并更新'))
            .onPressed,
        isNotNull,
      );
      await t.pumpWidget(const SizedBox.shrink());
      mac.dispose();
      active.dispose();
    },
  );
}
