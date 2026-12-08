import 'package:flutter/services.dart';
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
  ];
  @override
  Future<Obj> call(String m, [Obj p = const {}]) async {
    if (!m.startsWith('virtual_display.')) return super.call(m, p);
    calls.add((m, p));
    if (m == 'virtual_display.create') {
      lease = 'lease-screen';
      return {
        'display_id': lease,
        'selected': true,
        'profile': mode(p['width'], p['height'], p['fps']),
      };
    }
    if (m == 'virtual_display.remove') {
      lease = null;
      return {'state': 'removed'};
    }
    return {
      'installed': true,
      'configurable': true,
      'supported_modes': [
        mode(1920, 1080, 60),
        mode(1920, 1200, 144),
        if (p['width'] == 3200 && p['height'] == 2000) mode(3200, 2000, 75),
      ],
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
  bool virtualControls = false,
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
        'profile_formats': [
          ..._DisplayNode.modes,
          for (final m in _DisplayNode.modes) {...m, 'codec': 'hevc'},
        ],
        'remote_virtual_display': true,
        'virtual_display_authorized': false,
      },
    }),
  );
  await layout(
    t,
    ViewerDisplays(d, virtualControls: virtualControls),
    width: 960,
    height: 700,
  );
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
  await t.ensureVisible(find.byKey(Key(key)));
  await t.tap(find.byKey(Key(key)));
  await t.pumpAndSettle();
}

void main() {
  Future<void> choose(WidgetTester t, String group, int w, int h) async {
    await tapKey(t, 'viewer-profile-size');
    await tapKey(t, '$group-$w-$h');
  }

  void readyFormat(_DisplayNode n, Obj format, {String sid = 'session'}) =>
      n.stream.add(
        NodeEvent('engine', {
          'type': 'ready',
          'sid': sid,
          'generation': 1,
          'payload': {'actual_format': format},
        }),
      );
  void result(
    _DisplayNode n,
    Obj profile, {
    String sid = 'session',
    bool manual = false,
  }) => n.stream.add(
    NodeEvent('media.profile.result', {
      'sid': sid,
      'generation': 1,
      'applied': true,
      'profile': profile,
      'bitrate_mode': manual ? 'manual' : 'auto',
    }),
  );

  testWidgets(
    'Quality uses confirmed codec and current raster, then preserves exact session FPS',
    (t) async {
      final (n, d) = await _start(t);
      final initial = {...mode(1920, 1080, 240), 'codec': 'hevc'};
      readyFormat(n, initial, sid: 'expired');
      await t.pumpAndSettle();
      expect(find.text('本场编码 · 未上报'), findsOneWidget);
      readyFormat(n, initial);
      await t.pumpAndSettle();
      expect(find.text('本场编码 · HEVC (H.265)'), findsOneWidget);
      expect(find.text('1920 × 1080'), findsOneWidget);
      expect(find.byKey(const Key('viewer-profile-fps')), findsOneWidget);
      await choose(t, '常见尺寸', 2560, 1440);
      expect(n.calls.last.$1, 'media.profile.request');
      expect(n.calls.last.$2, {
        'sid': 'session',
        'generation': 1,
        'width': 2560,
        'height': 1440,
        'fps': 240,
      });
      expect(find.text('等待主机确认…'), findsOneWidget);
      result(n, mode(2560, 1440, 240), sid: 'expired');
      await t.pump();
      expect(find.textContaining('主机已应用'), findsNothing);
      result(n, {...mode(2560, 1440, 240), 'codec': 'hevc'});
      await t.pump();
      expect(find.text('主机已应用 2560 × 1440 · 240 FPS'), findsOneWidget);
      await choose(t, '常见尺寸', 3840, 2160);
      expect(n.calls.last.$2['fps'], 144);
      n.stream.add(
        const NodeEvent('session.closed', {
          'sid': 'session',
          'generation': 1,
          'role': 'viewer',
        }),
      );
      await t.pump();
      expect(d.negotiatedVideoFormat, isNull);
      await finish(t, d);
    },
  );

  testWidgets(
    '5K host native and logical sizes are distinct and changing bitrate preserves the current raster',
    (t) async {
      final (n, d) = await _start(t);
      final actual = mode(2560, 1440, 60);
      n.stream.add(
        NodeEvent('session.display_capabilities', {
          'sid': 'session',
          'generation': 1,
          'remote_profiles': true,
          'extended_profiles': true,
          'bitrate_modes': ['manual', 'auto'],
          'max_bitrate': 150000000,
          'native_display_size': {
            'width': 5120,
            'height': 2880,
            'scale': 2,
            'capture_sizes': [
              {'width': 2560, 'height': 1440},
            ],
          },
          'profile_formats': [actual, mode(5120, 2880, 60)],
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('5120 × 2880'), findsOneWidget);
      readyFormat(n, actual);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-profile-bitrate');
      for (final rate in [3, 8, 15, 30, 50, 80, 150]) {
        expect(find.text('$rate Mbps'), findsOneWidget);
      }
      await t.tap(find.text('30 Mbps'));
      await t.pumpAndSettle();
      expect(n.calls.last.$2, {
        'sid': 'session',
        'generation': 1,
        'width': 2560,
        'height': 1440,
        'fps': 60,
        'bitrate': 30000000,
      });
      result(n, {...actual, 'bitrate': 30000000}, manual: true);
      await t.pumpAndSettle();
      await choose(t, '被控端屏幕', 5120, 2880);
      expect(n.calls.last.$2['width'], 5120);
      expect(n.calls.last.$2['bitrate'], 30000000);
      result(n, mode(5120, 2880, 60), manual: true);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-profile-bitrate');
      await t.tap(find.text('自动'));
      await t.pumpAndSettle();
      expect(n.calls.last.$2.containsKey('bitrate'), isFalse);
      await finish(t, d);
    },
  );

  testWidgets(
    'stream FPS stays within the negotiated size and retains manual bitrate',
    (t) async {
      final (n, d) = await _start(t);
      final actual = mode(1920, 1080, 60);
      n.stream.add(
        NodeEvent('session.display_capabilities', {
          'sid': 'session',
          'generation': 1,
          'remote_profiles': true,
          'extended_profiles': true,
          'bitrate_modes': ['manual', 'auto'],
          'max_bitrate': 23500000,
          'profile_formats': [
            ..._DisplayNode.modes,
            mode(1800, 1000, 60),
            {...mode(1920, 1080, 144), 'codec': 'hevc'},
          ],
        }),
      );
      readyFormat(n, {...actual, 'codec': 'h264'});
      result(n, {...actual}..remove('codec'), manual: true);
      await t.pumpAndSettle();
      await tapKey(t, 'viewer-profile-bitrate');
      expect(find.text('23.5 Mbps'), findsOneWidget);
      expect(find.text('30 Mbps'), findsNothing);
      await t.tapAt(const Offset(5, 5));
      await t.pumpAndSettle();

      await tapKey(t, 'viewer-profile-fps');
      expect(find.text('144 FPS'), findsNothing);
      await t.tap(find.text('30 FPS'));
      await t.pumpAndSettle();
      expect(n.calls.last.$2, {
        'sid': 'session',
        'generation': 1,
        'width': 1920,
        'height': 1080,
        'fps': 30,
        'bitrate': 18000000,
      });
      expect(find.text('等待主机确认…'), findsOneWidget);
      expect(find.text('主机已应用 1920 × 1080 · 60 FPS'), findsOneWidget);

      result(n, mode(1920, 1080, 30), manual: true);
      await t.pumpAndSettle();
      await choose(t, '其他可用尺寸', 1800, 1000);
      expect(n.calls.last.$2['width'], 1800);
      expect(n.calls.last.$2['fps'], 60);
      await finish(t, d);
    },
  );

  for (final windows in [false, true]) {
    testWidgets(
      '${windows ? 'Windows' : 'macOS'} routes unsupported resolutions through the approved temporary display',
      (t) async {
        const channel = MethodChannel('dev.remotedesktop/session-window');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => {'width': 3200, 'height': 2000},
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        t.view.display.size = const Size(3200, 2000);
        addTearDown(t.view.display.resetSize);
        final (n, d) = await _start(t);
        final target = windows ? mode(1920, 1200, 144) : mode(3200, 2000, 75);
        void grant(bool allow) => n.stream.add(
          NodeEvent('session.display_capabilities', {
            'sid': 'session',
            'generation': 1,
            'extended_profiles': true,
            'remote_profiles': true,
            'profile_formats': [mode(1920, 1080, 60), target],
            'remote_virtual_display': true,
            'virtual_display_authorized': allow,
            'virtual_display_platform': windows ? 'windows' : 'macos',
            'native_display_size': {'width': 1920, 'height': 1080},
            if (!windows) 'mirror_profiles': [target],
          }),
        );
        final group = windows ? '常见尺寸' : '主控端屏幕';
        grant(false);
        await t.pumpAndSettle();
        await tapKey(t, 'viewer-profile-size');
        final entry = find.byKey(
          Key('$group-${target['width']}-${target['height']}'),
        );
        expect(t.widget<PopupMenuItem>(entry).enabled, isFalse);
        expect(find.textContaining('需主机授权'), findsWidgets);
        await t.tapAt(const Offset(5, 5));
        await t.pumpAndSettle();
        grant(true);
        await t.pumpAndSettle();
        await choose(t, group, target['width'], target['height']);
        final create = n.calls.singleWhere(
          (c) => c.$1 == 'virtual_display.create',
        );
        expect(create.$2, {
          'target': 'host',
          'sid': 'session',
          'generation': 1,
          'width': target['width'],
          'height': target['height'],
          'fps': target['fps'],
          'select': true,
          'auto_remove_on_disconnect': true,
          if (!windows) 'mirror': true,
        });
        expect(n.calls.where((c) => c.$1 == 'media.profile.request'), isEmpty);
        expect(find.textContaining('主机已应用'), findsOneWidget);
        await finish(t, d);
      },
    );
  }

  testWidgets('legacy peer receives named preset only', (t) async {
    final (n, d) = await _start(t, legacy: true);
    await choose(t, '常见尺寸', 2560, 1440);
    expect(n.calls.last.$2, {
      'sid': 'session',
      'generation': 1,
      'preset': 'qhd',
    });
    await finish(t, d);
  });
  testWidgets(
    'VDD is readable before approval and mutations only act on this session lease',
    (t) async {
      final (n, d) = await _start(t, virtualControls: true);
      t.view.display.size = const Size(2560, 1600);
      addTearDown(t.view.display.resetSize);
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
