import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/session.dart';

import 'widget_test.dart' show FakeNode;

Future<(DeskController, FakeNode)> connect() async {
  final node = FakeNode();
  final d = DeskController(
    starter: (_) async => node,
    initial: NodeConfig(bidirectional: true),
  );
  await d.login();
  await d.connect(
    device: FakeNode.peer,
    grants: {'view', 'input'},
    mode: 'builtin.rtc',
    fallback: false,
  );
  return (d, node);
}

void main() {
  testWidgets(
    'HUD geometry stays fixed as samples arrive, fades on idle and expands on hover',
    (t) async {
      t.view.physicalSize = const Size(1280, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final (d, n) = await connect();
      void event(String name, Obj p) => n.stream.add(
        NodeEvent(name, {
          'sid': 'session',
          'role': 'viewer',
          'generation': 1,
          ...p,
        }),
      );
      event('session.ready', {
        'path': <String, dynamic>{},
        'scopes': ['view', 'input'],
      });
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: d,
              builder: (c, _) => SessionPage(d, detached: true),
            ),
          ),
        ),
      );
      final surface = find.byKey(const Key('hud-surface'));
      final measured = t.getRect(surface);
      for (final ms in [0.1, 123.4, null, 17.0]) {
        event('session.stats', {
          'hud': {
            'path': 'lan',
            'capture_delivery_ms': ms,
            'encode_ms': ms,
            'fps': 60,
            'width': 5120,
            'height': 2880,
          },
        });
        await t.pump();
        expect(t.getRect(surface), measured);
      }
      expect(find.textContaining('采集交付', findRichText: true), findsNothing);
      await t.pump(const Duration(seconds: 4));
      await t.pump(const Duration(milliseconds: 220));
      final idle = t.getRect(surface);
      expect(idle.width, lessThan(measured.width));
      expect(
        t.widget<AnimatedOpacity>(find.byKey(const Key('hud-opacity'))).opacity,
        lessThan(.3),
      );
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 600));
      await mouse.moveTo(idle.center);
      await t.pump();
      await t.pump(const Duration(milliseconds: 220));
      expect(t.getRect(surface), measured);
      await t.pump(const Duration(seconds: 4));
      expect(
        t.widget<AnimatedOpacity>(find.byKey(const Key('hud-opacity'))).opacity,
        1,
      );
      await mouse.moveTo(const Offset(2, 600));
      await mouse.removePointer();
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
      await t.pump();
    },
  );

  const screen = '被控端未开启屏幕录制权限，请在被控端授权后重试';
  const input = '被控端未开启辅助功能权限，请在被控端授权后重试';
  const ice = '无法建立点对点连接，请检查网络环境或稍后重试';
  const generic = '远程连接已结束';
  for (final (reason, detail, expected) in <(String, Object?, String)>[
    ('host_screen_permission', null, screen),
    ('Screen Capture unavailable', null, screen),
    ('missing screen permission', null, screen),
    ('host_input_permission', null, input),
    ('missing Accessibility permission', null, input),
    ('ice_failed', null, ice),
    ('legacy', 'ICE/DTLS handshake timed out', ice),
    ('media_capture_failed', 'screen capture failed', '被控端屏幕采集启动失败，请检查显示器或重试'),
    ('format_mismatch', null, '两端未协商出兼容的视频格式'),
    ('unsupported', null, '被控端缺少必要权限或采集条件，请检查被控端屏幕录制与显示器设置'),
    ('user', 'user', generic),
    ('no_code', 'DEBUG', generic),
    ('peer offline', null, '对方设备已离线'),
    ('peer closed or declined', null, '对方已结束或拒绝连接'),
    ('incoming disabled', null, '本机已关闭被控访问'),
    ('expired', null, '访问请求已过期'),
    ('transport', null, '网络连接已中断'),
    ('signaling closed', null, '网络连接已中断'),
    ('unknown', '显示器已断开，请重新连接', '远程连接已结束：显示器已断开，请重新连接'),
    (
      'new_reason',
      'Display was disconnected.',
      '远程连接已结束：Display was disconnected.',
    ),
    ('private', 'token abc123', generic),
    ('path', 'reading /Users/bob/secret', generic),
    ('network', 'dial peer 192.168.1.8', generic),
    ('multiline', 'problem\ninternal message', generic),
    ('code', {'token': 'abc'}, generic),
  ]) {
    test('session.closed communicates $reason', () async {
      final (d, node) = await connect();
      addTearDown(d.dispose);
      final notice = d.notices.stream.first;
      node.stream.add(
        NodeEvent('session.closed', {
          'sid': 'session',
          'role': 'viewer',
          'reason': reason,
          'detail': detail,
        }),
      );
      expect((await notice).text, expected);
      expect(d.sid, isNull);
    });
  }

  testWidgets(
    'view-only notice follows the active session and dismissing it preserves the restriction',
    (t) async {
      const text = '被控端未开启辅助功能权限，当前仅可观看；在被控端授权后即可控制键鼠';
      final (d, node) = await connect();
      void event(String method, [Obj p = const {}]) => node.stream.add(
        NodeEvent(method, {
          'sid': 'session',
          'generation': 1,
          'role': 'viewer',
          ...p,
        }),
      );
      const why = {'reason': 'host_input_permission'};
      event('session.input_degraded', {...why, 'sid': 'other'});
      event('session.input_degraded', {...why, 'generation': 2});
      event('session.input_degraded', {...why, 'role': 'host'});
      expect(d.inputDegradedReason, isNull);
      event('session.input_degraded', why);
      expect(d.inputDegradedReason, 'host_input_permission');
      event('engine', {
        'type': 'start',
        'payload': {
          'scopes': ['view'],
        },
      });
      event('session.ready', {
        'scopes': ['view'],
        'permissions': {
          'sid': 'session',
          'generation': 1,
          'approved_scopes': ['view', 'input'],
          'effective_scopes': ['view'],
        },
      });
      expect(d.scopes, {'view'});
      expect(d.approvedScopes, {'view', 'input'});
      event('session.stats', {
        'video': {'width': 1920, 'height': 1080},
      });
      await t.pumpWidget(MaterialApp(home: Scaffold(body: SessionPage(d))));
      expect(find.text(text), findsOneWidget);
      expect(
        t.getBottomLeft(find.text(text)).dy,
        lessThan(t.getTopLeft(find.byKey(const Key('hud-toggle'))).dy),
      );
      await t.tap(find.byTooltip('关闭仅观看提示'));
      event('session.permissions.changed', why);
      await t.pump();
      expect(find.text(text), findsNothing);
      expect(d.inputDegradedReason, 'host_input_permission');
      await t.tapAt(t.getCenter(find.text('正在接收画面')));
      expect(node.calls.where((c) => c.$1.startsWith('input.')), isEmpty);
      event('session.permissions.changed', {
        'approved_scopes': ['view', 'input'],
        'effective_scopes': ['view', 'input'],
      });
      await t.pump();
      expect(d.inputDegradedReason, isNull);
      expect(d.scopes, {'view', 'input'});
      await t.tapAt(t.getCenter(find.text('正在接收画面')));
      expect(node.calls.any((c) => c.$1 == 'input.absolute'), isTrue);
      event('session.input_degraded', why);
      await t.pump();
      await t.tap(find.byTooltip('关闭仅观看提示'));
      await t.pump();
      final previous = node.calls
          .where((c) => c.$1.startsWith('input.'))
          .length;
      await t.tapAt(t.getCenter(find.text('正在接收画面')));
      expect(
        node.calls.where((c) => c.$1.startsWith('input.')).length,
        previous,
      );
      event('session.permissions.changed', {
        'approved_scopes': ['view', 'input'],
        'effective_scopes': ['view', 'input'],
      });
      event('session.permissions.changed', {
        ...why,
        'approved_scopes': ['view', 'input'],
        'effective_scopes': ['view'],
      });
      await t.pump();
      expect(find.text(text), findsOneWidget);
      expect(d.scopes, {'view'});
      event('session.closed', {'reason': 'peer offline'});
      event('session.input_degraded', why);
      await t.pump();
      expect(d.inputDegradedReason, isNull);
      expect(find.text(text), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
      await t.pump();
    },
  );
}
