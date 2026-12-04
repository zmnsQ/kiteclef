import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/avinput.dart';
import 'package:remote_desktop/ui/design.dart';

class _Devices extends DeskController {
  final calls = <(String, Obj)>[];
  final state = <String, Obj>{};
  @override
  Future<Obj> active(String method, [Obj p = const {}]) async {
    calls.add((method, p));
    final prefix = method.split('.').first;
    final s = state.putIfAbsent(
      prefix,
      () => {
        'enabled': false,
        'active': false,
        'selected_slots': [],
        'backend': 'test_fixture',
        'device': '',
      },
    );
    if (method.endsWith('.devices')) {
      return {
        'available': true,
        'devices': [
          if (prefix == 'mic')
            {'name': '测试音频线', 'id': 'virtual-output'}
          else
            {'name': '测试手柄', 'id': 'gamepad', 'slot': 0},
        ],
      };
    }
    if (method.endsWith('.configure') || method.endsWith('.set')) {
      s.addAll({
        if (p.containsKey('enabled')) 'enabled': p['enabled'],
        if (p.containsKey('device')) 'device': p['device'],
        if (p.containsKey('slots')) 'selected_slots': p['slots'],
      });
    }
    return Map.of(s);
  }
}

void main() {
  testWidgets('hot-plug inventory and host-reported mapping remain separate', (
    t,
  ) async {
    final d = _Devices()
      ..sid = 's'
      ..ready = true
      ..sessionRole = 'viewer'
      ..scopes = {'input'}
      ..sessionExtensions = {'avinput'};
    await t.pumpWidget(MaterialApp(home: Scaffold(body: GamepadControls(d))));
    await t.pumpAndSettle();
    const pad = {
      'id': 'a',
      'name': 'DualSense Wireless Controller',
      'slot': 0,
      'family': 'playstation',
    };
    void report(List<Obj> devices, List<bool>? mapped) {
      d.gamepadStatus = {
        'sid': 's',
        'devices': devices,
        'mapped': mapped,
        'connected': [true, false, false, false],
        'auto_attach': true,
      };
      d.changed();
    }

    report([pad], null);
    await t.pump();
    expect(find.text('DualSense Wireless Controller'), findsOneWidget);
    expect(find.text('PlayStation · 槽位 1'), findsOneWidget);
    expect(find.textContaining('挂载状态未报告'), findsOneWidget);
    report([pad], [true, false, false, false]);
    await t.pump();
    expect(find.textContaining('已发现 1 个 · 已挂载 1 个'), findsOneWidget);
    report(
      [
        {
          'id': 'b',
          'name': 'Pro Controller',
          'slot': 1,
          'family': 'switch',
          'usable': false,
        },
      ],
      [false, false, false, false],
    );
    await t.pump();
    expect(find.text('DualSense Wireless Controller'), findsNothing);
    expect(find.text('Nintendo Switch · 槽位 2'), findsOneWidget);
    expect(find.text('暂不支持转发'), findsOneWidget);
    report([], [false, false, false, false]);
    await t.pump();
    expect(find.textContaining('已发现 0 个 · 已挂载 0 个'), findsOneWidget);
    expect(d.calls.where((c) => c.$1 == 'gamepad.set'), isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'Host explicitly chooses an output before enabling microphone and can withdraw',
    (t) async {
      final d = _Devices()
        ..sid = 'a'
        ..ready = true
        ..sessionRole = 'host'
        ..scopes = {'audio'}
        ..sessionExtensions = {'avinput'};
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(body: MicControls(d)),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('接收对方麦克风'), findsOneWidget);
      expect(d.calls.where((c) => c.$1 == 'mic.set'), isEmpty);
      await t.tap(find.byKey(const Key('mic-devices')));
      await t.pumpAndSettle();
      await t.tap(find.text('测试音频线'));
      await t.pumpAndSettle();
      await t.tap(find.text('使用所选设备'));
      await t.pumpAndSettle();
      expect(d.calls.where((c) => c.$1 == 'mic.configure').single.$2, {
        'device': 'virtual-output',
      });
      expect(d.calls.where((c) => c.$1 == 'mic.set'), isEmpty);
      await t.tap(find.byKey(const Key('mic-enable')));
      await t.pumpAndSettle();
      expect(find.text('等待对方允许'), findsOneWidget);
      expect(d.calls.where((c) => c.$1 == 'mic.set').last.$2, {
        'enabled': true,
      });
      await t.tap(find.byKey(const Key('mic-enable')));
      await t.pumpAndSettle();
      expect(d.calls.where((c) => c.$1 == 'mic.set').last.$2, {
        'enabled': false,
      });
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'gamepad limited by input permission and a stale modal cannot enable the next session',
    (t) async {
      final d = _Devices()
        ..sid = 'one'
        ..ready = true
        ..sessionRole = 'viewer'
        ..scopes = {'view'}
        ..sessionExtensions = {'avinput'};
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(body: GamepadControls(d)),
        ),
      );
      await t.pumpAndSettle();
      expect(
        t.widget<Switch>(find.byKey(const Key('gamepad-enable'))).onChanged,
        isNull,
      );
      d.scopes.add('input');
      d.changed();
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(body: GamepadControls(d)),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('gamepad-enable')));
      await t.pumpAndSettle();
      await t.tap(find.text('测试手柄'));
      d.sid = 'two';
      d.changed();
      await t.pumpAndSettle();
      await t.tap(find.text('使用所选设备'));
      await t.pumpAndSettle();
      expect(d.calls.where((c) => c.$1 == 'gamepad.set'), isEmpty);
      await t.tap(find.byKey(const Key('gamepad-enable')));
      await t.pumpAndSettle();
      await t.tap(find.text('测试手柄'));
      await t.pumpAndSettle();
      await t.tap(find.text('使用所选设备'));
      await t.pumpAndSettle();
      expect(d.calls.where((c) => c.$1 == 'gamepad.set').single.$2, {
        'enabled': true,
        'slots': [0],
        'bindings': {'0': 'gamepad'},
      });
      await t.pumpWidget(const SizedBox());
    },
  );
}
