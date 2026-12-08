import 'package:remote_desktop/ui/file_browser.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/devices.dart';
import 'package:remote_desktop/ui/session.dart';
import 'package:remote_desktop/ui/settings.dart';

class FakeNode implements NodeTransport {
  FakeNode({
    this.registrationError,
    this.incomingEnabled = true,
    Map<String, String>? pairings,
  }) : pairings = pairings ?? {};
  final Map<String, String> pairings;
  bool incomingEnabled;
  Set<String>? sessionApproved, sessionEffective;
  String approval = 'auto';
  bool gamepadAuto = true;
  List<String> accountCapabilities = ['files', 'ports', 'seamless'];
  List<String> autoScopes = ['view', 'audio', 'input'];
  final RpcFailure? registrationError;
  String? failAction, closeReason;
  final stream = StreamController<NodeEvent>.broadcast(sync: true);
  final calls = <(String, Obj)>[];
  static const local = '00000000-0000-4000-8000-000000000001',
      peer = '00000000-0000-4000-8000-000000000002';
  @override
  List<String> get diagnostics => [];
  @override
  Stream<NodeEvent> get events => stream.stream;
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    calls.add((method, params));
    if (method == failAction) {
      throw RpcFailure(
        'FORBIDDEN',
        'peer closed or declined $local ${'R' * 43}',
      );
    }
    if (method == 'disconnect' && closeReason != null) {
      stream.add(
        NodeEvent('session.closed', {
          'sid': params['sid'],
          'role': 'host',
          'generation': 1,
          'reason': closeReason,
        }),
      );
    }
    if (method == 'account.register' && registrationError != null) {
      throw registrationError!;
    }
    if (method == 'approve') {
      sessionApproved = Set<String>.from(params['scopes']);
      sessionEffective = {...sessionApproved!};
    }
    if (method == 'session.permissions.get' ||
        method == 'session.permissions.set') {
      final approved = sessionApproved ?? autoScopes.toSet(),
          effective = sessionEffective ?? {...approved};
      for (final group in ['input', 'clipboard', 'file']) {
        if (params[group] case final bool enabled) {
          final eligible = approved.where(
            (s) => s == group || s.startsWith('$group.'),
          );
          if (eligible.isEmpty) throw const RpcFailure('FORBIDDEN', '未获授权');
          if (enabled) {
            effective.addAll(eligible);
          } else {
            effective.removeAll(eligible);
          }
        }
      }
      sessionEffective = effective;
      return {
        'sid': params['sid'],
        'generation': 1,
        'approved_scopes': approved.toList(),
        'effective_scopes': effective.toList(),
      };
    }
    if (method == 'incoming.set') {
      if (params['gamepad_auto'] case final bool value) gamepadAuto = value;
      if (params['account_capabilities'] case final List values) {
        accountCapabilities = List<String>.from(values);
      }
      if (params['enabled'] case final bool value) incomingEnabled = value;
      if (params['same_account_approval'] case final String value) {
        approval = value;
      }
      if (params['auto_scopes'] case final List values) {
        autoScopes = List<String>.from(values);
      }
    }
    return switch (method) {
      'guest.start' => {
        'device_id': '00000000-0000-4000-8000-000000000009',
        'public_key': 'G' * 43,
        'guest': true,
        'mode': 'guest',
        'incoming_enabled': incomingEnabled,
        'same_account_approval': 'ask',
        'auto_scopes': ['view'],
      },
      'login' => {
        'device_id': local,
        'public_key': 'A' * 43,
        'mode': 'bidirectional',
        'incoming_enabled': incomingEnabled,
        'same_account_approval': approval,
        'auto_scopes': autoScopes,
        'account_capabilities': accountCapabilities,
        'gamepad_auto': gamepadAuto,
      },
      'incoming.set' || 'incoming.get' => {
        'enabled': incomingEnabled,
        'same_account_approval': approval,
        'auto_scopes': autoScopes,
        'account_capabilities': accountCapabilities,
        'gamepad_auto': gamepadAuto,
      },
      'pairings.list' => {
        'pairings': [
          for (final e in pairings.entries)
            {'device_id': e.key, 'public_key': e.value},
        ],
      },
      'pairings.forget' => {
        'forgotten':
            pairings[params['device_id']] == params['expected_key'] &&
            pairings.remove(params['device_id']) != null,
      },
      'devices.list' => {
        'devices': [
          {
            'device_id': peer,
            'platform': 'macos',
            'display_name': 'Studio Mac',
            'public_key': base64UrlEncode(List.filled(32, 65))
                .replaceAll('=', ''),
            'presence': 'online',
          },
        ],
      },
      'connect' => {'sid': 'session', 'role': 'viewer'},
      'approve' => {'sid': params['sid'], 'role': 'host'},
      'network.diagnose' => {
        'control_ok': true,
        'control_ms': 37,
        'stun': [
          {'ok': true, 'rtt_ms': 24},
          {'ok': false},
        ],
        'regions': [
          {'region': 'local', 'healthy': true},
          {'region': 'other', 'healthy': false},
        ],
      },
      'assist.create' => {
        'code': '01234567',
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 5))
            .toIso8601String(),
      },
      _ => {},
    };
  }

  @override
  Future<void> close() async {
    await stream.close();
  }
}

void main() {
  Future<(FakeNode, DeskController)> mount(
    WidgetTester t, {
    bool host = false,
    Size size = const Size(1130, 760),
  }) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final node = FakeNode();
    final d = DeskController(
      starter: (config) async => config.renderMedia ? node : FakeNode(),
      initial: NodeConfig(
        host: host,
        bidirectional: !host,
        name: 'Local Mac',
        email: 'me@example.test',
        password: 'examplepassword123',
      ),
    );
    await t.pumpWidget(DeskApp(controller: d));
    await t.pumpAndSettle();
    return (node, d);
  }

  Future<void> clean(WidgetTester t, DeskController d) async {
    await t.pumpWidget(const SizedBox.shrink());
    d.dispose();
    await t.pump();
  }

  for (final accept in [false, true]) {
    testWidgets('an occupied desktop retries only after confirmation: $accept', (t) async {
      final (n, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(d.signedIn, isTrue);
      const nonce = '5ba51b08-e89e-45fc-baf0-24142bffd6f6';
      final decision = Completer<bool>();
      var prompts = 0;
      await d.connect(device: FakeNode.peer, grants: {'view', 'input'},
        mode: 'builtin.rtc', fallback: false, platform: 'macos',
        confirmHandoff: () { prompts++; return decision.future; });
      List<(String, Obj)> connecting() =>
          n.calls.where((c) => c.$1 == 'connect').toList();
      expect(connecting(), hasLength(1));
      n.stream.add(const NodeEvent('session.closed', {
        'sid': 'obsolete', 'generation': 1, 'role': 'viewer',
        'reason': 'occupied', 'handoff_nonce': nonce,
      }));
      expect(prompts, 0);
      n.stream.add(const NodeEvent('session.closed', {
        'sid': 'session', 'generation': 1, 'role': 'viewer',
        'reason': 'occupied', 'handoff_nonce': nonce,
      }));
      await t.pump();
      expect(prompts, 1);
      expect(connecting(), hasLength(1));
      decision.complete(accept);
      await t.pump();
      expect(connecting(), hasLength(accept ? 2 : 1));
      if (accept) expect(connecting().last.$2['handoff_nonce'], nonce);
      expect(connecting().first.$2.containsKey('handoff_nonce'), isFalse);
      await clean(t, d);
    });
  }

  testWidgets(
    'Local device is in the footer and both device toolbars keep only settings',
    (t) async {
      final (_, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('nav-all-devices')));
      await t.pumpAndSettle();
      final footer = find.byKey(const Key('sidebar-local-device'));
      final toggle = find.byKey(const Key('host-mode-toggle'));
      expect(footer, findsOneWidget);
      expect(
        t.getCenter(toggle).dy - t.getCenter(footer).dy,
        inInclusiveRange(0, 80),
      );
      expect(find.byKey(const Key('home-copy-code')), findsNothing);
      void uniqueActions() {
        expect(find.byTooltip('远程协助'), findsOneWidget);
        expect(find.byIcon(Icons.phonelink_lock_outlined), findsNothing);
        expect(find.byKey(const Key('nav-settings')), findsOneWidget);
      }

      uniqueActions();
      await t.tap(
        find.byKey(const ValueKey('sidebar-device-${FakeNode.peer}')),
      );
      await t.pumpAndSettle();
      uniqueActions();
      await t.tap(footer);
      await t.pumpAndSettle();
      expect(find.byKey(const Key('home-copy-code')), findsOneWidget);
      await clean(t, d);
    },
  );

  testWidgets('Host issues eight digits with selected permissions', (t) async {
    final (node, d) = await mount(t, host: true);
    await t.tap(find.byKey(const Key('account-login')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('login')));
    await t.pumpAndSettle();
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('open-assist')));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('设置协助权限'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilterChip, scopeNames['audio']!));
    await t.tap(find.text('保存'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('assist-submit')));
    await t.pump();
    expect(find.text('01234567'), findsOneWidget);
    expect(find.textContaining('后失效'), findsOneWidget);
    expect(find.text('复制协助码'), findsOneWidget);
    final issued = node.calls.singleWhere((c) => c.$1 == 'assist.create');
    expect(issued.$2['scopes'], ['view', 'input']);
    await t.tap(find.byKey(const Key('nav-all-devices')));
    await t.pumpAndSettle();
    await clean(t, d);
  });

  testWidgets(
    'ordinary same-account control enters the session directly and releases captured input on focus loss',
    (t) async {
      final (node, d) = await mount(t);
      expect(find.text('登录筝序'), findsNothing);
      expect(find.byKey(const Key('account-login')), findsOneWidget);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(find.text('Studio Mac'), findsAtLeastNWidgets(1));
      await t.tap(
        find.byKey(const ValueKey('sidebar-device-${FakeNode.peer}')),
      );
      await t.pumpAndSettle();
      expect(find.text('远程控制'), findsOneWidget);
      expect(node.calls.where((c) => c.$1 == 'connect'), isEmpty);
      await t.tap(find.text('远程控制'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const Key('pinned-key')), findsNothing);
      expect(find.byKey(const Key('confirm-fingerprint')), findsNothing);
      final request = node.calls.singleWhere((x) => x.$1 == 'connect').$2;
      expect(request['peer_id'], FakeNode.peer);
      expect(request['scopes'], unorderedEquals(['view', 'audio', 'input']));
      node.stream.add(
        const NodeEvent('session.ready', {
          'role': 'viewer',
          'sid': 'session',
          'generation': 1,
          'path': {'badge': 'LAN', 'local_type': 'host', 'remote_type': 'host'},
        }),
      );
      await t.pump();
      expect(find.text('LAN'), findsOneWidget);
      const launcher = Key('session-open-controls');
      const status = Key('session-passive-status');
      const toggle = Key('session-toggle-status');
      expect(find.byKey(status), findsOneWidget);
      expect(find.byKey(const Key('disconnect')), findsNothing);
      await t.tap(find.byKey(launcher));
      await t.pump();
      expect(find.byKey(const Key('disconnect')), findsOneWidget);
      await t.tap(find.byKey(toggle));
      await t.pump();
      expect(find.byKey(status), findsNothing);
      expect(find.byKey(launcher), findsOneWidget);
      await t.tap(find.byKey(launcher));
      await t.pump();
      await t.tap(find.byKey(toggle));
      await t.pump();
      expect(find.byKey(status), findsOneWidget);
      expect(find.byKey(const Key('disconnect')), findsNothing);
      await t.tap(find.text('正在接收画面'));
      await t.pump();
      expect(node.calls.where((p) => p.$1 == 'input.button'), isEmpty);
      node.stream.add(
        const NodeEvent('session.stats', {
          'sid': 'session',
          'video': {'frames': 1, 'width': 1920, 'height': 1080},
        }),
      );
      await t.pump();
      final center = t.getCenter(find.text('正在接收画面'));
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: center);
      await mouse.down(center);
      await mouse.moveBy(const Offset(50, 20));
      await t.pump(const Duration(milliseconds: 20));
      await mouse.up();
      final changes = node.calls
          .where((c) => ['input.absolute', 'input.button'].contains(c.$1))
          .toList();
      expect(changes.first.$1, 'input.absolute');
      expect(changes[1].$2['button'], 'left');
      expect(changes[1].$2['down'], true);
      expect(changes.last.$2['down'], false);
      expect(changes[2].$2['x'], greaterThan(changes.first.$2['x']));
      await t.sendEventToBinding(
        PointerScrollEvent(position: center, scrollDelta: const Offset(0, 40)),
      );
      expect(node.calls.last.$1, 'input.wheel');
      expect(node.calls.last.$2['dy'], 2);
      await mouse.removePointer();
      final trackpad = await t.createGesture(kind: PointerDeviceKind.trackpad);
      await trackpad.panZoomStart(center);
      await trackpad.panZoomUpdate(center, pan: const Offset(0, -60));
      await trackpad.panZoomEnd();
      expect(node.calls.last.$1, 'input.wheel');
      expect(node.calls.last.$2['dy'], 3);
      await t.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await t.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      expect(
        node.calls.where((c) => c.$1 == 'input.key').map((c) => c.$2['down']),
        [true, false],
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pump();
      expect(
        node.calls.lastWhere((x) => x.$1 == 'input.state').$2['keys'],
        isEmpty,
      );
      node.stream.add(
        const NodeEvent('session.closed', {
          'sid': 'session',
          'role': 'viewer',
          'reason': 'user',
        }),
      );
      await t.pump();
      expect(d.ready, false);
      node.stream.add(
        const NodeEvent('media.preview', {
          'sid': 'session',
          'generation': 1,
          'frame_id': 13,
          'data': 'AAAA',
        }),
      );
      expect(d.preview.value, isNull);
      await clean(t, d);
    },
  );
  testWidgets(
    'compact shell keeps device and assistance actions accessible without exposing identity',
    (t) async {
      final (node, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      t.view.physicalSize = const Size(760, 610);
      await t.pumpAndSettle();
      expect(find.text(FakeNode.local), findsNothing);
      expect(find.text('A' * 43), findsNothing);
      expect(find.text('Studio Mac'), findsAtLeastNWidgets(1));
      expect(find.byTooltip('传文件'), findsOneWidget);
      await t.tap(find.byKey(const Key('open-assist')));
      await t.pumpAndSettle();
      expect(find.text('允许他人协助本机'), findsOneWidget);
      expect(find.text('远程协助他人'), findsOneWidget);
      await t.ensureVisible(find.byKey(const Key('assist-digits')));
      await t.enterText(find.byKey(const Key('assist-digits')), '12x3');
      await t.pump();
      expect(
        t
            .widget<TextField>(find.byKey(const Key('assist-digits')))
            .controller
            ?.text,
        '123',
      );
      expect(node.calls.where((x) => x.$1 == 'assist.redeem'), isEmpty);
      expect(t.takeException(), isNull);
      await clean(t, d);
    },
  );

  testWidgets(
    'one signed-in device controls incoming approval separately from its outgoing session',
    (t) async {
      t.view.physicalSize = const Size(1150, 750);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final h = FakeNode();
      var launches = 0;
      final d = DeskController(
        initial: NodeConfig.local(
          macOS: false,
          environment: {
            'RD_UI_EMAIL': 'me@example.test',
            'RD_UI_NAME': 'Local Mac',
            'RD_UI_PASSWORD': 'password1234',
            'RD_UI_SOURCE': 'synthetic',
            'RD_UI_INPUT_BACKEND': 'echo',
          },
        ),
        starter: (config) async {
          if (!config.renderMedia) return FakeNode();
          launches++;
          return h;
        },
      );
      await t.pumpWidget(DeskApp(controller: d));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      final identity = d.identity;
      expect(d.accountCapabilities, {'files', 'ports', 'seamless'});
      await d.setIncomingPolicy(capabilities: {'files', 'seamless'});
      expect(h.accountCapabilities, unorderedEquals(['files', 'seamless']));
      expect(d.accountCapabilities, {'files', 'seamless'});
      expect(d.allowIncoming, true);
      await d.setIncomingPolicy(gamepad: false);
      expect(d.gamepadAuto, false);
      expect(h.gamepadAuto, false);
      expect(d.isSessionHost, false);
      Future<void> toggle(String button) async {
        await t.tap(find.byKey(const Key('host-mode-toggle')));
        await t.pumpAndSettle();
        await t.tap(find.text(button));
        await t.pumpAndSettle();
      }

      await toggle('取消');
      expect(
        h.calls.where(
          (c) => c.$1 == 'incoming.set' && c.$2.containsKey('enabled'),
        ),
        isEmpty,
      );
      await toggle('关闭访问');
      expect(d.allowIncoming, false);
      final invitation = {
        'sid': 'request',
        'role': 'host',
        'peer_id': FakeNode.peer,
        'scopes': ['view'],
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(seconds: 45))
            .toIso8601String(),
      };
      h.stream.add(NodeEvent('session.invited', invitation));
      await t.pump();
      expect(d.invite, isNull);
      await toggle('允许访问');
      h.stream.add(NodeEvent('session.invited', invitation));
      await t.pumpAndSettle();
      expect(find.text('远程访问请求'), findsOneWidget);
      expect(h.calls.where((v) => v.$1 == 'approve'), isEmpty);
      h.stream.add(
        const NodeEvent('session.invite_cancelled', {
          'sid': 'request',
          'role': 'host',
          'reason': 'cancelled',
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('远程访问请求'), findsNothing);
      await d.setAllowIncoming(false);
      await d.connect(
        device: FakeNode.peer,
        key: 'B' * 43,
        grants: {'view', 'clipboard.write'},
        mode: 'builtin.rtc',
        fallback: false,
      );
      h.stream.add(
        const NodeEvent('session.ready', {
          'sid': 'session',
          'generation': 1,
          'role': 'viewer',
          'path': <String, dynamic>{},
        }),
      );
      expect(d.ready, isTrue);
      expect(d.isSessionHost, isFalse);
      expect(d.canSend('clipboard'), true);
      await d.setAllowIncoming(true);
      await d.setAllowIncoming(false);
      expect(d.sid, 'session');
      expect(d.ready, isTrue);
      expect(identical(d.identity, identity), isTrue);
      expect(launches, 1);
      expect(h.calls.where((c) => c.$1 == 'login'), hasLength(1));
      await d.disconnect();
      await t.pumpAndSettle();
      await d.setAllowIncoming(true);
      h.stream.add(
        NodeEvent('session.invited', {...invitation, 'sid': 'inbound'}),
      );
      await d.connect(
        device: FakeNode.peer,
        key: 'B' * 43,
        grants: {'view', 'clipboard.write'},
        mode: 'builtin.rtc',
        fallback: false,
        approval: 'inbound',
      );
      h.stream.add(
        const NodeEvent('session.ready', {
          'sid': 'inbound',
          'generation': 1,
          'role': 'host',
          'path': <String, dynamic>{},
        }),
      );
      expect(d.isSessionHost, isTrue);
      expect(d.canReceive('clipboard'), true);
      expect(d.canSend('clipboard'), false);
      await d.setAllowIncoming(false);
      expect(d.sid, isNull);
      expect(d.authenticated, isTrue);
      expect(launches, 1);
      await clean(t, d);
    },
  );

  testWidgets(
    'automatic same-account access enters host session while assistance stays pending',
    (t) async {
      final (node, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(d.sameAccountApproval, 'auto');
      expect(d.autoScopes, {'view', 'audio', 'input'});
      await t.tap(find.byKey(const Key('nav-settings')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('incoming-approval-policy')), findsNothing);
      expect(find.text('同账号设备直接连接'), findsOneWidget);
      // Simulate a saved legacy node preference; it must not veto a verified
      // node-initiated same-account connection.
      await d.setIncomingPolicy(approval: 'ask');
      expect(d.sameAccountApproval, 'ask');
      await d.setIncomingPolicy(scopes: {'view', 'input'});
      final request = {
        'sid': 'auto-session',
        'role': 'host',
        'peer_id': FakeNode.peer,
        'peer_key': 'A' * 43,
        'same_account': true,
        'approval_policy': 'auto',
        'scopes': ['view', 'input', 'clipboard.write'],
        'granted_scopes': ['view', 'input'],
      };
      node.stream.add(NodeEvent('session.invited', request));
      expect(d.connecting, isTrue);
      expect(d.invite, isNull);
      expect(d.sid, 'auto-session');
      expect(d.isSessionHost, isTrue);
      expect(d.scopes, {'view', 'input'});
      expect(node.calls.where((c) => c.$1 == 'approve'), isEmpty);
      node.stream.add(
        const NodeEvent('dtls.verified', {
          'sid': 'auto-session',
          'generation': 1,
        }),
      );
      node.stream.add(
        const NodeEvent('session.ready', {
          'sid': 'auto-session',
          'generation': 1,
          'role': 'host',
          'path': <String, dynamic>{},
        }),
      );
      await t.pumpAndSettle();
      expect(d.ready, isTrue);
      expect(find.byType(SessionPage), findsNothing);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byKey(const Key('incoming-panel')), findsOneWidget);
      expect(find.textContaining('Studio Mac · 正在访问本机'), findsOneWidget);
      await t.tap(find.byKey(const Key('incoming-expand')));
      await t.pumpAndSettle();
      final input = find.byKey(const Key('inbound-input'));
      expect(t.widget<FilterChip>(input).selected, true);
      await t.tap(input);
      await t.pumpAndSettle();
      expect(d.scopes, {'view'});
      expect(t.widget<FilterChip>(input).selected, false);
      expect(
        t.widget<FilterChip>(find.byKey(const Key('inbound-file'))).onSelected,
        isNull,
      );
      await t.tap(input);
      await t.pumpAndSettle();
      expect(d.scopes, {'view', 'input'});
      await t.tap(find.byKey(const Key('nav-all-devices')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('incoming-disconnect')), findsOneWidget);
      expect(d.canReceive('clipboard'), isFalse);
      await t.tap(find.byKey(const Key('incoming-disconnect')));
      await t.pump();
      await t.pumpAndSettle();
      node.stream.add(
        NodeEvent('session.invited', {
          ...request,
          'sid': 'invalid',
          'same_account': false,
        }),
      );
      expect(d.sid, isNull);
      expect(node.calls.last.$1, 'disconnect');
      node.stream.add(
        NodeEvent('session.invited', {
          ...request,
          'sid': 'human',
          'same_account': false,
          'approval_policy': 'ask',
          'grant_id': 'once',
          'expires_at': DateTime.now()
              .toUtc()
              .add(const Duration(minutes: 1))
              .toIso8601String(),
        }),
      );
      await t.pumpAndSettle();
      expect(d.invite?['sid'], 'human');
      expect(d.ready, isFalse);
      expect(node.calls.where((c) => c.$1 == 'approve'), isEmpty);
      await clean(t, d);
    },
  );

  test(
    'legacy node asks auto-approve only verified same-account allowed scopes',
    () async {
      final node = FakeNode()..approval = 'ask';
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (_) async => node,
      );
      addTearDown(d.dispose);
      await d.login();
      node.stream.add(
        const NodeEvent('session.invited', {
          'sid': 'old-same-account',
          'role': 'host',
          'peer_id': FakeNode.peer,
          'peer_key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          'same_account': true,
          'approval_policy': 'ask',
          'scopes': ['view', 'input', 'file.write'],
        }),
      );
      await Future<void>.delayed(Duration.zero);
      expect(d.invite, isNull);
      expect(d.sid, 'old-same-account');
      final approval = node.calls.singleWhere((c) => c.$1 == 'approve').$2;
      expect((approval['scopes'] as List).toSet(), {'view', 'input'});
    },
  );

  testWidgets(
    'a verified same-account seamless invite never opens the approval dialog',
    (t) async {
      final (node, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      await d.setIncomingPolicy(scopes: {'view'});
      node.stream.add(
        const NodeEvent('session.invited', {
          'sid': 'account-window-only',
          'generation': 1,
          'role': 'host',
          'peer_id': FakeNode.peer,
          'peer_key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          'same_account': true,
          'approval_policy': 'ask',
          'capability': 'seamless',
          'scopes': ['seamless', 'input'],
        }),
      );
      await t.pumpAndSettle();
      final tool = d.deviceTool(FakeNode.peer, 'seamless');
      expect(d.invite, isNull);
      expect(tool.invite, isNull);
      expect(find.byType(PairDialog), findsNothing);
      final approval = node.calls.singleWhere((c) => c.$1 == 'approve').$2;
      expect(approval['sid'], 'account-window-only');
      expect(approval['scopes'], ['seamless']);
      await clean(t, d);
    },
  );

  test('missing dedicated account approval metadata does not prompt or grant access', () async {
    final node = FakeNode();
    final d = DeskController(
      initial: NodeConfig(bidirectional: true),
      starter: (_) async => node,
    );
    addTearDown(d.dispose);
    await d.login();
    node.stream.add(
      const NodeEvent('session.invited', {
        'sid': 'unknown-tool-approval',
        'generation': 1,
        'role': 'host',
        'peer_id': FakeNode.peer,
        'peer_key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'same_account': true,
        'capability': 'seamless',
        'scopes': ['seamless', 'input'],
      }),
    );
    await Future<void>.delayed(Duration.zero);
    final tool = d.deviceTool(FakeNode.peer, 'seamless');
    expect(tool.invite, isNull);
    expect(tool.sid, isNull);
    expect(node.calls.where((c) => c.$1 == 'approve'), isEmpty);
    expect(node.calls.where((c) => c.$1 == 'decline').single.$2, {
      'sid': 'unknown-tool-approval',
    });
  });

  test(
    'tool window preserves only the matching session close reason',
    () async {
      final node = FakeNode();
      final d = DeskController(
        initial: NodeConfig(bidirectional: true),
        starter: (_) async => node,
      );
      addTearDown(d.dispose);
      await d.login();
      final tool = d.deviceTool(FakeNode.peer, 'seamless');
      await tool.connect(
        device: FakeNode.peer,
        grants: {'seamless', 'input'},
        platform: 'macos',
        mode: 'builtin.rtc',
        fallback: false,
        capability: 'seamless',
      );
      final attempt = tool.sessionAttempt;
      node.stream.add(
        const NodeEvent('session.closed', {
          'sid': 'session',
          'generation': 1,
          'role': 'viewer',
          'reason': 'peer offline',
          'detail': 'secret do not display',
        }),
      );
      expect(tool.sid, isNull);
      expect(
        tool.toolEndMessage(attempt, FakeNode.peer, 'seamless'),
        '对方设备已离线',
      );
      expect(
        tool.toolEndMessage(attempt + 1, FakeNode.peer, 'seamless'),
        isNull,
      );
      expect(tool.toolEndMessage(attempt, FakeNode.peer, 'terminal'), isNull);
      expect(tool.toolEndMessage(attempt, FakeNode.local, 'seamless'), isNull);
      expect(d.toolEndMessage(attempt, FakeNode.peer, 'seamless'), isNull);
    },
  );

  test('dedicated terminal is direct but a legacy capture-shaped request is not upgraded', () async {
    final node = FakeNode()..approval = 'ask';
    final d = DeskController(
      initial: NodeConfig(bidirectional: true),
      starter: (_) async => node,
    );
    addTearDown(d.dispose);
    await d.login();
    const request = {
      'role': 'host',
      'peer_id': FakeNode.peer,
      'peer_key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      'same_account': true,
      'approval_policy': 'ask',
    };
    node.stream.add(
      const NodeEvent('session.invited', {
        'sid': 'terminal-off',
        'capability': 'terminal',
        'scopes': ['terminal'],
        ...request,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(d.invite, isNull);
    expect(node.calls.where((c) => c.$1 == 'approve'), isEmpty);
    expect(node.calls.last.$1, 'decline');
    expect(node.calls.last.$2, {'sid': 'terminal-off'});
    await d.setIncomingPolicy(
      capabilities: {...d.accountCapabilities, 'terminal'},
    );
    node.stream.add(
      const NodeEvent('session.invited', {
        'sid': 'terminal-legacy',
        'scopes': ['view', 'terminal'],
        ...request,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(d.invite, isNull);
    expect(node.calls.where((c) => c.$1 == 'approve'), isEmpty);
    expect(node.calls.last.$1, 'decline');
    node.stream.add(
      const NodeEvent('session.invited', {
        'sid': 'terminal-on',
        'capability': 'terminal',
        'scopes': ['terminal'],
        ...request,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    final terminal = d.deviceTool(FakeNode.peer, 'terminal');
    expect(terminal.invite, isNull);
    expect(terminal.sid, 'terminal-on');
    final approval = node.calls.singleWhere((c) => c.$1 == 'approve').$2;
    expect((approval['scopes'] as List).toSet(), {'terminal'});
  });

  test('pinned device mismatch is blocked across login and forgetting requires the exact stored key', () async {
    final store = {FakeNode.peer: 'A' * 43};
    final d = DeskController(
      initial: NodeConfig(bidirectional: true),
      starter: (_) async => FakeNode(pairings: store),
    );
    addTearDown(d.dispose);
    await d.login();
    expect(d.paired(FakeNode.peer), 'A' * 43);
    await expectLater(
      d.connect(
        device: FakeNode.peer,
        key: 'B' * 43,
        grants: {'view'},
        mode: 'builtin.rtc',
        fallback: false,
      ),
      throwsA(
        isA<RpcFailure>().having((e) => e.code, 'code', 'IDENTITY_MISMATCH'),
      ),
    );
    expect(d.sid, isNull);
    await d.logout();
    await d.login();
    expect(d.paired(FakeNode.peer), 'A' * 43);
    store[FakeNode.peer] = 'C' * 43;
    await expectLater(
      d.forgetPairing(FakeNode.peer),
      throwsA(isA<RpcFailure>()),
    );
    expect(store[FakeNode.peer], 'C' * 43);
    await d.logout();
    await d.login();
    await d.forgetPairing(FakeNode.peer);
    expect(d.paired(FakeNode.peer), isNull);
    expect(store, isEmpty);
  });
  testWidgets(
    'registration handles a closed server and returns to sign-in after creation',
    (t) async {
      t.view.physicalSize = const Size(1100, 740);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final sessions = <(NodeConfig, FakeNode)>[];
      final d = DeskController(
        initial: NodeConfig(
          host: true,
          name: 'Studio',
          source: 'synthetic',
          inputBackend: 'echo',
        ),
        starter: (c) async {
          final n = FakeNode(
            registrationError: sessions.length == 1
                ? const RpcFailure('FORBIDDEN', 'denied')
                : null,
          );
          sessions.add((c, n));
          return n;
        },
      );
      await t.pumpWidget(DeskApp(controller: d));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('open-registration')));
      await t.pumpAndSettle();
      await t.enterText(
        find.byKey(const Key('register-email')),
        'new@example.test',
      );
      await t.enterText(find.byKey(const Key('register-password')), 'short');
      await t.tap(find.byKey(const Key('submit-registration')));
      await t.pumpAndSettle();
      expect(find.text('密码需为 12 至 256 个字符'), findsOneWidget);
      expect(sessions.single.$2.calls.single.$1, 'account.registration_policy');
      await t.enterText(
        find.byKey(const Key('register-password')),
        'local-example-pwd',
      );
      await t.tap(find.byKey(const Key('submit-registration')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(find.textContaining('服务器未开放注册'), findsOneWidget);
      expect(sessions.last.$2.calls.single.$2, isNot(contains('invite_code')));
      await t.enterText(
        find.byKey(const Key('register-invite')),
        'valid-invite',
      );
      await t.tap(find.byKey(const Key('submit-registration')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('open-registration')), findsOneWidget);
      expect(find.byKey(const Key('submit-registration')), findsNothing);
      expect(
        t
            .widget<TextFormField>(find.byKey(const Key('email')))
            .controller!
            .text,
        'new@example.test',
      );
      expect(
        t
            .widget<TextFormField>(find.byKey(const Key('password')))
            .controller!
            .text,
        isEmpty,
      );
      expect(d.authenticated, isFalse);
      expect(sessions.expand((s) => s.$2.calls).map((c) => c.$1), [
        'account.registration_policy',
        'account.register',
        'account.register',
      ]);
      expect(sessions.last.$2.calls.single.$2['invite_code'], 'valid-invite');
      expect(sessions.every((s) => !s.$1.host && s.$2.stream.isClosed), isTrue);
      await clean(t, d);
    },
  );

  testWidgets('host shows approval only for invited scopes and can decline', (
    t,
  ) async {
    final (node, d) = await mount(t, host: true);
    await t.tap(find.byKey(const Key('account-login')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('login')));
    await t.pumpAndSettle();
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pumpAndSettle();
    node.stream.add(
      NodeEvent('session.invited', {
        'sid': 'requested',
        'peer_id': FakeNode.peer,
        'scopes': ['view', 'audio'],
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(seconds: 58))
            .toIso8601String(),
      }),
    );
    await t.pump();
    await t.pumpAndSettle();
    expect(find.text('远程访问请求'), findsOneWidget);
    expect(find.text('键盘与鼠标'), findsNothing);
    await t.tap(find.text('拒绝'));
    await t.pumpAndSettle();
    expect(node.calls.last.$1, 'decline');
    expect(node.calls.last.$2, {'sid': 'requested'});
    expect(d.invite, isNull);
    await clean(t, d);
  });
  testWidgets('file dock requests access for the selected online device', (
    t,
  ) async {
    final (node, d) = await mount(t);
    await t.tap(find.byKey(const Key('account-login')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('login')));
    await t.pumpAndSettle();
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('sidebar-device-${FakeNode.peer}')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('device-files')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    final req = node.calls.singleWhere((c) => c.$1 == 'connect').$2;
    expect(req['peer_id'], FakeNode.peer);
    expect(req['scopes'], unorderedEquals(['file.read', 'file.write']));
    expect(req['capability'], 'files');
    expect(find.textContaining('正在连接'), findsWidgets);
    expect(find.byType(SessionPage), findsNothing);
    node.stream.add(
      const NodeEvent('session.ready', {
        'sid': 'session',
        'role': 'viewer',
        'capability': 'files',
        'extensions': ['files'],
        'scopes': ['file.read', 'file.write'],
        'path': {'badge': 'LAN'},
      }),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byType(FileBrowser), findsOneWidget);
    expect(find.byType(SessionPage), findsNothing);
    await clean(t, d);
  });

  testWidgets(
    'settings shows measured latency and region health only after the user starts diagnostics',
    (t) async {
      final (node, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('nav-settings')));
      await t.pumpAndSettle();
      final list = find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(Scrollable),
          )
          .first;
      await t.scrollUntilVisible(find.text('开始测试'), 240, scrollable: list);
      await t.pumpAndSettle();
      expect(find.text('未测量'), findsNWidgets(3));
      expect(node.calls.where((x) => x.$1 == 'network.diagnose'), isEmpty);
      await t.tap(find.text('开始测试'));
      await t.pumpAndSettle();
      expect(node.calls.where((x) => x.$1 == 'network.diagnose'), hasLength(1));
      expect(find.text('37 ms'), findsOneWidget);
      expect(find.text('24 ms'), findsOneWidget);
      expect(find.text('1 / 2'), findsOneWidget);
      expect(find.text('未建立会话'), findsOneWidget);
      await clean(t, d);
    },
  );

  testWidgets(
    'native incoming panel acknowledges the matching session and rejects stale commands',
    (t) async {
      const channel = MethodChannel('dev.remotedesktop/incoming-panel');
      final messenger = t.binding.defaultBinaryMessenger;
      final native = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        native.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final (node, d) = await mount(t);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('login')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      const sid = 'first-inbound';
      node.stream.add(
        const NodeEvent('session.invited', {
          'sid': sid,
          'role': 'host',
          'peer_id': FakeNode.peer,
          'peer_name': '剪辑工作站',
          'same_account': true,
          'approval_policy': 'auto',
          'granted_scopes': ['view', 'audio', 'input'],
          'scopes': ['view', 'audio', 'input'],
        }),
      );
      node.stream.add(
        const NodeEvent('session.ready', {
          'sid': sid,
          'generation': 1,
          'role': 'host',
          'scopes': ['view', 'audio', 'input'],
          'path': {'badge': 'LAN'},
        }),
      );
      await t.pumpAndSettle();
      final state =
          native.lastWhere((e) => e.method == 'update').arguments as Map;
      expect(state['peer_name'], '剪辑工作站');
      expect(state['path'], 'LAN');
      expect(state['started_at_ms'], greaterThan(0));
      expect(state['controls']['file']['available'], false);
      expect(state['controls']['input']['enabled'], true);
      expect(find.byKey(const Key('incoming-expand')), findsNothing);
      expect(find.byKey(const Key('nav-all-devices')), findsOneWidget);
      Future<Map> send(
        String id,
        String op, {
        int gen = 1,
        bool? enabled,
      }) async {
        final data = await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(
            MethodCall('action', {
              'sid': id,
              'generation': gen,
              'action': op,
              'enabled': ?enabled,
            }),
          ),
          null,
        );
        return channel.codec.decodeEnvelope(data!) as Map;
      }

      await t.tap(find.byTooltip('共享工具'));
      await t.pumpAndSettle();
      await t.tap(find.text('展开本场访问权限'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('inbound-input')), findsOneWidget);
      node.failAction = 'session.permissions.set';
      final failed = await send(sid, 'input', enabled: false);
      expect(failed['ok'], false);
      expect(failed['error'], '此次访问未获允许，请检查本机权限。');
      node.failAction = null;
      expect((await send('old', 'disconnect'))['ok'], false);
      expect((await send(sid, 'disconnect', gen: 2))['ok'], false);
      expect((await send(sid, 'file', enabled: true))['ok'], false);
      expect(
        (await send(
          sid,
          'input',
          enabled: false,
        ))['state']['controls']['input']['enabled'],
        false,
      );
      expect(d.scopes.contains('input'), false);
      expect((await send(sid, 'disconnect'))['ok'], true);
      await t.pumpAndSettle();
      expect(native.lastWhere((e) => e.method == 'hide').arguments, {
        'sid': sid,
        'generation': 1,
      });
      expect((await send(sid, 'input', enabled: true))['ok'], false);
      expect(find.byKey(const Key('nav-all-devices')), findsOneWidget);
      await clean(t, d);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    '720x565 keyboard-only visit keeps the workspace usable and hides transport identifiers',
    (t) async {
      const sid = '00000000-0000-4000-8000-000000000041';
      const visitor = '00000000-0000-4000-8000-000000000099';
      final key = 'R' * 43;
      final native = defaultTargetPlatform == TargetPlatform.macOS;
      const channel = MethodChannel('dev.remotedesktop/incoming-panel');
      final calls = <MethodCall>[];
      if (native) {
        final messenger = t.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      final (node, d) = await mount(t, size: const Size(720, 565));
      addTearDown(() async {
        await clean(t, d);
      });

      void noInternals() {
        final copy = [
          for (final w in t.widgetList<Text>(find.byType(Text)))
            w.data ?? w.textSpan?.toPlainText() ?? '',
          for (final w in t.widgetList<SelectableText>(
            find.byType(SelectableText),
          ))
            w.data ?? w.textSpan?.toPlainText() ?? '',
          for (final w in t.widgetList<Tooltip>(find.byType(Tooltip)))
            w.message ?? '',
          for (final w in t.widgetList<Semantics>(find.byType(Semantics)))
            w.properties.label ?? '',
        ].join('\n');
        for (final s in [
          sid,
          visitor,
          key,
          FakeNode.local,
          FakeNode.peer,
          'A' * 43,
          'peer closed or declined',
          'FORBIDDEN',
          'public_key',
        ]) {
          expect(copy, isNot(contains(s)));
        }
        expect(t.takeException(), isNull);
      }

      Future<void> enter(Finder target) async {
        expect(target, findsOneWidget);
        final element = t.element(target);
        for (var i = 0; i < 90; i++) {
          final focus = FocusManager.instance.primaryFocus?.context;
          var matches = identical(focus, element);
          if (focus != null) {
            focus.visitAncestorElements((e) {
              if (identical(e, element)) {
                matches = true;
                return false;
              }
              return true;
            });
          }
          if (matches) {
            await t.sendKeyEvent(LogicalKeyboardKey.enter);
            await t.pump();
            await t.pump(const Duration(milliseconds: 320));
            return;
          }
          await t.sendKeyEvent(LogicalKeyboardKey.tab);
          await t.pump(const Duration(milliseconds: 25));
        }
        fail('Tab could not reach $target');
      }

      d.error = 'FORBIDDEN $visitor $key';
      d.changed();
      await t.pump();
      noInternals();
      await enter(find.byKey(const Key('account-login')));
      expect(find.text('登录筝序'), findsOneWidget);
      noInternals();
      await enter(find.byKey(const Key('login')));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(find.byTooltip('全部设备'), findsOneWidget);
      await enter(find.byKey(const Key('open-assist')));
      expect(find.text('允许他人协助本机'), findsOneWidget);
      noInternals();
      await enter(find.byKey(const Key('nav-all-devices')));
      expect(
        find.descendant(
          of: find.byType(DevicesPage),
          matching: find.text('Studio Mac'),
        ),
        findsOneWidget,
      );
      noInternals();

      node.stream.add(
        NodeEvent('session.invited', {
          'sid': sid,
          'role': 'host',
          'peer_id': visitor,
          'peer_key': key,
          'peer_name': '演示支持站',
          'grant_id': 'grant-test-only',
          'approval_policy': 'ask',
          'same_account': false,
          'scopes': ['view', 'input'],
          'expires_at': DateTime.now()
              .toUtc()
              .add(const Duration(minutes: 2))
              .toIso8601String(),
        }),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('演示支持站'), findsOneWidget);
      expect(find.text('远程访问请求'), findsOneWidget);
      noInternals();
      await enter(find.byKey(const Key('pair-submit')));
      node.stream.add(
        const NodeEvent('session.ready', {
          'sid': sid,
          'role': 'host',
          'generation': 1,
          'path': {'badge': 'P2P'},
          'scopes': ['view', 'input'],
        }),
      );
      await t.pumpAndSettle();
      expect(find.byType(SessionPage), findsNothing);
      expect(find.byKey(const Key('inbound-input')), findsNothing);
      if (native) {
        expect(
          calls.lastWhere((c) => c.method == 'update').arguments['path'],
          'P2P',
        );
      } else {
        expect(find.text('P2P'), findsOneWidget);
      }
      expect(find.textContaining('演示支持站 · 正在访问本机'), findsOneWidget);
      final disconnect = find.byKey(const Key('incoming-disconnect'));
      expect(t.getRect(disconnect).bottom, lessThanOrEqualTo(565));
      noInternals();
      await enter(find.byKey(const Key('incoming-tools')));
      final expandNative = find.byKey(const Key('incoming-native-expand'));
      if (native) {
        expect(find.text('展开屏幕角落的来访浮窗'), findsOneWidget);
        await enter(expandNative);
        expect(calls.singleWhere((c) => c.method == 'expand').arguments, {
          'sid': sid,
          'generation': 1,
        });
      } else {
        expect(expandNative, findsNothing);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
      }
      Future<void> toggleLocal() async {
        if (native) {
          await enter(find.byKey(const Key('incoming-tools')));
          await enter(find.byKey(const Key('incoming-local-permissions')));
        } else {
          await enter(find.byKey(const Key('incoming-expand')));
        }
      }

      await toggleLocal();
      expect(
        t.widget<FilterChip>(find.byKey(const Key('inbound-input'))).onSelected,
        isNotNull,
      );
      node.failAction = 'session.permissions.set';
      await enter(find.byKey(const Key('inbound-input')));
      expect(find.text('此次访问未获允许，请检查本机权限。'), findsOneWidget);
      noInternals();
      expect(t.getRect(disconnect).bottom, lessThanOrEqualTo(565));
      await toggleLocal();
      expect(find.byKey(const Key('inbound-input')), findsNothing);
      await enter(find.byKey(const Key('open-assist')));
      expect(find.byKey(const Key('incoming-panel')), findsOneWidget);
      final notices = <String>[];
      final sub = d.notices.stream.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      node.closeReason = 'peer closed or declined';
      await enter(disconnect);
      expect(d.sid, isNull);
      expect(notices, contains('对方已结束或拒绝连接'));
      expect(find.byKey(const Key('incoming-panel')), findsNothing);
      expect(node.calls.where((c) => c.$1 == 'disconnect'), hasLength(1));
      expect(find.text('允许他人协助本机'), findsOneWidget);
      await t.pump(const Duration(seconds: 6));
      await t.pump(const Duration(milliseconds: 400));
      noInternals();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets('presented fires once after image decode and Flutter paint', (
    t,
  ) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
    );
    var reports = 0;
    await t.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PresentedFrame(
          preview: Preview('s', 1, png),
          report: () => reports++,
        ),
      ),
    );
    expect(reports, 0);
    for (var i = 0; i < 40 && reports == 0; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await t.pump();
    }
    expect(reports, 1);
    await t.pump();
    expect(reports, 1);
  });
}
