import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/viewer_display.dart';

import 'widget_test.dart' show FakeNode;
import 'pairing_test.dart' show layout;

Obj mode(int w, int h, int fps) => {
  'width': w,
  'height': h,
  'fps': fps,
  'codec': 'h264',
  'bitrate': 18000000,
};

class _DisplayNode extends FakeNode {
  String? lease;
  static final modes = [
    mode(1920, 1080, 30),
    mode(1920, 1080, 60),
    mode(1920, 1080, 240),
    mode(2560, 1440, 240),
    mode(3840, 2160, 144),
    mode(3840, 2160, 240),
  ];
  @override
  Future<Obj> call(String m, [Obj p = const {}]) async {
    if (!m.startsWith('virtual_display.')) return super.call(m, p);
    calls.add((m, p));
    if (m == 'virtual_display.create') {
      lease = 'lease-screen';
      return {'display_id': lease, 'selected': true};
    }
    if (m == 'virtual_display.remove') {
      lease = null;
      return {'state': 'removed'};
    }
    return {
      'installed': true,
      'configurable': true,
      'supported_modes': [mode(1920, 1080, 60), mode(1920, 1200, 144)],
      'leased_display_id': lease,
      'displays': [
        {
          'name': '预装屏',
          'display_id': 'permanent',
          'width': 1920,
          'height': 1080,
        },
        if (lease != null)
          {'name': '临时屏', 'display_id': lease, 'width': 1920, 'height': 1200},
      ],
    };
  }
}

Future<(_DisplayNode, DeskController)> _start(
  WidgetTester t, {
  bool legacy = false,
}) async {
  final node = _DisplayNode(),
      d = DeskController(
        starter: (_) async => node,
        initial: NodeConfig(name: 'Viewer', source: 'synthetic'),
      );
  await d.login();
  await d.connect(
    device: FakeNode.peer,
    grants: {'view', 'input'},
    mode: 'builtin.rtc',
    fallback: false,
  );
  node.stream.add(
    NodeEvent('session.ready', {
      'sid': 'session',
      'role': 'viewer',
      'generation': 1,
      'scopes': ['view', 'input'],
      'remote_profiles': true,
      if (!legacy) ...{
        'extended_profiles': true,
        'profile_formats': _DisplayNode.modes,
        'remote_virtual_display': true,
        'virtual_display_authorized': false,
      },
    }),
  );
  await layout(t, ViewerDisplays(d), width: 960, height: 700);
  return (node, d);
}

void _caps(_DisplayNode node, bool allow, {String sid = 'session'}) =>
    node.stream.add(
      NodeEvent('session.display_capabilities', {
        'sid': sid,
        'generation': 1,
        'extended_profiles': true,
        'remote_profiles': true,
        'profile_formats': _DisplayNode.modes,
        'remote_virtual_display': true,
        'virtual_display_authorized': allow,
      }),
    );
Future<void> finish(WidgetTester t, DeskController d) async {
  await t.pumpWidget(const SizedBox.shrink());
  d.dispose();
  await t.pump();
}

Future<void> tapKey(WidgetTester t, String key) async {
  await t.tap(find.byKey(Key(key)));
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'negotiated 2K240 and 4K144 request exact formats and wait for host confirmation',
    (t) async {
      final (n, d) = await _start(t);
      await tapKey(t, 'viewer-profile-size');
      await t.tap(find.text('2K · 2560 × 1440').last);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-profile-apply');
      expect(n.calls.last.$1, 'media.profile.request');
      expect(n.calls.last.$2, {
        'sid': 'session',
        'generation': 1,
        'width': 2560,
        'height': 1440,
        'fps': 240,
      });
      expect(find.textContaining('主机已应用'), findsNothing);
      n.stream.add(
        NodeEvent('media.profile.result', {
          'sid': 'expired',
          'generation': 1,
          'applied': true,
          'profile': mode(2560, 1440, 240),
        }),
      );
      await t.pump();
      expect(find.textContaining('主机已应用'), findsNothing);
      n.stream.add(
        NodeEvent('media.profile.result', {
          'sid': 'session',
          'generation': 1,
          'applied': true,
          'profile': mode(2560, 1440, 240),
        }),
      );
      await t.pump();
      expect(find.text('主机已应用 2560 × 1440 · 240 FPS'), findsOneWidget);
      await tapKey(t, 'viewer-profile-size');
      await t.tap(find.text('4K · 3840 × 2160').last);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-profile-rate');
      expect(find.text('240 FPS'), findsNothing);
      await t.tap(find.text('144 FPS').last);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-profile-apply');
      expect(n.calls.last.$2['fps'], 144);
      await finish(t, d);
    },
  );
  testWidgets('legacy peer receives supported named preset only', (t) async {
    final (n, d) = await _start(t, legacy: true);
    await tapKey(t, 'viewer-profile-rate');
    expect(find.text('240 FPS'), findsNothing);
    await t.tap(find.text('30 FPS').last);
    await t.pumpAndSettle();
    await tapKey(t, 'viewer-profile-apply');
    expect(n.calls.last.$1, 'media.profile.request');
    expect(n.calls.last.$2, {
      'sid': 'session',
      'generation': 1,
      'preset': 'smooth',
    });
    await finish(t, d);
  });
  testWidgets(
    'VDD is readable before approval and mutations only act on this session lease',
    (t) async {
      final (n, d) = await _start(t);
      t.view.display.size = const Size(2560, 1600);
      addTearDown(t.view.display.resetSize);
      await t.tap(find.text('主机虚拟屏'));
      await t.pumpAndSettle();
      expect(n.calls.last.$1, 'virtual_display.list');
      expect(n.calls.last.$2, {
        'target': 'host',
        'sid': 'session',
        'generation': 1,
      });
      expect(find.text('预装屏'), findsOneWidget);
      expect(
        t
            .widget<FilledButton>(find.byKey(const Key('viewer-vdd-create')))
            .onPressed,
        isNull,
      );
      _caps(n, true, sid: 'expired');
      await t.pump();
      expect(d.virtualDisplayAuthorized, false);
      _caps(n, true);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-vdd-create');
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(n.calls.where((r) => r.$1 == 'virtual_display.create'), isEmpty);
      await tapKey(t, 'viewer-vdd-create');
      await t.tap(find.text('确认创建'));
      await t.pumpAndSettle();
      expect(n.calls.where((r) => r.$1 == 'virtual_display.create').single.$2, {
        'target': 'host',
        'sid': 'session',
        'generation': 1,
        'width': 1920,
        'height': 1200,
        'fps': 144,
        'select': true,
        'auto_remove_on_disconnect': true,
      });
      expect(find.byTooltip('移除本场虚拟屏'), findsOneWidget);
      await t.tap(find.byTooltip('移除本场虚拟屏'));
      await t.pumpAndSettle();
      _caps(n, false);
      await t.pump();
      await t.tap(find.text('确认移除'));
      await t.pumpAndSettle();
      expect(n.calls.where((r) => r.$1 == 'virtual_display.remove'), isEmpty);
      _caps(n, true);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('移除本场虚拟屏'));
      await t.pumpAndSettle();
      await t.tap(find.text('确认移除'));
      await t.pumpAndSettle();
      expect(n.calls.where((r) => r.$1 == 'virtual_display.remove').single.$2, {
        'target': 'host',
        'sid': 'session',
        'generation': 1,
        'display_id': 'lease-screen',
      });
      n.stream.add(
        const NodeEvent('session.closed', {
          'sid': 'session',
          'generation': 1,
          'reason': 'closed',
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('此会话已结束。'), findsOneWidget);
      expect(d.virtualDisplayAuthorized, false);
      await finish(t, d);
    },
  );
}
