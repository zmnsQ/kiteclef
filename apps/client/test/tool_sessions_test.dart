import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

import 'widget_test.dart' show FakeNode;

class _Node extends FakeNode {
  final deferred = <String, Completer<Obj>>{};
  @override
  Future<Obj> call(String method, [Obj params = const {}]) {
    if (method == 'connect') {
      calls.add((method, params));
      return (deferred[(params['capability'] as String?) ?? 'desktop'] =
              Completer<Obj>())
          .future;
    }
    return super.call(method, params);
  }

  void ready(String sid, String? capability, List<String> scopes) {
    stream.add(NodeEvent('dtls.verified', {'sid': sid}));
    stream.add(
      NodeEvent('session.ready', {
        'sid': sid,
        'role': 'viewer',
        'capability': capability,
        'scopes': scopes,
      }),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('one authenticated process routes interleaved control and tool sessions by sid', () async {
    final node = _Node();
    var starts = 0;
    final root = DeskController(
      initial: NodeConfig(
        name: 'Viewer',
        bidirectional: true,
        email: 'me@example.test',
        password: 'test-password',
        source: 'synthetic',
      ),
      starter: (_) async {
        starts++;
        return node;
      },
    );
    await root.login();
    addTearDown(root.dispose);
    final files = root.deviceTool(FakeNode.peer, 'files');
    final ports = root.deviceTool(FakeNode.peer, 'ports');
    Future<void> start(DeskController d, String? kind, Set<String> grants) =>
        d.connect(
          device: FakeNode.peer,
          grants: grants,
          mode: 'builtin.rtc',
          fallback: false,
          capability: kind,
        );
    final desktop = start(root, null, {'view'});
    final file = start(files, 'files', {'file.read', 'file.write'});
    final port = start(ports, 'ports', {'ports'});
    // A late message with an unknown sid must never bind the screen or a tool.
    node.ready('stale', 'files', ['file.write']);
    node.ready('p', 'ports', ['ports']);
    node.ready('f', 'files', ['file.read', 'file.write']);
    node.deferred['files']!.complete({'sid': 'f', 'role': 'viewer'});
    await file;
    expect(files.ready, isTrue);
    expect(root.sid, isNull);
    expect(ports.sid, isNull);
    node.deferred['desktop']!.complete({'sid': 's', 'role': 'viewer'});
    node.deferred['ports']!.complete({'sid': 'p', 'role': 'viewer'});
    await Future.wait([desktop, port]);
    node.ready('s', null, ['view']);
    expect([root.sid, files.sid, ports.sid], ['s', 'f', 'p']);
    expect(root.ready && files.ready && ports.ready, isTrue);
    expect(starts, 1);
    expect(root.deviceTool(FakeNode.peer, 'files'), same(files));
    await files.active('fs.status', {'side': 'remote'});
    expect(node.calls.last.$2['sid'], 'f');
    await ports.disconnect();
    expect(ports.ready, isFalse);
    expect(root.ready && files.ready, isTrue);
    await root.disconnectIdentity();
    expect(root.toolSessions, isEmpty);
    await expectLater(files.active('fs.list'), throwsA(isA<RpcFailure>()));
  });
}
