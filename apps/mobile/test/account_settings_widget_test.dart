import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/core/native/native_bridge.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/main.dart';
import 'package:remote_mobile/shell/account.dart';

class _SettingsAccount extends Account {
  final trusted = <Json>[
    {
      'id': newId(),
      'name': '剪辑室手机',
      'current': true,
      'last_used_at': '2026-12-01T12:00:00Z',
      'expires_at': '2026-12-31T12:00:00Z',
    },
  ];
  int resumed = 0;
  bool? forgotten;
  @override
  Future<void> restore() async {
    name = '剪辑室手机';
    email = 'demo@example.test';
    api = MobileClient(Uri.parse(server));
    identity = await DeviceIdentity.restore({
      'id': '00000000-0000-4000-8000-000000000001',
      'key_version': 1,
      'seed': 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8',
    });
    online = true;
  }

  @override
  Future<void> resume() async => resumed++;
  @override
  Future<List<Json>> trustedLoginDevices() async => List.of(trusted);
  @override
  Future<void> revokeTrustedLoginDevice(Json device) async =>
      trusted.remove(device);
  @override
  Future<void> logout({bool forgetDevice = false}) async {
    forgotten = forgetDevice;
    api?.close();
    api = null;
    identity = null;
    notifyListeners();
  }
}

void main() {
  testWidgets(
    'foreground hook, update checks, trusted device removal and optional forget on logout',
    (tester) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        NativeBridge.channel,
        (call) async => call.method == 'peripherals' ? <Object>[] : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          NativeBridge.channel,
          null,
        ),
      );
      final account = _SettingsAccount(), checks = <(String, bool)>[];
      await tester.pumpWidget(
        RemoteMobile(
          account: account,
          startupUpdate: (context, server, {required manual}) async {
            checks.add((server, manual));
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(checks, [(account.server, false)]);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(account.resumed, 1);
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('检查更新'));
      await tester.tap(find.text('检查更新'));
      expect(checks.last, (account.server, true));
      await tester.tap(find.text('已信任的登录设备'));
      await tester.pumpAndSettle();
      expect(find.text('剪辑室手机 · 本机'), findsOneWidget);
      await tester.tap(find.text('移除'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(account.trusted, hasLength(1));
      await tester.tap(find.text('移除'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移除设备'));
      await tester.pumpAndSettle();
      expect(find.text('暂无已信任的设备'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('退出账号'));
      await tester.tap(find.text('退出账号'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        false,
      );
      await tester.tap(find.text('同时忘掉此设备'));
      await tester.tap(find.widgetWithText(FilledButton, '退出'));
      await tester.pumpAndSettle();
      expect(account.forgotten, true);
      expect(find.text('已信任的登录设备'), findsNothing);
    },
  );
}
