import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/main.dart';
import 'package:remote_mobile/core/native/native_bridge.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/shell/account.dart';
import 'package:remote_mobile/shell/android_glass.dart';
import 'package:remote_mobile/shell/devices.dart';

class LoginFixture extends Account {
  @override
  Future<void> restore() async {}
  @override
  Future<Json> registrationInstance(String endpoint) async => {
    'registration_mode': 'open',
  };
  @override
  Future<void> login({
    required String endpoint,
    required String user,
    required String password,
    required String deviceName,
    bool register = false,
    String? inviteCode,
    String? emailCode,
  }) async {
    email = user;
    server = endpoint;
    name = deviceName;
    api = MobileClient(Uri.parse(server));
    identity = await DeviceIdentity.restore({
      'id': '00000000-0000-4000-8000-000000000001',
      'key_version': 1,
      'seed': 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8',
    });
    online = true;
    devices = [
      {
        'device_id': '00000000-0000-4000-8000-000000000002',
        'display_name': '剪辑工作站',
        'platform': 'macos',
        'presence': 'online',
        'revoked': false,
      },
    ];
    notifyListeners();
  }

  String? invited, terminalPeer;
  @override
  Future<void> inviteTerminal(Json peer) async {
    terminalPeer = peer['display_name'];
  }

  @override
  Future<void> invite(Json peer, {Json? grant}) async {
    invited = peer['display_name'];
  }

  @override
  Future<void> issue() async {
    code = {
      'code': '01234567',
      'expires_at': DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 5))
          .toIso8601String(),
    };
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const buildServer = String.fromEnvironment('CONTROL_URL');
  final initialServer = buildServer.trim().isEmpty
      ? 'https://remote.zmns.tech/v1'
      : buildServer.trim();

  testWidgets(
    'device requests distinguish online phones, desktops and unknown targets',
    (tester) async {
      final a = LoginFixture();
      await a.login(
        endpoint: 'https://test.invalid',
        user: 'me',
        password: 'x',
        deviceName: 'Phone',
      );
      addTearDown(() => a.api?.close());
      final device = a.devices.single;
      Future<void> show(String platform, String presence) async {
        device['platform'] = platform;
        device['presence'] = presence;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DevicesPage(
                account: a,
                assist: () {},
                openTerminal: (_) async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show('android', 'online');
      expect(find.text('观看屏幕'), findsOneWidget);
      expect(find.text('远程控制'), findsNothing);
      expect(find.text('终端'), findsNothing);
      final moreActions = find.byTooltip(
        androidGlassEnabled ? '更多操作' : '更多共享方式',
      );
      await tester.tap(moreActions);
      await tester.pumpAndSettle();
      expect(find.text('请求文件传输'), findsOneWidget);
      expect(find.text('请求共享剪贴板'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await show('ios', 'offline');
      expect(find.text('唤醒设备'), findsNothing);
      expect(moreActions, findsNothing);
      await show('unknown', 'online');
      expect(find.text('远程控制'), findsNothing);
      expect(moreActions, findsNothing);
      await show('windows', 'online');
      expect(find.text('远程控制'), findsOneWidget);
      if (androidGlassEnabled) {
        await tester.tap(moreActions);
        await tester.pumpAndSettle();
      }
      expect(find.text('终端'), findsOneWidget);
    },
  );

  testWidgets(
    'connection settings apply button clears Android system navigation',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(bottom: 48);
      tester.view.viewPadding = const FakeViewPadding(bottom: 48);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(RemoteMobile(account: LoginFixture()));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('连接设置'));
      await tester.pumpAndSettle();
      final apply = find.widgetWithText(FilledButton, '使用此设置');
      expect(tester.getBottomRight(apply).dy, lessThanOrEqualTo(844 - 48));
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(apply, findsNothing);
    },
  );

  testWidgets(
    'securely saved custom endpoint takes precedence after a restart',
    (tester) async {
      const custom = 'https://private.example.test/office/v1';
      final store = <String, String>{};
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(NativeBridge.channel, (call) async {
        final key = call.arguments['key'] as String;
        switch (call.method) {
          case 'writeSecret':
            store[key] = call.arguments['value'] as String;
            return null;
          case 'readSecret':
            return store[key];
          default:
            throw UnsupportedError(call.method);
        }
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(NativeBridge.channel, null),
      );

      final first = Account();
      await first.restore();
      expect(first.server, initialServer);
      await first.remember(
        'mobile.last',
        jsonEncode({
          'ns': 'fixture',
          'server': custom,
          'email': 'demo@example.test',
          'name': '测试手机',
        }),
      );
      final restored = Account();
      await tester.pumpWidget(RemoteMobile(account: restored));
      await tester.pumpAndSettle();
      expect(restored.server, custom);
      expect(restored.identity, isNull);
      await tester.tap(find.byTooltip('连接设置'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, '控制服务地址'))
            .controller!
            .text,
        custom,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'login, service configuration, three destinations, direct connection and temporary code',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            NativeBridge.channel,
            (call) async => switch (call.method) {
              'peripherals' => <Object>[],
              _ => null,
            },
          );
      final a = LoginFixture();
      await tester.pumpWidget(RemoteMobile(account: a));
      await tester.pumpAndSettle();
      expect(find.text('主控端'), findsNothing);
      expect(find.text('被控端'), findsNothing);
      expect(a.server, initialServer);
      await tester.tap(
        find.widgetWithText(TextButton, Uri.parse(initialServer).host),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, '控制服务地址'))
            .controller!
            .text,
        initialServer,
      );
      await tester.enterText(
        find.widgetWithText(TextField, '控制服务地址'),
        'https://test.invalid',
      );
      await tester.tap(find.text('使用此设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('注册'));
      await tester.pumpAndSettle();
      expect(find.text('邀请码（如服务端要求）'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, '邮箱'),
        'demo@example.test',
      );
      await tester.enterText(
        find.widgetWithText(TextField, '密码'),
        'fixture-password',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(a.server, 'https://test.invalid');
      expect(find.text('剪辑工作站'), findsOneWidget);
      if (androidGlassEnabled) {
        expect(
          find.byKey(const Key('android-glass-navigation')),
          findsOneWidget,
        );
      } else {
        expect(find.byType(NavigationDestination), findsNWidgets(3));
      }
      await tester.tap(find.text('远程控制'));
      await tester.pumpAndSettle();
      expect(a.invited, '剪辑工作站');
      if (androidGlassEnabled) {
        await tester.tap(find.byTooltip('更多操作'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('终端'));
      await tester.pumpAndSettle();
      expect(a.terminalPeer, '剪辑工作站');
      await tester.tap(find.text('协助').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('生成协助码'));
      await tester.pumpAndSettle();
      expect(find.text('0123  4567'), findsOneWidget);
      expect(find.text('传输'), findsNothing);
      expect(find.text('外设'), findsNothing);
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle();
      expect(find.text('接收连接'), findsOneWidget);
      expect(find.text('操控练习与键位编辑'), findsNothing);
      expect(find.textContaining('00000000-'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      a.api?.close();
    },
  );
}
