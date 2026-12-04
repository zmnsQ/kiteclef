import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/assistance_state.dart';

import 'widget_test.dart' show FakeNode;

class _DelayedCodeNode extends FakeNode {
  final pending = <Completer<Obj>>[];
  @override
  Future<Obj> call(String method, [Obj params = const {}]) {
    if (method == 'assist.create') {
      final result = Completer<Obj>();
      pending.add(result);
      return result.future;
    }
    return super.call(method, params);
  }

  void codeAt(int index, String digits) {
    pending[index].complete({
      'code': digits,
      'expires_at': DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 5))
          .toIso8601String(),
    });
  }
}

void main() {
  testWidgets(
    'Guest reconnect keeps identity and access policy, discards cached and in-flight codes, and enables a fresh issue',
    (t) async {
      final node = _DelayedCodeNode();
      final d = DeskController(
        initial: NodeConfig(bidirectional: true, name: '访客设备'),
        starter: (_) async => node,
      );
      final clipboard = <Object?>[];
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (m) async {
        if (m.method == 'Clipboard.setData') clipboard.add(m.arguments);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.pumpWidget(DeskApp(controller: d));
      await t.pumpAndSettle();
      addTearDown(() async {
        await t.pumpWidget(const SizedBox.shrink());
        d.dispose();
        await t.pump();
      });
      final identity = d.identity;
      final shared = AssistanceState.of(d);
      final initial = shared.issue();
      node.codeAt(0, '11112222');
      await initial;
      await t.tap(find.byKey(const Key('open-assist')));
      await t.pumpAndSettle();
      expect(find.text('11112222'), findsOneWidget);
      final retiring = expectLater(
        shared.issue(replace: true),
        throwsA(isA<RpcFailure>()),
      );
      final obsoleteCopy = expectLater(
        shared.copy(),
        throwsA(isA<RpcFailure>()),
      );
      node.stream.add(const NodeEvent('guest.reconnecting', {}));
      await t.pump();
      await retiring;
      await obsoleteCopy;
      expect(identical(d.identity, identity), isTrue);
      expect(d.allowIncoming, isTrue);
      expect(d.signalingOnline, isFalse);
      expect(shared.live, isFalse);
      expect(shared.code, isNull);
      expect(find.text('11112222'), findsNothing);
      expect(find.text('协助服务正在重连…'), findsOneWidget);
      final generate = find.byKey(const Key('assist-generate'));
      expect(t.widget<FilledButton>(generate).onPressed, isNull);
      await expectLater(shared.issue(), throwsA(isA<RpcFailure>()));
      await expectLater(
        d.call('assist.create', {
          'scopes': ['view'],
        }),
        throwsA(isA<RpcFailure>()),
      );
      expect(node.pending, hasLength(2));
      await t.tap(find.byKey(const Key('sidebar-local-device')));
      await t.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('协助服务正在重连…'),
        ),
        findsOneWidget,
      );
      expect(
        t.widget<TextButton>(find.byKey(const Key('home-copy-code'))).onPressed,
        isNull,
      );
      node.stream.add(const NodeEvent('guest.reconnected', {}));
      await t.pumpAndSettle();
      expect(d.signalingOnline, isTrue);
      expect(shared.code, isNull);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('访客在线 · 每次访问都需你允许'),
        ),
        findsOneWidget,
      );
      await t.tap(find.widgetWithText(TextButton, '完成'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('open-assist')));
      await t.pumpAndSettle();
      expect(t.widget<FilledButton>(generate).onPressed, isNotNull);
      await t.ensureVisible(generate);
      await t.tap(generate);
      await t.pump();
      node.codeAt(2, '33334444');
      await t.pump();
      node.codeAt(1, '99990000');
      await t.pump();
      expect(shared.code, '33334444');
      expect(find.text('33334444'), findsOneWidget);
      expect(find.text('99990000'), findsNothing);
      expect(clipboard, isEmpty);
    },
  );

  test(
    'Retired guest and account events cannot mark a signed-in account offline',
    () async {
      final guest = FakeNode(), account = FakeNode();
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (c) async => c.renderMedia ? account : guest,
      );
      addTearDown(d.dispose);
      await d.startGuest();
      guest.stream.add(const NodeEvent('guest.reconnecting', {}));
      expect(d.signalingOnline, isFalse);
      await d.login();
      expect(d.signedIn, isTrue);
      expect(d.signalingOnline, isTrue);
      account.stream.add(const NodeEvent('guest.reconnecting', {}));
      expect(d.guestReconnecting, isFalse);
    },
  );
}
