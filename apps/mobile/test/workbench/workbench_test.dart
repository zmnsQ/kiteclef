import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/workbench/workbench.dart';

void main() {
  Future<void> launch(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(840, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: child));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'strict capabilities disable input and offline toolbar still opens editor',
    (t) async {
      final events = <String>[];
      await launch(
        t,
        StreamWorkbench(
          deviceName: '测试主机',
          session: const WorkbenchSession(ready: true),
          onInput: (type, p) async => events.add(type),
        ),
      );
      await t.tapAt(const Offset(380, 190));
      expect(
        t
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.sports_esports_outlined),
            )
            .onPressed,
        isNull,
      );
      expect(events, isEmpty);
      await t.tap(find.byTooltip('编辑键位'));
      await t.pumpAndSettle();
      expect(find.text('键位编辑器'), findsOneWidget);
    },
  );
  testWidgets(
    'practice mode never dispatches remote input, HUD collapses and tooltips remain',
    (t) async {
      final events = <String>[];
      await launch(
        t,
        StreamWorkbench(
          deviceName: '操控练习',
          practice: true,
          onInput: (type, p) async => events.add(type),
          onControl: (type, p) async => events.add(type),
        ),
      );
      await t.tap(find.byTooltip('虚拟手柄'));
      await t.pump();
      await t.tap(find.byKey(const Key('pad-A')));
      await t.pumpAndSettle();
      expect(find.textContaining('键码 44'), findsOneWidget);
      expect(events, isEmpty);
      await t.tap(find.byTooltip('收起面板'));
      await t.pump();
      expect(find.byTooltip('编辑键位'), findsNothing);
      await t.tap(find.byTooltip('展开面板'));
      await t.pump();
      expect(find.byTooltip('编辑键位'), findsOneWidget);
    },
  );
  testWidgets(
    'live measurements refresh, wrap and collapse on a narrow screen',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(500, 300);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      Future<void> update(WorkbenchSession sample) async {
        await t.pumpWidget(
          MaterialApp(
            home: StreamWorkbench(deviceName: '主机', session: sample),
          ),
        );
        await t.pumpAndSettle();
      }

      await update(
        const WorkbenchSession(
          ready: true,
          path: 'p2p',
          width: 1280,
          height: 720,
          encodeMs: 2.5,
          rttMs: 19.5,
          decodeMs: .7,
          fps: 30,
          bitrateMbps: 4.3,
        ),
      );
      final readings = [
        '路径 P2P',
        '分辨率 1280×720',
        '帧率 30 FPS',
        '码率 4.3 Mbps',
        '编码 2.5 ms',
        '网络 RTT 19.5 ms',
        '解码 0.7 ms',
      ];
      for (final label in readings) {
        expect(find.text(label).hitTestable(), findsOneWidget);
      }
      await t.tap(find.byTooltip('收起面板'));
      await t.pump();
      for (final label in readings) {
        expect(find.text(label), findsNothing);
      }
      await t.tap(find.byTooltip('展开面板'));
      await t.pump();
      expect(find.text('解码 0.7 ms'), findsOneWidget);

      await update(
        const WorkbenchSession(
          ready: true,
          path: 'relay',
          width: 1920,
          encodeMs: double.nan,
          rttMs: -1,
          fps: 0,
          bitrateMbps: .004,
        ),
      );
      for (final label in [
        '路径 Relay',
        '分辨率 —',
        '帧率 0 FPS',
        '码率 <0.01 Mbps',
        '编码 —',
        '网络 RTT —',
        '解码 —',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
      for (final fps in [60, 90, 120, 144]) {
        await update(WorkbenchSession(ready: true, fps: fps));
        expect(find.text('帧率 $fps FPS'), findsOneWidget);
      }
      await update(const WorkbenchSession(ready: true, path: 'IPv6'));
      expect(find.text('路径 —'), findsOneWidget);
      await update(const WorkbenchSession(ready: true));
      for (final label in ['路径', '分辨率', '帧率', '码率', '编码', '网络 RTT', '解码']) {
        expect(find.text('$label —'), findsOneWidget);
      }
      expect(find.textContaining('1920×1080'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'two thumbs hold gamepad controls independently and release at toggle',
    (t) async {
      final events = <(String, Map<String, dynamic>)>[];
      await launch(
        t,
        StreamWorkbench(
          deviceName: '主机',
          session: const WorkbenchSession(
            ready: true,
            path: 'lan',
            rttMs: 12,
            fps: 59.4,
            bitrateMbps: .1718236472945,
            capabilities: {'input'},
          ),
          onInput: (type, p) async => events.add((type, p)),
        ),
      );
      for (final reading in [
        '路径 LAN',
        '网络 RTT 12 ms',
        '帧率 59.4 FPS',
        '码率 0.17 Mbps',
      ]) {
        expect(find.text(reading), findsOneWidget);
      }
      await t.tap(find.byTooltip('虚拟手柄'));
      await t.pump();
      final a = await t.startGesture(
        t.getCenter(find.byKey(const Key('pad-A'))),
      );
      final x = await t.startGesture(
        t.getCenter(find.byKey(const Key('pad-X'))),
      );
      await t.pump();
      expect(events.map((e) => e.$2['usage']), [44, 8]);
      await a.up();
      await t.pump();
      expect(events.last.$2, {'usage': 44, 'down': false});
      await t.tap(find.byTooltip('虚拟手柄'));
      await t.pumpAndSettle();
      expect(events.last.$1, 'input.state');
      expect(events.last.$2, {'keys': [], 'buttons': []});
      await x.up();
    },
  );
  testWidgets(
    'native gamepad connect/state/disconnect wire is isolated from control messages',
    (t) async {
      final frames = <Uint8List>[];
      await launch(
        t,
        StreamWorkbench(
          deviceName: '主机',
          session: const WorkbenchSession(
            ready: true,
            capabilities: {'gamepad'},
          ),
          onGamepad: (b) async => frames.add(b),
        ),
      );
      await t.tap(find.byTooltip('虚拟手柄'));
      await t.pump();
      await t.tap(find.byKey(const Key('pad-B')));
      await t.pump();
      expect(frames.first.first, 0x10);
      expect(frames[1][10], 0x20);
      await t.tap(find.byTooltip('虚拟手柄'));
      await t.pumpAndSettle();
      expect(frames.last.first, 0x12);
    },
  );
  testWidgets(
    'layout editor drags, remaps, exports cloud-compatible fields and saves local style',
    (t) async {
      String? local;
      Map<String, dynamic>? stored;
      int? revision;
      await launch(
        t,
        StreamWorkbench(
          deviceName: '练习',
          practice: true,
          loadConfig: () async => {
            'revision': 9,
            'preferences': {'target_fps': '60'},
          },
          saveConfig: (r, p) async {
            revision = r;
            stored = p;
          },
          saveLocalLayout: (s) async => local = s,
        ),
      );
      await t.tap(find.byTooltip('编辑键位'));
      await t.pumpAndSettle();
      final key = find.byKey(const Key('edit-interact'));
      final before = t.getCenter(key);
      await t.drag(key, const Offset(-80, -40));
      await t.pump();
      expect(t.getCenter(key).dx, lessThan(before.dx - 30));
      await t.tap(find.text('HID 8'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextFormField).first, '开门');
      await t.enterText(find.byType(TextFormField).last, '9');
      await t.tap(find.text('应用'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('配置菜单'));
      await t.pumpAndSettle();
      await t.tap(find.text('同步当前方案'));
      await t.pumpAndSettle();
      expect(revision, 9);
      expect(stored!['target_fps'], '60');
      final synced = LayoutBook.parse(stored!['gaming']);
      expect(synced.active!.keys.first.usage, 9);
      await t.tap(find.text('应用布局'));
      await t.pumpAndSettle();
      expect(LayoutBook.decode(local!).active!.keys.first.label, '开门');
      expect(find.byKey(const Key('overlay-interact')), findsOneWidget);
    },
  );
}
