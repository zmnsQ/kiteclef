import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/login.dart';
import 'package:remote_desktop/ui/trusted_devices.dart';

import 'widget_test.dart' show FakeNode;

class AuthNode extends FakeNode {
  AuthNode({this.restore = 'account', this.hold});
  final Completer<Obj>? hold;
  final String restore;
  bool closed = false;
  bool trusted = true;
  final account = {
    'device_id': FakeNode.local,
    'mode': 'bidirectional',
    'incoming_enabled': true,
    'email': 'owner@example.test',
  };
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (![
      'auth.restore',
      'login',
      'login.email_code',
      'login.verify',
      'logout',
      'auth.trusted_devices',
      'auth.revoke_trusted_device',
    ].contains(method)) {
      return super.call(method, params);
    }
    calls.add((method, params));
    switch (method) {
      case 'auth.restore':
        if (hold != null || restore == 'expired' || restore == 'offline') {
          stream.add(
            const NodeEvent('auth.restoring', {'email': 'owner@example.test'}),
          );
        }
        if (hold != null) return hold!.future;
        if (restore == 'offline' || restore == 'unavailable') {
          throw const RpcFailure('UNAVAILABLE', 'offline');
        }
        if (restore == 'expired') return {'restored': false};
        if (restore == 'legacy') {
          throw const RpcFailure('UNAVAILABLE', 'unknown method or role');
        }
        return restore == 'empty'
            ? {'restored': false}
            : {...account, 'restored': true};
      case 'login':
        return {
          'mfa_required': true,
          'challenge_id': 'c1',
          'masked_email': 'o***@example.test',
          'expires_in': 600,
          'retry_after': 60,
        };
      case 'login.email_code':
        return {'expires_in': 600, 'retry_after': 60};
      case 'login.verify':
        if (params['email_code'] != '001203') {
          throw const RpcFailure('UNAUTHENTICATED', 'invalid code');
        }
        return account;
      case 'auth.trusted_devices':
        return {
          'devices': [
            if (trusted) {'id': 'device-1', 'name': '剪辑工作站', 'current': true},
          ],
        };
      case 'auth.revoke_trusted_device':
        trusted = false;
    }
    return {};
  }

  @override
  Future<void> close() async {
    closed = true;
    await super.close();
  }
}

DeskController controller(List<FakeNode> nodes) => DeskController(
  initial: NodeConfig(
    bidirectional: true,
    name: '工作站',
    email: 'owner@example.test',
    password: 'longpass1234',
  ),
  starter: (_) async => nodes.removeAt(0),
);

void main() {
  testWidgets('desktop startup restores the directory before guest startup', (
    t,
  ) async {
    final node = AuthNode();
    final d = controller([node]);
    await t.pumpWidget(DeskApp(controller: d, restoreOnStart: true));
    await t.pumpAndSettle();
    expect(d.signedIn, isTrue);
    expect(node.calls.first.$1, 'auth.restore');
    expect(node.calls.first.$2, {'server': d.config.server});
    expect(
      node.calls.map((c) => c.$1),
      containsAllInOrder(['auth.restore', 'pairings.list', 'devices.list']),
    );
    await t.pumpWidget(const SizedBox.shrink());
    d.dispose();
    await t.pump();
    expect(node.calls.where((c) => c.$1 == 'logout'), isEmpty);
  });
  testWidgets('slow restore and an offline retry keep the account workspace', (
    t,
  ) async {
    final gate = Completer<Obj>();
    final probe = AuthNode(hold: gate), second = AuthNode();
    final d = controller([probe, second]);
    await t.pumpWidget(DeskApp(controller: d, restoreOnStart: true));
    await t.pump();
    expect(d.accountRecovery, AccountRecovery.checking);
    expect(find.byKey(const Key('account-login')), findsNothing);
    expect(find.byKey(const Key('guest-connect')), findsNothing);
    await t.tap(find.byKey(const Key('account-recovery')));
    await t.pump();
    expect(find.byKey(const Key('login')), findsNothing);
    gate.completeError(const RpcFailure('UNAVAILABLE', 'network unavailable'));
    await t.pump();
    await t.pump();
    expect(d.accountRecovery, AccountRecovery.offline);
    expect(d.accountStatus, contains('账号离线'));
    expect(d.signedIn, isFalse);
    expect(d.isGuest, isFalse);
    expect(find.byKey(const Key('account-login')), findsNothing);
    expect(probe.calls.map((c) => c.$1), ['auth.restore']);
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pump();
    expect(d.busy, isFalse);
    await t.pump(const Duration(seconds: 2));
    await t.pump();
    expect(d.signedIn, isTrue);
    expect(d.accountRecovery, AccountRecovery.idle);
    expect(second.calls.first.$1, 'auth.restore');
    await t.pumpWidget(const SizedBox.shrink());
    d.dispose();
  });

  test('confirmed invalid saved login switches to guest with a re-login explanation', () async {
    final probe = AuthNode(restore: 'expired'), guest = FakeNode();
    final d = controller([probe, guest]);
    await d.restoreOrStartGuest();
    expect(d.accountRecovery, AccountRecovery.expired);
    expect(d.accountStatus, contains('已过期'));
    expect(d.isGuest, isTrue);
    expect(guest.calls.single.$1, 'guest.start');
    d.dispose();
  });

  test(
    'unavailable node without a cache hint claims neither account nor guest',
    () async {
      final probe = AuthNode(restore: 'unavailable');
      final d = controller([probe]);
      await d.restoreOrStartGuest();
      expect(d.accountRecovery, AccountRecovery.offline);
      expect(d.accountStatus, startsWith('服务暂时不可用'));
      expect(d.signedIn, isFalse);
      expect(d.isGuest, isFalse);
      expect(probe.calls.map((e) => e.$1), ['auth.restore']);
      d.dispose();
    },
  );

  for (final kind in ['empty', 'legacy']) {
    test('restore $kind falls back to a reachable guest', () async {
      final probe = AuthNode(restore: kind), guest = FakeNode();
      final d = controller([probe, guest]);
      await d.restoreOrStartGuest();
      expect(probe.closed, isTrue);
      expect(guest.calls.single.$1, 'guest.start');
      expect(d.isGuest, isTrue);
      expect(d.error, isNull);
      d.dispose();
    });
  }

  testWidgets('signaling loss restores a cached account without revoking it', (
    t,
  ) async {
    final first = AuthNode(), second = AuthNode();
    final d = controller([first, second]);
    await d.restoreOrStartGuest();
    first.stream.add(const NodeEvent('signal.closed', {}));
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pump();
    expect(d.accountRecovery, AccountRecovery.offline);
    expect(d.accountStatus, contains('账号离线'));
    await t.pump(const Duration(seconds: 2));
    await t.pump();
    expect(d.signedIn, isTrue);
    expect(first.calls.where((c) => c.$1 == 'logout'), isEmpty);
    expect(second.calls.first.$1, 'auth.restore');
    d.dispose();
  });

  testWidgets(
    'email challenge resends, retries a leading-zero code on the same node and remembers device',
    (t) async {
      final guest = FakeNode(), node = AuthNode();
      final d = controller([guest, node]);
      await d.startGuest();
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () => showAccountLogin(ctx, d),
                child: const Text('登录账号'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('登录账号'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(find.text('邮箱安全验证'), findsOneWidget);
      expect(find.textContaining('o***@example.test'), findsOneWidget);
      expect(d.isGuest, isTrue);
      expect(
        t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isTrue,
      );
      expect(find.textContaining('后可重发'), findsOneWidget);
      await t.pump(const Duration(seconds: 60));
      await t.tap(find.text('重新发送验证码'));
      await t.pump();
      expect(node.calls.last.$1, 'login.email_code');
      expect(node.calls.last.$2, {'challenge_id': 'c1'});
      final field = find.byKey(const Key('login-email-code'));
      await t.enterText(field, '000000');
      await t.tap(find.text('验证并登录'));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(d.signedIn, isFalse);
      await t.enterText(field, '001203');
      await t.tap(find.text('验证并登录'));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(d.signedIn, isTrue);
      expect(node.calls.lastWhere((c) => c.$1 == 'login.verify').$2, {
        'challenge_id': 'c1',
        'email_code': '001203',
        'remember_device': true,
        'device_name': '工作站',
      });
      expect(find.text('邮箱安全验证'), findsNothing);
      d.dispose();
    },
  );

  for (final forget in [true, false]) {
    testWidgets('trusted device removal and logout forget=$forget', (t) async {
      final node = AuthNode();
      final d = controller([node, FakeNode()]);
      await d.restoreOrStartGuest();
      await t.pumpWidget(MaterialApp(home: Scaffold(body: TrustedDevices(d))));
      await t.pumpAndSettle();
      expect(find.text('剪辑工作站'), findsOneWidget);
      await t.tap(find.text('移除'));
      await t.pumpAndSettle();
      expect(
        node.calls.firstWhere((c) => c.$1 == 'auth.revoke_trusted_device').$2,
        {'id': 'device-1'},
      );
      expect(find.text('暂无信任设备'), findsOneWidget);
      await t.tap(find.text(forget ? '退出并取消信任此设备' : '退出登录'));
      await t.pumpAndSettle();
      expect(node.calls.last.$1, 'logout');
      expect(node.calls.last.$2, {'forget_device': forget});
      expect(d.authenticated, isFalse);
      expect(d.recoveringAccount, isFalse);
      d.dispose();
    });
  }
}
