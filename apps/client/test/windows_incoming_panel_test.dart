import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/inbound_panel.dart';

import 'widget_test.dart' show FakeNode;

const panel = MethodChannel('dev.remotedesktop/incoming-panel');

void main() {
  late DeskController d;
  late FakeNode node;

  Future<void> mount(WidgetTester t) async {
    node = FakeNode();
    d = DeskController(
      starter: (_) async => node,
      initial: NodeConfig(
        bidirectional: true,
        source: 'synthetic',
        inputBackend: 'echo',
        email: 'host@example.test',
        password: 'examplepassword123',
      ),
    );
    await d.login();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: InboundWorkspace(d, onFiles: () {}, child: const Text('设备工作台')),
        ),
      ),
    );
  }

  Future<void> visit(WidgetTester t, String sid) async {
    node.stream.add(
      NodeEvent('session.invited', {
        'sid': sid,
        'role': 'host',
        'peer_id': FakeNode.peer,
        'peer_name': '远方工作站',
        'same_account': true,
        'approval_policy': 'auto',
        'scopes': ['view', 'audio', 'input'],
        'granted_scopes': ['view', 'audio', 'input'],
      }),
    );
    node.stream.add(
      NodeEvent('session.ready', {
        'sid': sid,
        'generation': 1,
        'role': 'host',
        'scopes': ['view', 'audio', 'input'],
        'path': {'badge': 'P2P'},
      }),
    );
    await t.pumpAndSettle();
  }

  Future<Map> press(
    WidgetTester t,
    String sid,
    String action, {
    bool? enabled,
    int generation = 1,
  }) async {
    final data = await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      panel.name,
      panel.codec.encodeMethodCall(
        MethodCall('action', {
          'sid': sid,
          'generation': generation,
          'action': action,
          'enabled': ?enabled,
        }),
      ),
      null,
    );
    return panel.codec.decodeEnvelope(data!) as Map;
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
    d.dispose();
    await t.pump();
  }

  testWidgets(
    'Windows keeps the host workspace, scopes native actions and retires the old panel',
    (t) async {
      final calls = <MethodCall>[];
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(panel, (call) async {
        calls.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(panel, null));
      await mount(t);
      await visit(t, 'visit-a');
      final first =
          calls.firstWhere((c) => c.method == 'show').arguments as Map;
      expect(first, containsPair('peer_name', '远方工作站'));
      expect(first, containsPair('path', 'P2P'));
      expect(first['started_at_ms'], greaterThan(0));
      final readyState = calls.last.arguments as Map;
      expect(readyState['controls']['input']['available'], true);
      expect(first['controls']['file']['available'], false);
      expect(find.text('设备工作台'), findsOneWidget);
      expect(find.byKey(const Key('incoming-expand')), findsNothing);
      expect(find.byKey(const Key('incoming-disconnect')), findsOneWidget);

      await t.tap(find.byKey(const Key('incoming-tools')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('incoming-native-expand')));
      await t.pumpAndSettle();
      expect(calls.last.arguments, {'sid': 'visit-a', 'generation': 1});
      expect(calls.last.method, 'expand');
      expect((await press(t, 'visit-a', 'file', enabled: true))['ok'], false);
      expect(
        (await press(t, 'visit-a', 'disconnect', generation: 2))['ok'],
        false,
      );
      expect((await press(t, 'visit-a', 'input', enabled: false))['ok'], true);
      await t.pumpAndSettle();
      final last =
          calls.lastWhere((c) => c.method == 'update').arguments as Map;
      expect(last['controls']['input']['enabled'], false);
      expect((await press(t, 'visit-a', 'disconnect'))['ok'], true);
      await t.pumpAndSettle();
      expect(calls.last.method, 'hide');
      expect(calls.last.arguments, {'sid': 'visit-a', 'generation': 1});
      await visit(t, 'visit-b');
      expect((await press(t, 'visit-a', 'disconnect'))['ok'], false);
      expect(d.sid, 'visit-b');
      await unmount(t);
      expect(calls.last.method, 'hide');
      expect(calls.last.arguments, {'sid': 'visit-b', 'generation': 1});
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Windows keeps the in-workspace controls if the host window cannot be created',
    (t) async {
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(panel, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(panel, null));
      await mount(t);
      await visit(t, 'fallback');
      expect(find.byKey(const Key('incoming-expand')), findsOneWidget);
      await t.tap(find.byKey(const Key('incoming-expand')));
      await t.pumpAndSettle();
      expect(
        t.widget<FilterChip>(find.byKey(const Key('inbound-file'))).onSelected,
        isNull,
      );
      expect(
        t.widget<FilterChip>(find.byKey(const Key('inbound-input'))).onSelected,
        isNotNull,
      );
      await t.tap(find.byKey(const Key('incoming-disconnect')));
      await t.pumpAndSettle();
      expect(d.sid, isNull);
      await unmount(t);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
