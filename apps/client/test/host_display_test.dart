import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/ui/host_quality.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

class PlatformFixture implements NodeTransport {
  final messages = StreamController<NodeEvent>.broadcast(sync: true);
  final calls = <(String, Obj)>[];
  bool installed = true, failNext = false;
  int count = 1;
  String selected = 'main';
  Obj profile = {
    'width': 1920,
    'height': 1080,
    'fps': 60,
    'bitrate': 12000000,
    'codec': 'h264',
  };
  Obj get settings => {
    'display_id': selected,
    'profile': {...profile},
  };
  @override
  Stream<NodeEvent> get events => messages.stream;
  @override
  List<String> get diagnostics => [];
  @override
  Future<void> close() => messages.close();
  @override
  Future<Obj> call(String m, [Obj p = const {}]) async {
    calls.add((m, p));
    switch (m) {
      case 'login':
        return {'device_id': 'local', 'public_key': 'A' * 43};
      case 'devices.list':
        return {'devices': []};
      case 'approve':
        return {'sid': 'session'};
      case 'displays.list':
        return {
          'displays': [
            for (final id in ['main', 'side'])
              {
                'display_id': id,
                'name': id == 'main' ? 'Studio Display' : 'HDMI Monitor',
                'width': 3840,
                'height': 2160,
                'logical_width': 1920,
                'logical_height': 1080,
                'scale': 2,
                'refresh_hz': 60,
                'primary': id == 'main',
              },
          ],
        };
      case 'display.select':
        selected = p['display_id'];
        return settings;
      case 'media.profile.set':
        if (failNext) {
          failNext = false;
          throw const RpcFailure('CAPABILITY_UNAVAILABLE', 'encoder offline');
        }
        profile = {...profile, ...p}
          ..remove('sid')
          ..remove('generation');
        return settings;
      case 'platform.permissions':
        return {
          'input': true,
          'screen': true,
          'mute': true,
          'privacy': true,
          'windows': true,
          'privacy_displays': ['side'],
        };
      case 'platform.probe':
        return {
          'formats': [
            for (final rate in [30, 60])
              {
                'codec': 'h264',
                'width': 2560,
                'height': 1440,
                'fps': rate,
                'hardware': true,
              },
          ],
        };
      case 'virtual_display.list':
        return {
          'provider': 'MIT Virtual Display Driver',
          'installed': installed,
          'configurable': installed,
          'count': count,
          'guide': 'https://example.test/guide',
          'displays': [],
        };
      case 'virtual_display.create':
        count++;
        return {'count': count, 'state': 'reload_requested'};
      case 'virtual_display.remove':
        count--;
        return {'count': count, 'state': 'reload_requested'};
      case 'host_input_lock.set':
        return {
          'enabled': p['enabled'],
          'lease_seconds': p['enabled'] ? 15 : 0,
        };
    }
    return {};
  }
}

void main() {
  test('only Host supplies an explicit input backend to the subprocess', () {
    expect(NodeConfig(host: true).arguments, [
      '--rpc',
      '--source',
      'synthetic',
      '--input-backend',
      'echo',
    ]);
    expect(
      NodeConfig(
        host: true,
        source: 'screen',
        inputBackend: 'os',
      ).arguments.last,
      'os',
    );
    expect(NodeConfig(inputBackend: 'os').arguments, ['--rpc']);
  });
  Future<(PlatformFixture, DeskController)> mount(
    WidgetTester t, {
    String source = 'screen',
    String input = 'os',
    bool allowed = true,
  }) async {
    t.view.physicalSize = const Size(1280, 850);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final node = PlatformFixture();
    final d = DeskController(
      starter: (_) async => node,
      initial: NodeConfig(host: true, source: source, inputBackend: input),
    );
    await d.login();
    await d.connect(
      device: 'peer',
      key: 'A' * 43,
      grants: {'view', if (allowed) 'input'},
      mode: 'builtin.rtc',
      fallback: false,
      approval: 'session',
    );
    node.messages.add(
      NodeEvent('session.ready', {
        'sid': 'session',
        'generation': 1,
        'path': <String, dynamic>{},
        'capture': node.settings,
      }),
    );
    await t.pumpWidget(DeskApp(controller: d));
    await t.pumpAndSettle();
    return (node, d);
  }

  Future<void> openDisplays(WidgetTester t) async {
    await t.tap(find.byTooltip('共享工具'));
    await t.pumpAndSettle();
    await t.tap(find.text('显示与画质'));
    await t.pumpAndSettle();
  }

  Future<void> cleanup(WidgetTester t, DeskController d) async {
    await t.pumpWidget(const SizedBox.shrink());
    d.dispose();
    await t.pump();
  }

  testWidgets('Host quality changes preserve HEVC and never invent a codec', (
    t,
  ) async {
    final (node, d) = await mount(t);
    void capture() => node.messages.add(
      NodeEvent('capture.changed', {
        'sid': 'session',
        'generation': 1,
        'settings': node.settings,
      }),
    );
    node.profile.remove('codec');
    capture();
    await openDisplays(t);
    expect(find.text('编码未上报'), findsOneWidget);
    expect(find.text('H.264'), findsNothing);
    node.profile['codec'] = 'hevc';
    capture();
    await t.pumpAndSettle();
    expect(find.text('HEVC (H.265)'), findsOneWidget);
    await t.tap(find.byKey(const Key('apply-profile')));
    await t.pumpAndSettle();
    expect(
      node.calls
          .where((c) => c.$1 == 'media.profile.set')
          .single
          .$2
          .containsKey('codec'),
      isFalse,
    );
    expect(d.capture['profile']['codec'], 'hevc');
    await cleanup(t, d);
  });

  testWidgets(
    'Host selects a monitor and confirms 30/60 FPS, resolution and exact bitrate',
    (t) async {
      final (node, d) = await mount(t);
      await openDisplays(t);
      expect(find.text('Studio Display'), findsOneWidget);
      expect(find.text('HDMI Monitor'), findsOneWidget);
      await t.tap(find.byKey(const Key('select-side')));
      await t.pumpAndSettle();
      expect(d.capture['display_id'], 'side');

      await t.tap(find.byKey(const Key('profile-size')));
      await t.pumpAndSettle();
      await t.tap(find.text('2560 × 1440').last);
      await t.pumpAndSettle();
      expect(find.text('28 Mbps'), findsOneWidget);
      await t.tap(find.byKey(const Key('profile-fps')));
      await t.pumpAndSettle();
      await t.tap(find.text('30 FPS').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('profile-bitrate')));
      await t.pumpAndSettle();
      await t.tap(find.text('20 Mbps').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('probe-host')));
      await t.pumpAndSettle();
      node.failNext = true;
      await t.tap(find.byKey(const Key('apply-profile')));
      await t.pumpAndSettle();
      expect(find.textContaining('encoder offline'), findsOneWidget);
      expect(d.capture['profile']['height'], 1080);
      await t.tap(find.byKey(const Key('apply-profile')));
      await t.pumpAndSettle();
      expect(d.capture['profile'], {
        'width': 2560,
        'height': 1440,
        'fps': 30,
        'codec': 'h264',
        'bitrate': 20000000,
      });
      expect(node.calls.last.$2.containsKey('codec'), isFalse);
      expect(node.calls.last.$2['sid'], 'session');
      expect(node.calls.last.$2['generation'], 1);
      // A node-confirmed profile can arrive while the dialog is still open.
      // Switching only its rate must preserve the exact bitrate, including fractional Mbps.
      node.profile['bitrate'] = 12345678;
      node.messages.add(
        NodeEvent('capture.changed', {
          'sid': 'session',
          'generation': 1,
          'settings': node.settings,
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('12.345678 Mbps'), findsOneWidget);
      await t.tap(find.byKey(const Key('profile-fps')));
      await t.pumpAndSettle();
      await t.tap(find.text('60 FPS').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('apply-profile')));
      await t.pumpAndSettle();
      expect(node.calls.last.$2['fps'], 60);
      expect(node.calls.last.$2['bitrate'], 12345678);
      await t.tap(find.text('完成'));
      await t.pumpAndSettle();
      await openDisplays(t);
      expect(find.text('12.345678 Mbps'), findsOneWidget);
      expect(find.text('60 FPS'), findsOneWidget);
      await cleanup(t, d);
    },
  );
  testWidgets(
    'Host picker and startup preference use reported high refresh formats',
    (t) async {
      final (node, d) = await mount(t);
      node.messages.add(
        NodeEvent('session.display_capabilities', {
          'sid': 'session',
          'generation': 1,
          'extended_profiles': true,
          'profile_formats': [
            for (final s in [(1920, 1080), (2560, 1440), (3840, 2160)])
              for (final rate in [30, 60, 90, 120, 144, if (s.$1 != 3840) 240])
                {'width': s.$1, 'height': s.$2, 'fps': rate, 'codec': 'h264'},
          ],
          'remote_virtual_display': true,
          'virtual_display_authorized': false,
        }),
      );
      await t.pump();
      await openDisplays(t);
      await t.tap(find.byKey(const Key('profile-fps')));
      await t.pumpAndSettle();
      await t.tap(find.text('240 FPS').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('apply-profile')));
      await t.pumpAndSettle();
      expect(node.profile['fps'], 240);
      await t.tap(find.byKey(const Key('profile-size')));
      await t.pumpAndSettle();
      await t.tap(find.text('3840 × 2160').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('profile-fps')));
      await t.pumpAndSettle();
      expect(find.text('240 FPS'), findsNothing);
      await t.tap(find.text('144 FPS').last);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('apply-profile')));
      await t.pumpAndSettle();
      expect(node.profile['width'], 3840);
      expect(node.profile['fps'], 144);
      await t.tap(find.text('虚拟显示器'));
      await t.pumpAndSettle();
      expect(
        t
            .widget<SwitchListTile>(find.byKey(const Key('allow-remote-vdd')))
            .value,
        false,
      );
      await t.tap(find.byKey(const Key('allow-remote-vdd')));
      await t.pumpAndSettle();
      expect(node.calls.last.$1, 'virtual_display.allow');
      expect(node.calls.last.$2, {
        'sid': 'session',
        'generation': 1,
        'enabled': true,
      });
      await t.tap(find.text('完成'));
      await t.pumpAndSettle();
      String? saved;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HostQuality(d, saving: false, onSave: (v) => saved = v),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('自动 · 屏幕原生'), findsOneWidget);
      d.desktopSettings['quality'] = 'hd';
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HostQuality(d, saving: false, onSave: (v) => saved = v),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('default-profile-rate')));
      await t.pumpAndSettle();
      await t.tap(find.text('240 FPS').last);
      await t.pumpAndSettle();
      expect(saved, 'fhd240');
      await cleanup(t, d);
    },
  );
  testWidgets(
    'MIT VDD changes require local confirmation and refresh the driver count',
    (t) async {
      final (node, d) = await mount(t);
      await openDisplays(t);
      await t.tap(find.text('虚拟显示器'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('virtual-create')));
      await t.pumpAndSettle();
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(node.count, 1);
      await t.tap(find.byKey(const Key('virtual-create')));
      await t.pumpAndSettle();
      await t.tap(find.text('确认创建'));
      await t.pumpAndSettle();
      expect(node.count, 2);
      await t.tap(find.byKey(const Key('virtual-remove')));
      await t.pumpAndSettle();
      await t.tap(find.text('确认移除'));
      await t.pumpAndSettle();
      expect(node.count, 1);
      node.installed = false;
      await t.tap(find.byTooltip('刷新显示信息'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('virtual-create')), findsNothing);
      expect(find.text('复制官方安装指南链接'), findsOneWidget);
      await cleanup(t, d);
    },
  );
  testWidgets(
    'local input lock tracks its host lease and releases on session close',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final (node, d) = await mount(t);
        await t.tap(find.byKey(const Key('incoming-expand')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('inbound-input_lock')));
        await t.pumpAndSettle();
        await t.tap(find.text('锁定 15 秒'));
        await t.pumpAndSettle();
        expect(d.inputLocked, true);
        expect(node.calls.last.$2, {
          'enabled': true,
          'sid': 'session',
          'generation': 1,
        });
        await t.pump(const Duration(seconds: 16));
        expect(d.inputLocked, false);
        await d.setInputLock(true);
        node.messages.add(
          const NodeEvent('session.closed', {
            'sid': 'session',
            'reason': 'user',
          }),
        );
        expect(d.inputLocked, false);
        await cleanup(t, d);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
  testWidgets(
    'synthetic and echo sessions keep capture and OS controls unavailable',
    (t) async {
      final (node, d) = await mount(t, source: 'synthetic', input: 'echo');
      await t.tap(find.byKey(const Key('incoming-expand')));
      await t.pumpAndSettle();
      for (final name in ['input_lock', 'mute', 'privacy']) {
        expect(
          t
              .widget<FilterChip>(find.byKey(ValueKey('inbound-$name')))
              .onSelected,
          isNull,
        );
      }
      await d.setInputLock(true);
      expect(node.calls.where((e) => e.$1 == 'host_input_lock.set'), isEmpty);
      await openDisplays(t);
      expect(
        t
            .widget<FilledButton>(find.byKey(const Key('apply-profile')))
            .onPressed,
        isNull,
      );
      expect(find.byKey(const Key('select-side')), findsNothing);
      await cleanup(t, d);
    },
  );
}
