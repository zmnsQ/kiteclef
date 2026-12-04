import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/assistance_state.dart';

import 'widget_test.dart' show FakeNode;

Future<void> tapKey(WidgetTester t, String key) async {
  final target = find.byKey(Key(key));
  await t.ensureVisible(target);
  await t.tap(target);
  await t.pumpAndSettle();
}

Future<void> finishIdentityChange(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(Duration.zero));
  await t.pumpAndSettle();
}

void main() {
  for (final size in [const Size(1130, 760), const Size(720, 565)]) {
    testWidgets(
      'Guest workspace ${size.width}: inbound code, account dialog, cancel and approval',
      (t) async {
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetDevicePixelRatio);
        addTearDown(t.view.resetPhysicalSize);
        final guest = FakeNode(), account = FakeNode();
        final d = DeskController(
          initial: NodeConfig(
            bidirectional: true,
            name: '本机工作站',
            email: 'viewer@example.test',
            password: 'examplepassword123',
            source: 'synthetic',
            inputBackend: 'echo',
          ),
          starter: (c) async => c.renderMedia
              ? account
              : c.bidirectional
              ? guest
              : FakeNode(),
        );
        await t.pumpWidget(DeskApp(controller: d));
        await t.pumpAndSettle();
        addTearDown(() async {
          await t.pumpWidget(const SizedBox.shrink());
          d.dispose();
          await t.pump();
        });
        expect(d.signedIn, isFalse);
        expect(d.authenticated, isTrue);
        expect(find.byKey(const Key('account-dialog')), findsNothing);
        await tapKey(t, 'sidebar-local-device');
        expect(find.text('访客在线 · 每次访问都需你允许'), findsOneWidget);
        await t.tap(find.widgetWithText(TextButton, '完成'));
        await t.pumpAndSettle();
        expect(guest.calls.single.$1, 'guest.start');
        expect(guest.calls.single.$2.keys, unorderedEquals(['name', 'server']));
        await tapKey(t, 'guest-connect');
        expect(find.byKey(const Key('account-dialog')), findsOneWidget);
        await tapKey(t, 'auth-server-settings');
        await t.pumpAndSettle();
        expect(find.byKey(const Key('server')), findsOneWidget);
        await t.tap(find.widgetWithText(TextButton, '取消').last);
        await t.pumpAndSettle();
        expect(find.byKey(const Key('account-dialog')), findsOneWidget);
        await tapKey(t, 'open-registration');
        expect(find.text('创建账号'), findsWidgets);
        await tapKey(t, 'select-login');
        await t.pumpAndSettle();
        await tapKey(t, 'account-cancel');
        expect(find.byKey(const Key('guest-connect')), findsOneWidget);
        expect(account.calls, isEmpty);

        await tapKey(t, 'open-assist');
        await t.tap(find.byTooltip('设置协助权限'));
        await t.pumpAndSettle();
        expect(
          find.widgetWithText(FilterChip, scopeNames['terminal']!),
          findsNothing,
        );
        expect(
          find.widgetWithText(FilterChip, scopeNames['file.read']!),
          findsNothing,
        );
        expect(
          find.widgetWithText(FilterChip, scopeNames['input']!),
          findsOneWidget,
        );
        await t.tap(find.text('取消'));
        await t.pumpAndSettle();
        await tapKey(t, 'assist-generate');
        expect(find.text('01234567'), findsOneWidget);
        expect(guest.calls.last.$2['scopes'], ['view', 'audio', 'input']);
        final input = find.byKey(const Key('assist-digits'));
        await t.ensureVisible(input);
        await t.enterText(input, '01234567');
        await tapKey(t, 'assist-submit');
        await tapKey(t, 'account-cancel');
        expect(t.widget<TextField>(input).controller!.text, '01234567');
        expect(guest.calls.where((e) => e.$1 == 'assist.redeem'), isEmpty);

        guest.stream.add(
          NodeEvent('session.invited', {
            'sid': 'visit',
            'peer_id': 'partner',
            'peer_name': '协助人员',
            'peer_key': 'B' * 43,
            'grant_id': 'invited',
            'role': 'host',
            'approval_policy': 'ask',
            'same_account': false,
            'scopes': ['view', 'input'],
            'expires_at': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 1))
                .toIso8601String(),
          }),
        );
        await t.pumpAndSettle();
        expect(find.text('远程访问请求'), findsOneWidget);
        expect(guest.calls.where((e) => e.$1 == 'approve'), isEmpty);
        await tapKey(t, 'pair-submit');
        expect(
          guest.calls.singleWhere((e) => e.$1 == 'approve').$2['scopes'],
          unorderedEquals(['view', 'input']),
        );
        guest.stream.add(
          const NodeEvent('session.ready', {
            'sid': 'visit',
            'role': 'host',
            'generation': 1,
            'scopes': ['view', 'input'],
            'path': {'badge': 'LAN'},
          }),
        );
        await t.pumpAndSettle();
        expect(find.byKey(const Key('incoming-disconnect')), findsOneWidget);
        await tapKey(t, 'account-login');
        expect(find.byKey(const Key('account-dialog')), findsNothing);
        guest.stream.add(
          const NodeEvent('session.closed', {
            'sid': 'visit',
            'role': 'host',
            'generation': 1,
          }),
        );
        await t.pumpAndSettle();
        // Let the visit-completed message leave the bottom of the workspace.
        await t.pump(const Duration(seconds: 6));
        await t.pumpAndSettle();
        await t.pump(const Duration(seconds: 6));
        await t.pumpAndSettle();
        await tapKey(t, 'account-login');
        await tapKey(t, 'login');
        await finishIdentityChange(t);
        expect(d.signedIn, isTrue);
        expect(find.byKey(const Key('account-dialog')), findsNothing);
        expect(find.text('允许他人协助本机'), findsOneWidget);
        expect(AssistanceState.of(d).code, isNull);
        expect(guest.calls.where((e) => e.$1 == 'guest.stop'), hasLength(1));
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Guest can recover an offline service and a failed login returns to the same workspace',
    (t) async {
      final nodes = <FakeNode>[];
      final d = DeskController(
        initial: NodeConfig(
          bidirectional: true,
          name: 'Guest',
          email: 'local@example.test',
          password: 'incorrect',
        ),
        starter: (c) async {
          final n = FakeNode();
          if (nodes.isEmpty || c.renderMedia) {
            n.failAction = c.renderMedia ? 'login' : 'guest.start';
          }
          nodes.add(n);
          return n;
        },
      );
      await t.pumpWidget(DeskApp(controller: d));
      await t.pumpAndSettle();
      await finishIdentityChange(t);
      addTearDown(() async {
        await t.pumpWidget(const SizedBox.shrink());
        d.dispose();
        await t.pump();
      });
      await tapKey(t, 'sidebar-local-device');
      expect(find.text('协助服务未连接'), findsOneWidget);
      await tapKey(t, 'guest-settings');
      await t.enterText(
        find.byKey(const Key('server')),
        'https://new.example.test/v1',
      );
      await t.tap(find.text('保存'));
      await t.pumpAndSettle();
      expect(d.authenticated, isTrue);
      expect(
        nodes.last.calls.first.$2['server'],
        'https://new.example.test/v1',
      );
      await t.tap(find.widgetWithText(TextButton, '完成'));
      await t.pumpAndSettle();
      await tapKey(t, 'account-login');
      await t.enterText(find.byKey(const Key('email')), 'local@example.test');
      await t.enterText(find.byKey(const Key('password')), 'incorrect');
      await tapKey(t, 'login');
      await finishIdentityChange(t);
      expect(find.byKey(const Key('account-login-error')), findsOneWidget);
      await t.tap(find.text('返回登录'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('password')), findsOneWidget);
      await tapKey(t, 'account-cancel');
      expect(d.signedIn, isFalse);
      expect(d.allowIncoming, isTrue);
      await tapKey(t, 'sidebar-local-device');
      expect(find.text('访客在线 · 每次访问都需你允许'), findsOneWidget);
      await t.tap(find.widgetWithText(TextButton, '完成'));
      await t.pumpAndSettle();
    },
  );
}
