import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/main.dart';
import 'package:remote_mobile/shell/android_glass.dart';
import 'package:remote_mobile/workbench/workbench.dart';

import 'widget_test.dart' show LoginFixture;

void main() {
  void portrait(WidgetTester tester) {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('Android glass panels keep the actual login and setup fields', (
    tester,
  ) async {
    portrait(tester);
    final account = LoginFixture();
    await tester.pumpWidget(RemoteMobile(account: account));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('android-auth-tabs')), findsOneWidget);
    expect(
      find.byKey(const Key('android-glass-tab-indicator')),
      findsOneWidget,
    );
    expect(find.byType(AndroidGlassSurface), findsNothing);
    await tester.tap(find.text('注册'));
    await tester.pumpAndSettle();
    expect(find.text('邀请码（如服务端要求）'), findsOneWidget);
    expect(find.widgetWithText(TextField, '邮箱'), findsOneWidget);
    expect(find.widgetWithText(TextField, '密码'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Android tabs, filters and the original remote action work', (
    tester,
  ) async {
    portrait(tester);
    final account = LoginFixture();
    await account.login(
      endpoint: 'https://test.invalid',
      user: 'android-fixture@example.test',
      password: 'fixture',
      deviceName: '我的 Android',
    );
    addTearDown(() => account.api?.close());
    await tester.pumpWidget(RemoteMobile(account: account));
    await tester.pumpAndSettle();
    final nav = find.byKey(const Key('android-glass-navigation'));
    expect(nav, findsOneWidget);
    expect(find.byType(AndroidGlassSurface), findsNothing);
    expect(
      find.descendant(
        of: nav,
        matching: find.byKey(const Key('android-glass-tab-indicator')),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('android-device-filter')), findsOneWidget);
    expect(find.text('剪辑工作站'), findsOneWidget);
    final online = find.descendant(
      of: find.byKey(const Key('android-device-filter')),
      matching: find.text('在线'),
    );
    await tester.tap(online);
    await tester.pumpAndSettle();
    await tester.tap(find.text('远程控制'));
    await tester.pumpAndSettle();
    expect(account.invited, '剪辑工作站');
    final compactRow = find.byKey(
      const ValueKey('android-device-row-00000000-0000-4000-8000-000000000002'),
    );
    expect(tester.getSize(compactRow).height, lessThanOrEqualTo(70));
    final control = find.byKey(
      const ValueKey(
        'android-device-primary-00000000-0000-4000-8000-000000000002',
      ),
    );
    expect(tester.getSize(control).height, greaterThanOrEqualTo(48));
    expect(tester.getSize(control).width, greaterThanOrEqualTo(48));
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('请求文件传输'), findsOneWidget);
    expect(find.text('请求共享剪贴板'), findsOneWidget);
    await tester.tap(find.text('终端'));
    await tester.pumpAndSettle();
    expect(account.terminalPeer, '剪辑工作站');
    await tester.tap(find.descendant(of: nav, matching: find.text('协助')));
    await tester.pumpAndSettle();
    expect(find.text('生成协助码'), findsOneWidget);
    await tester.tap(find.descendant(of: nav, matching: find.text('我的')));
    await tester.pumpAndSettle();
    expect(find.text('我的 Android'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS native login is unchanged by the Android theme', (
    tester,
  ) async {
    portrait(tester);
    await tester.pumpWidget(RemoteMobile(account: LoginFixture()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('android-auth-tabs')), findsNothing);
    expect(find.byType(SegmentedButton<bool>), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Android glass does not intercept the remote touch surface', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 450);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final clicks = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        home: StreamWorkbench(
          deviceName: '工位',
          session: const WorkbenchSession(
            ready: true,
            width: 1920,
            height: 1080,
            capabilities: {'input'},
          ),
          onInput: (type, payload) async {
            if (type == 'input.button') clicks.add(payload['down'] as bool);
          },
          video: const ColoredBox(color: Colors.black),
        ),
      ),
    );
    final status = find.byKey(const Key('mobile-passive-status'));
    expect(
      find.descendant(of: status, matching: find.byType(AndroidGlassSurface)),
      findsOneWidget,
    );
    await tester.tapAt(tester.getCenter(status));
    await tester.pump();
    expect(clicks, [true, false]);
    final launcher = find.byKey(const Key('mobile-floating-launcher'));
    final initial = tester.getCenter(launcher);
    await tester.drag(launcher, const Offset(-150, 60));
    await tester.pump();
    expect(tester.getCenter(launcher).dx, lessThan(initial.dx));
    expect(clicks, [true, false]);
    await tester.tap(find.byKey(const Key('mobile-open-controls')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('mobile-status-toggle')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
