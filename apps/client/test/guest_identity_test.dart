import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

class IdentityNode implements NodeTransport {
  IdentityNode(this.authenticate);
  final Future<Obj> Function(String) authenticate;
  final stream = StreamController<NodeEvent>.broadcast(sync: true);
  final calls = <String>[];
  bool closed = false;

  @override
  List<String> get diagnostics => [];
  @override
  Stream<NodeEvent> get events => stream.stream;
  @override
  Future<Obj> call(String method, [Obj args = const {}]) async {
    calls.add(method);
    return switch (method) {
      'guest.start' || 'login' => await authenticate(method),
      'pairings.list' => {'pairings': []},
      'devices.list' => {'devices': []},
      'config.get' => {'preferences': {}},
      'guest.stop' => {},
      _ => throw StateError(method),
    };
  }

  @override
  Future<void> close() async {
    closed = true;
    await stream.close();
  }
}

Obj identity(String id, {bool guest = false}) => {
  'device_id': id,
  'mode': guest ? 'guest' : 'bidirectional',
  'incoming_enabled': true,
  if (guest) 'guest': true,
};

void main() {
  test('failed login preserves the guest; successful login retires its code issuer', () async {
    final guest = IdentityNode(
      (_) async => identity('guest-device', guest: true),
    );
    final wrong = IdentityNode(
      (_) async => throw const RpcFailure('UNAUTHENTICATED', 'bad login'),
    );
    final account = IdentityNode((_) async => identity('account-device'));
    final nodes = [guest, wrong, account];
    final desk = DeskController(
      initial: NodeConfig(bidirectional: true),
      starter: (_) async => nodes.removeAt(0),
    );
    addTearDown(desk.dispose);
    await desk.startGuest();
    await desk.login();
    expect(desk.identity?['device_id'], 'guest-device');
    expect(desk.error, contains('UNAUTHENTICATED'));
    expect(guest.closed, isFalse);
    expect(wrong.closed, isTrue);
    await desk.login();
    expect(desk.signedIn, isTrue);
    expect(guest.calls, ['guest.start', 'guest.stop']);
    expect(guest.closed, isTrue);
    expect(account.closed, isFalse);
  });

  test('a late guest response cannot replace a signed-in account', () async {
    final started = Completer<void>(), reply = Completer<Obj>();
    final lateGuest = IdentityNode((_) {
      started.complete();
      return reply.future;
    });
    final account = IdentityNode((_) async => identity('active-account'));
    final desk = DeskController(
      initial: NodeConfig(bidirectional: true),
      starter: (config) async => config.renderMedia ? account : lateGuest,
    );
    addTearDown(desk.dispose);
    final boot = desk.startGuest();
    await started.future;
    await desk.login();
    reply.complete(identity('obsolete-guest', guest: true));
    await boot;
    expect(desk.identity?['device_id'], 'active-account');
    expect(lateGuest.closed, isTrue);
    expect(account.closed, isFalse);
  });
}
