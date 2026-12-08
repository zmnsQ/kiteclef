import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/peripherals.dart';

const token = '1a2cc269-e685-428d-8ca0-dfa4c90f1e1f';
Obj device(String name, {String? bus, String? offer}) => {
  'name': name,
  'bus_id': bus,
  'offer': offer,
};

Obj inventory({
  required List<Obj> local,
  required List<Obj> remote,
  required bool drivers,
}) => {
  'local': {
    'devices': local,
    'can_import': drivers,
    'can_export': drivers,
    'system': drivers ? 'windows' : 'macos',
  },
  'remote': remote,
  'published': false,
  'offered': <String>[],
  'requests': <String>[],
  'waiting': <String>[],
  'imports': <String>[],
  'mounts': <Obj>[],
};

class _UsbController extends DeskController {
  final sessions = <String, Obj>{};
  final calls = <({String sid, String method, Obj params})>[];
  final pendingReads = <({String sid, String method}), Completer<Obj>>{};
  @override
  Future<Obj> active(String method, [Obj params = const {}]) async {
    final session = sid!;
    calls.add((sid: session, method: method, params: Map.of(params)));
    final pending = pendingReads.remove((sid: session, method: method));
    if (pending != null) return pending.future;
    final snapshot = sessions[session]!;
    switch (method) {
      case 'usb.refresh':
      case 'usb.status':
        break;
      case 'usb.publish':
        snapshot['published'] = params['enabled'];
      case 'usb.mount':
        final bus = params['bus_id'] as String;
        if (params['expected_offer'] == null) {
          (snapshot['waiting'] as List<String>).add(bus);
        } else {
          (snapshot['imports'] as List<String>).add(bus);
          (snapshot['mounts'] as List<Obj>).add({
            'bus_id': bus,
            'direction': 'import',
            'state': 'attached',
          });
        }
      case 'usb.unmount':
        final bus = params['bus_id'];
        (snapshot['waiting'] as List<String>).remove(bus);
        (snapshot['imports'] as List<String>).remove(bus);
        (snapshot['mounts'] as List<Obj>).removeWhere(
          (m) => m['bus_id'] == bus,
        );
      default:
        throw StateError('Unexpected RPC $method');
    }
    return snapshot;
  }
}

Future<void> _show(WidgetTester t, _UsbController d) async {
  t.view.physicalSize = const Size(1180, 960);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  d.sid = 'first';
  d.ready = true;
  d.sessionExtensions = {'usb'};
  await t.pumpWidget(
    MaterialApp(
      theme: deskTheme(),
      home: Scaffold(body: PeripheralsPage(d)),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'macOS can display and publish its read-only USB directory without mounting',
    (t) async {
      final d = _UsbController();
      d.sessions['first'] = inventory(
        local: [device('本机采集卡')],
        remote: [
          device('对端 IOKit 相机'),
          device('已共享的对端手柄', bus: '3-1', offer: token),
        ],
        drivers: false,
      );
      await _show(t, d);
      for (final text in ['本机采集卡', '对端 IOKit 相机', '已共享的对端手柄', '仅供查看']) {
        expect(find.text(text), findsOneWidget);
      }
      final mounts = t.widgetList<TextButton>(
        find.widgetWithText(TextButton, '挂载到本机'),
      );
      expect(mounts, hasLength(2));
      expect(mounts.every((b) => b.onPressed == null), isTrue);
      expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, '共享给对方'))
            .onPressed,
        isNull,
      );
      await t.tap(find.text('向本场对端展示设备目录'));
      await t.pumpAndSettle();
      expect(d.calls.where((v) => v.method == 'usb.publish').single.params, {
        'enabled': true,
      });
      expect(
        d.calls.where(
          (v) => v.method == 'usb.mount' || v.method == 'usb.offer',
        ),
        isEmpty,
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'local binding states allow eligible devices and keep release available',
    (t) async {
      final d = _UsbController();
      final data = inventory(
        local: [
          device('可绑定的设备', bus: '1-1'),
          device('已绑定的设备', bus: '1-2'),
          device('不可绑定的设备', bus: '1-3'),
          device('等待收回的设备', bus: '1-4'),
        ],
        remote: [],
        drivers: true,
      );
      (data['local'] as Map)['export_binding'] = {
        '1-1': 'can_bind',
        '1-2': 'bound',
        '1-3': 'unavailable',
        '1-4': 'unavailable',
      };
      data['offered'] = ['1-4'];
      d.sessions['first'] = data;
      await _show(t, d);
      for (final label in ['可由筝序绑定', '本机已绑定', '本机驱动不可绑定']) {
        expect(find.text(label), findsOneWidget);
      }
      final offers = t.widgetList<TextButton>(
        find.widgetWithText(TextButton, '共享给对方'),
      );
      expect(offers.map((button) => button.onPressed != null), [true, true, false]);
      final release = t.widget<TextButton>(
        find.widgetWithText(TextButton, '收回共享'),
      );
      expect(release.onPressed, isNotNull);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'mount uses the selected offer and a pending request or a completed mount can be released',
    (t) async {
      final d = _UsbController();
      final data = inventory(
        local: [],
        remote: [device('测试读取器', bus: '1-2')],
        drivers: true,
      );
      d.sessions['first'] = data;
      await _show(t, d);
      await t.tap(find.text('挂载到本机'));
      await t.pumpAndSettle();
      expect(d.calls.where((v) => v.method == 'usb.mount').single.params, {
        'bus_id': '1-2',
        'expected_offer': null,
      });
      expect(find.text('等待对方允许'), findsOneWidget);
      await t.tap(find.text('取消请求'));
      await t.pumpAndSettle();
      expect(d.calls.where((v) => v.method == 'usb.unmount').single.params, {
        'bus_id': '1-2',
      });
      data['remote'] = [device('测试读取器', bus: '1-2', offer: token)];
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      await t.tap(find.text('挂载到本机'));
      await t.pumpAndSettle();
      expect(d.calls.where((v) => v.method == 'usb.mount').last.params, {
        'bus_id': '1-2',
        'expected_offer': token,
      });
      expect(find.text('已挂载 · 对端 → 本机'), findsOneWidget);
      await t.tap(find.text('安全卸载'));
      await t.pumpAndSettle();
      final stops = d.calls.where((v) => v.method == 'usb.unmount');
      expect(stops, hasLength(2));
      expect(stops.last.params, {'bus_id': '1-2'});
      expect(find.text('已挂载 · 对端 → 本机'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'a delayed response from the previous session cannot populate the new peer directory',
    (t) async {
      final d = _UsbController();
      d.sessions['first'] = inventory(
        local: [],
        remote: [device('旧的对端设备', bus: '1-2', offer: token)],
        drivers: true,
      );
      d.sessions['second'] = inventory(
        local: [],
        remote: [device('新的对端设备')],
        drivers: false,
      );
      await _show(t, d);
      expect(find.text('旧的对端设备'), findsOneWidget);
      final old = Completer<Obj>();
      d.pendingReads[(sid: 'first', method: 'usb.status')] = old;
      await t.pump(const Duration(seconds: 2));
      expect(d.calls.last.method, 'usb.status');
      final next = Completer<Obj>();
      d.pendingReads[(sid: 'second', method: 'usb.refresh')] = next;
      d.sid = 'second';
      d.changed();
      await t.pump();
      expect(
        find.text('旧的对端设备'),
        findsNothing,
        reason: 'Remove previous controls before the new device list arrives',
      );
      old.complete(d.sessions['first']!);
      await t.pump();
      expect(find.text('旧的对端设备'), findsNothing);
      next.complete(d.sessions['second']!);
      await t.pumpAndSettle();
      expect(find.text('新的对端设备'), findsOneWidget);
      await t.pumpAndSettle();
      expect(find.text('旧的对端设备'), findsNothing);
      expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, '挂载到本机'))
            .onPressed,
        isNull,
      );
      expect(d.calls.where((v) => v.method == 'usb.mount'), isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
