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
    'shows first-frame wait over live browser and offers retry after timeout',
    (tester) async {
      const video = ColoredBox(color: Colors.black);
      await launch(
        tester,
        const StreamWorkbench(
          deviceName: '工作站',
          video: video,
          session: WorkbenchSession(
            ready: true,
            waitingForVideo: true,
            status: '等待对端首帧',
          ),
        ),
      );
      expect(find.text('等待对端首帧'), findsOneWidget);
      bool retry = false;
      await tester.pumpWidget(
        MaterialApp(
          home: StreamWorkbench(
            deviceName: '工作站',
            video: video,
            session: const WorkbenchSession(status: '未收到可解码的画面，请重新连接'),
            onRetry: () => retry = true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新连接'));
      expect(retry, isTrue);
    },
  );

  testWidgets(
    'view-only sessions hide remote input, editor and unnegotiated settings',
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
      for (final tip in ['虚拟手柄', '编辑键位', '直触模式', '虚拟键位', '麦克风']) {
        expect(find.byTooltip(tip), findsNothing);
      }
      expect(events, isEmpty);
      expect(find.byTooltip('会话设置'), findsNothing);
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
    'live passive measurements refresh and can be toggled on a narrow screen',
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
        expect(find.text(label), findsOneWidget);
        expect(find.text(label).hitTestable(), findsNothing);
      }
      await t.tap(find.byKey(const Key('mobile-open-controls')));
      await t.pumpAndSettle();
      final toggle = find.byKey(const Key('mobile-status-toggle'));
      await t.tap(toggle);
      await t.pumpAndSettle();
      for (final label in readings) {
        expect(find.text(label), findsNothing);
      }
      await t.tap(toggle);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('关闭设置'));
      await t.pumpAndSettle();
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
    'authorized desktop input retains keyboard and metrics without a simulated controller',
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
      expect(find.byTooltip('虚拟手柄'), findsNothing);
      expect(find.byTooltip('直触模式'), findsNothing);
      await t.tap(find.byKey(const Key('mobile-open-controls')));
      await t.pumpAndSettle();
      expect(find.text('直触'), findsOneWidget);
      await t.ensureVisible(find.text('虚拟键位'));
      await t.tap(find.text('虚拟键位'));
      await t.pumpAndSettle();
      Navigator.of(t.element(find.text('虚拟键位'))).pop();
      await t.pumpAndSettle();
      expect(find.byKey(const Key('pad-A')), findsNothing);
    },
  );

  testWidgets('open settings withdraw actions when the live grant changes', (
    t,
  ) async {
    Widget view(Set<String> caps) => MaterialApp(
      home: StreamWorkbench(
        deviceName: 'Windows',
        session: WorkbenchSession(ready: true, capabilities: caps),
        onControl: (_, _) async {},
      ),
    );
    await t.pumpWidget(view({'microphone', 'clipboard.write'}));
    await t.tap(find.byKey(const Key('mobile-open-controls')));
    await t.pumpAndSettle();
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('发送本机剪贴板'), findsOneWidget);
    await t.pumpWidget(view({}));
    await t.pumpAndSettle();
    expect(find.text('麦克风'), findsNothing);
    expect(find.text('发送本机剪贴板'), findsNothing);
  });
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
