import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/session.dart';

class _Peer implements NodeTransport {
  final messages = StreamController<NodeEvent>.broadcast(sync: true);
  final sent = <Obj>[];
  @override
  Stream<NodeEvent> get events => messages.stream;
  @override
  List<String> get diagnostics => [];
  @override
  Future<void> close() => messages.close();
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    switch (method) {
      case 'login':
        return {'device_id': 'viewer', 'public_key': 'A' * 43};
      case 'devices.list':
        return {'devices': []};
      case 'connect':
        return {'sid': 'abc'};
      case 'clipboard.set':
        sent.add(params);
    }
    return {};
  }
}

void main() {
  test('capture geometry excludes horizontal and vertical letterboxing and clamps a captured drag', () {
    expect(
      displayPoint(
        const Offset(200, 10),
        const Size(400, 400),
        const Size(1920, 1080),
      ),
      isNull,
    );
    expect(
      displayPoint(
        const Offset(200, 200),
        const Size(400, 400),
        const Size(1920, 1080),
      ),
      const Offset(.5, .5),
    );
    expect(
      displayPoint(
        const Offset(-20, 200),
        const Size(400, 400),
        const Size(100, 200),
        clamp: true,
      ),
      const Offset(0, .5),
    );
    expect(
      displayPoint(Offset.zero, const Size(0, 0), const Size(1920, 1080)),
      isNull,
    );
  });

  for (final (scope, send, receive) in [
    ('clipboard.write', true, false),
    ('clipboard.read', false, true),
  ]) {
    testWidgets(
      'Viewer OS clipboard follows only the granted $scope direction',
      (t) async {
        final peer = _Peer();
        final d = DeskController(
          starter: (_) async => peer,
          initial: NodeConfig(source: 'screen'),
        );
        var os = 'before approval', read = 0;
        final writes = <String>[];
        final messenger = t.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.getData') {
            read++;
            return {'text': os};
          }
          if (call.method == 'Clipboard.setData') {
            os = call.arguments['text'];
            writes.add(os);
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await d.login();
        await d.connect(
          device: 'host',
          key: 'B' * 43,
          grants: {'view', scope},
          mode: 'builtin.rtc',
          fallback: false,
        );
        peer.messages.add(
          const NodeEvent('session.ready', {'sid': 'abc', 'path': {}}),
        );
        expect(d.clipboardSync, true);
        await t.pumpWidget(MaterialApp(home: Scaffold(body: SessionPage(d))));
        await t.pump(const Duration(milliseconds: 700));
        expect(peer.sent, isEmpty);
        expect(read > 0, send);
        os = 'copied during session';
        await t.pump(const Duration(milliseconds: 700));
        expect(
          peer.sent.map((v) => v['text']).toList(),
          send ? ['copied during session'] : [],
        );
        peer.messages.add(
          const NodeEvent('clipboard.changed', {
            'sid': 'abc',
            'text': 'from host',
          }),
        );
        await t.pump(const Duration(milliseconds: 700));
        expect(writes, receive ? ['from host'] : []);
        expect(peer.sent.any((v) => v['text'] == 'from host'), isFalse);
        await t.pumpWidget(const SizedBox.shrink());
        d.dispose();
        await t.pump();
      },
    );
  }
}
