import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/state/session_clipboard.dart';
import 'package:remote_desktop/ui/transfers.dart';

import 'widget_test.dart' show FakeNode;

class MultiViewerNode extends FakeNode {
  MultiViewerNode({this.limit = 4});

  final int? limit;
  var next = 0;
  var beforeReply = false;

  void event(String name, String sid, [Obj body = const {}]) {
    stream.add(
      NodeEvent(name, {'sid': sid, 'role': 'viewer', 'generation': 1, ...body}),
    );
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'login') {
      return {
        ...await super.call(method, params),
        'desktop_viewers_max': limit,
      };
    }
    if (method == 'connect') {
      calls.add((method, params));
      final sid = 'viewer-${++next}';
      if (beforeReply) {
        event('session.ready', sid, {
          'scopes': params['scopes'],
          'capability': params['capability'],
        });
      }
      return {'sid': sid, 'role': 'viewer'};
    }
    return super.call(method, params);
  }
}

Future<void> connect(DeskController d, String peer) => d.connect(
  device: peer,
  grants: {'view', 'input', 'file.read', 'file.write'},
  mode: 'builtin.rtc',
  fallback: false,
);

void main() {
  test(
    'two sessions keep scopes, input, file events and reconnect SID isolated',
    () async {
      final node = MultiViewerNode()..beforeReply = true;
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (_) async => node,
      );
      addTearDown(d.dispose);
      await d.login();

      final first = d.viewerWorkspace('first');
      expect(first, same(d));
      await connect(first, 'first');
      final second = d.viewerWorkspace('second');
      expect(second, isNot(same(first)));
      await connect(second, 'second');
      expect(first.ready, isTrue);
      expect(second.ready, isTrue);
      expect(first.sid, 'viewer-1');
      expect(second.sid, 'viewer-2');
      expect(first.clipboardAutoIsolated, isFalse);
      expect(second.clipboardAutoIsolated, isFalse);
      expect(
        node.calls.where((entry) => entry.$1 == 'connect').last.$2,
        containsPair('preview_only', true),
      );

      await second.active('input.absolute', {'x': 0.5, 'y': 0.5});
      expect(node.calls.last.$2['sid'], second.sid);
      await first.active('file.send', {'path': 'local-fixture'});
      expect(node.calls.last.$2['sid'], first.sid);
      expect(
        () =>
            second.call('input.absolute', {'sid': first.sid, 'generation': 1}),
        throwsA(isA<RpcFailure>()),
      );
      expect(
        () =>
            second.call('connect', {'peer_id': 'first', 'preview_only': true}),
        throwsA(isA<RpcFailure>()),
      );
      node.event('file.progress', 'viewer-2', {
        'file_id': 'second-file',
        'next_offset': 42,
      });
      expect(first.transfers, isEmpty);
      expect(second.transfers['second-file']?['offset'], 42);
      node.event('input.state', 'viewer-1', {
        'buttons': [1],
      });
      expect(first.inputEcho['buttons'], [1]);
      expect(second.inputEcho, isEmpty);

      await second.disconnect();
      expect(first.sid, 'viewer-1');
      expect(first.ready, isTrue);
      expect(second.sid, isNull);
      expect(first.clipboardAutoIsolated, isTrue);
      expect(d.viewerWorkspace('second'), same(second));
      await connect(second, 'second');
      expect(second.sid, 'viewer-3');
      expect(second.transfers, isEmpty);
      node.event('session.closed', 'viewer-2', {'reason': 'transport'});
      node.event('file.progress', 'viewer-2', {
        'file_id': 'stale',
        'next_offset': 1,
      });
      expect(second.sid, 'viewer-3');
      expect(second.transfers, isEmpty);
    },
  );

  test(
    'same-peer file tool from a secondary viewer keeps both desktops live',
    () async {
      final node = MultiViewerNode()..beforeReply = true;
      final root = DeskController(
        initial: NodeConfig(bidirectional: true, source: 'synthetic'),
        starter: (_) async => node,
      );
      addTearDown(root.dispose);
      await root.login();
      await connect(root, 'first');
      final viewer = root.viewerWorkspace(FakeNode.peer);
      await viewer.connect(
        device: FakeNode.peer,
        grants: {'view', 'audio', 'input'},
        mode: 'builtin.rtc',
        fallback: false,
      );
      expect(viewer.canSend('file'), isFalse);
      expect(viewer.canReceive('file'), isFalse);
      expect(samePeerFileToolDevice(viewer)?['device_id'], FakeNode.peer);
      expect(
        samePeerFileToolDevice(root),
        isNull,
      ); // no listed same-account peer

      final peer = viewer.devices.single;
      viewer.devices = [
        {...peer, 'revoked': true},
      ];
      expect(samePeerFileToolDevice(viewer), isNull);
      viewer.devices = [
        {...peer, 'platform': 'android'},
      ];
      expect(samePeerFileToolDevice(viewer), isNull);
      viewer.devices = [
        {...peer, 'presence': 'offline'},
      ];
      expect(samePeerFileToolDevice(viewer), isNull);
      viewer.devices = [peer];

      final files = viewer.deviceTool(FakeNode.peer, 'files');
      expect(files, same(root.deviceTool(FakeNode.peer, 'files')));
      expect(
        () => viewer.deviceTool('first', 'files'),
        throwsA(isA<RpcFailure>()),
      );
      await files.connect(
        device: FakeNode.peer,
        grants: capabilityScopes['files']!,
        mode: 'builtin.rtc',
        fallback: false,
        capability: 'files',
      );
      expect(files.ready, isTrue);
      expect(files.sid, isNot(viewer.sid));
      expect(viewer.canSend('file'), isFalse);
      await files.active('fs.status', {'side': 'remote'});
      expect(node.calls.last.$2['sid'], files.sid);
      await files.disconnect();
      expect(root.ready && viewer.ready, isTrue);
    },
  );

  test('older node has one viewer and advertised limit is honored', () async {
    for (final limit in [null, 2]) {
      final node = MultiViewerNode(limit: limit)..beforeReply = true;
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (_) async => node,
      );
      addTearDown(d.dispose);
      await d.login();
      await connect(d.viewerWorkspace('first'), 'first');
      if (limit == 2) {
        await connect(d.viewerWorkspace('second'), 'second');
      }
      expect(() => d.viewerWorkspace('third'), throwsA(isA<RpcFailure>()));
    }
  });
  testWidgets('shared OS clipboard does not bridge signed viewers', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    var local = 'local baseline';
    messenger.setMockMethodCallHandler(SystemChannels.platform, (
      message,
    ) async {
      if (message.method == 'Clipboard.getData') return {'text': local};
      if (message.method == 'Clipboard.setData') {
        local = (message.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final node = MultiViewerNode()..beforeReply = true;
    final d = DeskController(
      initial: NodeConfig(bidirectional: true, source: 'screen'),
      starter: (_) async => node,
    );
    addTearDown(d.dispose);
    await d.login();
    Future<void> start(DeskController desk, String device) => desk.connect(
      device: device,
      grants: {'view', 'clipboard.read', 'clipboard.write'},
      mode: 'builtin.rtc',
      fallback: false,
    );
    await start(d, 'first');
    final firstClipboard = SessionClipboard(d);
    addTearDown(firstClipboard.dispose);
    final second = d.viewerWorkspace('second');
    await start(second, 'second');
    final secondClipboard = SessionClipboard(second);
    addTearDown(secondClipboard.dispose);
    node.event('clipboard.changed', 'viewer-1', {'text': 'host A private'});
    node.event('clipboard.changed', 'viewer-2', {'text': 'host B private'});
    await tester.pump(const Duration(milliseconds: 800));
    expect(local, 'local baseline');
    expect(node.calls.where((c) => c.$1 == 'clipboard.set'), isEmpty);

    await second.disconnect();
    await tester.pump(const Duration(milliseconds: 800));
    expect(local, 'local baseline');
  });
}
