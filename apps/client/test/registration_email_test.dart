import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/login.dart';

class _MailNode implements NodeTransport {
  Obj policy = {'registration_email_verification': true};
  var mailUnavailable = false;
  var policyUnavailable = false;
  Completer<Obj>? sending;
  final calls = <(String, Obj)>[];

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    calls.add((method, params));
    switch (method) {
      case 'account.registration_policy':
        if (policyUnavailable) throw const RpcFailure('UNAVAILABLE', 'test');
        return policy;
      case 'account.email_code':
        if (mailUnavailable) throw const RpcFailure('UNAVAILABLE', 'test');
        return sending?.future ??
            Future.value({'expires_in': 600, 'retry_after': 60});
      case 'account.register':
        if (policy['registration_email_verification'] == true &&
            params['email_code'] != '001234') {
          throw const RpcFailure('FORBIDDEN', 'test');
        }
        return {};
      default:
        throw StateError(method);
    }
  }

  @override
  List<String> get diagnostics => [];
  @override
  Stream<NodeEvent> get events => const Stream.empty();
  @override
  Future<void> close() async {}
}

Finder key(String key) => find.byKey(Key(key));

Future<void> press(WidgetTester t, Finder action) async {
  await t.ensureVisible(action);
  await t.tap(action);
  await t.pumpAndSettle();
}

Future<DeskController> _mount(WidgetTester t, _MailNode node) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1024, 820);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  final d = DeskController(
    initial: NodeConfig(name: 'Fixture', server: 'https://one.example.test/v1'),
    starter: (_) async => node,
  );
  addTearDown(d.dispose);
  await t.pumpWidget(
    MaterialApp(
      theme: deskTheme(),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAccountLogin(context, d),
            child: const Text('账号'),
          ),
        ),
      ),
    ),
  );
  await press(t, find.text('账号'));
  await press(t, key('open-registration'));
  return d;
}

void main() {
  testWidgets('Public registration only asks for the email code', (t) async {
    final node = _MailNode()..policy['registration_mode'] = 'open';
    await _mount(t, node);
    expect(key('register-invite'), findsNothing);
    expect(key('register-email-code'), findsOneWidget);
    await t.enterText(key('register-email'), 'public@example.test');
    await press(t, key('send-registration-code'));
    expect(node.calls.last.$2.keys, unorderedEquals(['server', 'email']));
  });
  testWidgets(
    'Verification can retry delivery, preserves six digits, and limits each mailbox for 60 seconds',
    (t) async {
      final node = _MailNode()..mailUnavailable = true;
      await _mount(t, node);
      await t.enterText(key('register-email'), 'new@example.test');
      await t.enterText(key('register-password'), 'sample-long-password');
      await t.enterText(key('register-invite'), 'test-invite');
      await press(t, key('send-registration-code'));
      expect(find.textContaining('邮件服务暂不可用'), findsOneWidget);
      node.mailUnavailable = false;
      await press(t, key('send-registration-code'));
      expect(find.textContaining('验证码已发送至 new@example.test'), findsOneWidget);
      expect(
        node.calls.last.$2.keys,
        unorderedEquals(['server', 'email', 'invite_code']),
      );
      final send = key('send-registration-code');
      expect(t.widget<OutlinedButton>(send).onPressed, isNull);
      await press(t, key('submit-registration'));
      expect(find.text('请输入六位验证码'), findsOneWidget);
      expect(node.calls.where((c) => c.$1 == 'account.register'), isEmpty);
      await t.enterText(key('register-email-code'), '999999');
      await press(t, key('submit-registration'));
      expect(find.textContaining('验证码无效或已过期'), findsOneWidget);
      await t.enterText(key('register-email'), 'other@example.test');
      await t.pump();
      expect(
        t.widget<TextFormField>(key('register-email-code')).controller!.text,
        isEmpty,
      );
      expect(t.widget<OutlinedButton>(send).onPressed, isNotNull);
      await t.enterText(key('register-email'), 'NEW@example.test');
      await t.pump();
      expect(t.widget<OutlinedButton>(send).onPressed, isNull);
      await t.pump(const Duration(seconds: 60));
      expect(t.widget<OutlinedButton>(send).onPressed, isNotNull);
      await t.enterText(key('register-email-code'), '001234');
      await press(t, key('submit-registration'));
      expect(key('login'), findsOneWidget);
      expect(node.calls.last.$2['email_code'], '001234');
    },
  );

  testWidgets(
    'Changing address or server discards stale responses, codes and cooldowns',
    (t) async {
      final node = _MailNode()..sending = Completer();
      await _mount(t, node);
      await t.enterText(key('register-email'), 'old@example.test');
      await press(t, key('send-registration-code'));
      await t.enterText(key('register-email'), 'new@example.test');
      await t.pump();
      node.sending!.complete({});
      await t.pumpAndSettle();
      expect(find.textContaining('验证码已发送至'), findsNothing);
      node.sending = Completer();
      await press(t, key('send-registration-code'));
      await t.enterText(key('register-email-code'), '123456');
      await press(t, key('auth-server-settings'));
      await t.enterText(key('server'), 'https://two.example.test/v1');
      await press(t, find.text('保存'));
      expect(node.calls.last.$2['server'], 'https://two.example.test/v1');
      expect(
        t.widget<TextFormField>(key('register-email-code')).controller!.text,
        isEmpty,
      );
      node.sending!.complete({});
      await t.pumpAndSettle();
      await t.enterText(key('register-email'), 'new@example.test');
      await t.pump();
      expect(
        t.widget<OutlinedButton>(key('send-registration-code')).onPressed,
        isNotNull,
      );
      expect(find.textContaining('验证码已发送至'), findsNothing);
      await press(t, key('account-cancel'));
    },
  );

  testWidgets(
    'Policy read failures retry without sending credentials and old servers register without a code',
    (t) async {
      final node = _MailNode()
        ..policy = {}
        ..policyUnavailable = true;
      await _mount(t, node);
      expect(key('register-email-code'), findsNothing);
      expect(
        t.widget<FilledButton>(key('submit-registration')).onPressed,
        isNull,
      );
      expect(node.calls.single.$2.keys, ['server']);
      node.policyUnavailable = false;
      await press(t, find.text('重新检查'));
      expect(key('register-email-code'), findsNothing);
      await t.enterText(key('register-email'), 'legacy@example.test');
      await t.enterText(key('register-password'), 'legacy-test-password');
      await press(t, key('submit-registration'));
      expect(key('login'), findsOneWidget);
      expect(
        node.calls.last.$2.keys,
        unorderedEquals(['server', 'email', 'password']),
      );
    },
  );
}
