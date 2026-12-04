import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/device_stage.dart';
import 'package:remote_desktop/ui/devices.dart';
import 'package:remote_desktop/ui/session.dart';

import 'pairing_test.dart' show PairDesk, layout, peerId, remoteDevice;
import 'widget_test.dart' show FakeNode;

class _DelayedConnect extends FakeNode {
  final attempts = <Completer<Obj>>[];

  @override
  Future<Obj> call(String method, [Obj params = const {}]) {
    if (method != 'connect') return super.call(method, params);
    calls.add((method, params));
    final reply = Completer<Obj>();
    attempts.add(reply);
    return reply.future;
  }

  void accept(int attempt, String id) =>
      attempts[attempt].complete({'role': 'viewer', 'sid': id});

  List<String> get closedIds => [
    for (final (method, params) in calls)
      if (method == 'disconnect') params['sid'] as String,
  ];
}

void main() {
  for (final (os, label) in [('android', '查看手机屏幕'), ('ios', '查看共享应用')]) {
    testWidgets(
      '$os device stage and overview offer viewing and omit WOL and tools',
      (t) async {
        final item = {...remoteDevice, 'platform': os};
        final desk = PairDesk()..devices = [item];
        addTearDown(desk.dispose);
        await layout(
          t,
          DevicesPage(desk, selectedDeviceId: peerId, onAssist: () {}),
        );
        expect(find.text(label), findsOneWidget);
        final stage = t.widget<DeviceStage>(find.byType(DeviceStage));
        expect(stage.dock, isEmpty);
        expect(stage.moreActions, isEmpty);
        expect(stage.deviceActions.any((a) => a.label == '远程开机'), isFalse);
        await t.tap(find.text(label));
        await t.pump();
        expect(desk.attempts.single['scopes'], {'view'});

        item['presence'] = 'offline';
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DevicesPage(
                desk,
                key: const Key('offline'),
                selectedDeviceId: peerId,
                onAssist: () {},
              ),
            ),
          ),
        );
        await t.pump();
        expect(
          t.widget<DeviceStage>(find.byType(DeviceStage)).onPrimary,
          isNull,
        );
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DevicesPage(desk, key: const Key('all'), onAssist: () {}),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.text('远程开机'), findsNothing);
        expect(find.byTooltip('传文件'), findsNothing);
      },
    );
  }

  testWidgets(
    'mobile projection can cancel before sid, drops old replies and times out one attempt only',
    (t) async {
      final node = _DelayedConnect();
      final d = DeskController(
        starter: (_) async => node,
        initial: NodeConfig(bidirectional: true),
      );
      await d.login();
      Future<void> connect() => d.connect(
        device: FakeNode.peer,
        platform: 'android',
        grants: {'view', 'input', 'audio', 'file.read'},
        mode: 'builtin.rtc',
        fallback: false,
      );
      final old = expectLater(
        connect(),
        throwsA(isA<RpcFailure>().having((e) => e.code, 'code', 'CANCELLED')),
      );
      expect(node.calls.last.$2['scopes'], ['view']);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: d,
              builder: (_, _) =>
                  d.connecting || d.ready ? SessionPage(d) : const SizedBox(),
            ),
          ),
        ),
      );
      expect(find.textContaining('如出现系统屏幕共享提示'), findsOneWidget);
      await t.tap(find.text('取消连接'));
      await t.pump();
      expect(d.connecting, isFalse);

      await t.pump(const Duration(seconds: 10));
      final second = connect();
      node.accept(1, 'new');
      await second;
      node.accept(0, 'old');
      await old;
      expect(node.closedIds, ['old']);
      // The original deadline must not terminate the replacement request.
      await t.pump(
        DeskController.projectionConnectTimeout - const Duration(seconds: 9),
      );
      expect(d.sid, 'new');
      await t.pump(const Duration(seconds: 9));
      expect(d.sid, isNull);
      expect(node.closedIds, ['old', 'new']);
      node.stream.add(
        NodeEvent('session.ready', {'sid': 'new', 'role': 'viewer'}),
      );
      expect(d.ready, isFalse);

      final third = connect();
      node.accept(2, 'ready');
      await third;
      node.stream.add(
        NodeEvent('session.ready', {
          'sid': 'ready',
          'role': 'viewer',
          'scopes': ['view'],
        }),
      );
      await t.pump(DeskController.projectionConnectTimeout);
      expect(d.ready, isTrue);
      expect(d.sid, 'ready');
      expect(node.closedIds, ['old', 'new']);
      await t.pumpWidget(const SizedBox());
      d.dispose();
      await t.pump();
    },
  );
}
