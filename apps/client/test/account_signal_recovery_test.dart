import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

import 'widget_test.dart' show FakeNode;

class RecoveryNode extends FakeNode {
  RecoveryNode({this.failClose = false});
  final bool failClose;
  final notifications = StreamController<NodeEvent>.broadcast();
  @override
  Stream<NodeEvent> get events => notifications.stream;

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'auth.restore') {
      calls.add((method, params));
      return {...await super.call('login'), 'restored': true};
    }
    return super.call(method, params);
  }

  @override
  Future<void> close() async {
    if (failClose) throw StateError('transport cleanup failed');
    await notifications.close();
    await super.close();
  }
}

void main() {
  test(
    'confirmed signal closure still recovers after local cleanup error',
    () async {
      final old = RecoveryNode(failClose: true);
      final replacement = RecoveryNode();
      var starts = 0;
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (_) async => starts++ == 0 ? old : replacement,
      );
      addTearDown(d.dispose);
      await d.login();
      expect(d.signedIn, isTrue);
      await d.connect(
        device: FakeNode.peer,
        grants: {'view'},
        mode: 'auto',
        fallback: true,
      );
      expect(d.sid, 'session');

      old.notifications.add(const NodeEvent('signal.closed', {}));
      await Future<void>.delayed(Duration.zero);
      expect(d.signedIn, isFalse);
      expect(d.allowIncoming, isFalse);
      expect(d.busy, isFalse);
      expect(d.awaitingRestore, isTrue);
      expect(starts, 1);

      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(starts, 2);
      expect(d.signedIn, isTrue);
      expect(d.sid, isNull);
      final methods = replacement.calls.map((call) => call.$1);
      expect(methods, contains('auth.restore'));
      expect(methods, isNot(contains('connect')));
      expect(methods, isNot(contains('approve')));
    },
  );

  test(
    'unconfirmed node exit with cleanup error cannot restart access',
    () async {
      final old = RecoveryNode(failClose: true);
      var starts = 0;
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (_) async {
          starts++;
          return old;
        },
      );
      addTearDown(d.dispose);
      await d.login();

      old.notifications.add(const NodeEvent('node.exit', {}));
      await Future<void>.delayed(Duration.zero);
      expect(d.signedIn, isFalse);
      expect(d.allowIncoming, isFalse);
      expect(d.busy, isFalse);
      expect(d.awaitingRestore, isFalse);
      expect(d.error, contains('旧连接未能安全关闭'));

      await Future<void>.delayed(const Duration(milliseconds: 2100));
      expect(starts, 1);
    },
  );
  test('normal session hangup leaves the signed-in connection alone', () async {
    final old = RecoveryNode();
    var starts = 0;
    final d = DeskController(
      initial: NodeConfig(bidirectional: true),
      starter: (_) async {
        starts++;
        return old;
      },
    );
    addTearDown(d.dispose);
    await d.login();
    await d.connect(
      device: FakeNode.peer,
      grants: {'view'},
      mode: 'auto',
      fallback: true,
    );
    expect(d.sid, 'session');

    old.notifications.add(
      const NodeEvent('session.closed', {
        'sid': 'session',
        'generation': 1,
        'role': 'viewer',
        'reason': 'user',
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    expect(d.sid, isNull);
    expect(d.signedIn, isTrue);
    expect(d.awaitingRestore, isFalse);
    expect(starts, 1);
  });
}
