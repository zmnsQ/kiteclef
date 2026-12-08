import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/shell/flat_art.dart' show KiteMark;
import 'package:remote_mobile/workbench/workbench.dart';

void main() {
  testWidgets('remote telemetry lets touches through and can be hidden', (
    tester,
  ) async {
    final calls = <(String, Map<String, dynamic>)>[];
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(800, 450));
    await tester.pumpWidget(
      MaterialApp(
        home: StreamWorkbench(
          deviceName: 'Demo desktop',
          session: const WorkbenchSession(
            ready: true,
            width: 1920,
            height: 1080,
            path: 'lan',
            rttMs: 7,
            capabilities: {'input'},
          ),
          onInput: (type, payload) async => calls.add((type, payload)),
          video: const ColoredBox(color: Colors.black),
        ),
      ),
    );
    await tester.pump();
    final status = find.byKey(const Key('mobile-passive-status'));
    final launcher = find.byKey(const Key('mobile-floating-launcher'));
    expect(
      find.descendant(of: launcher, matching: find.byType(KiteMark)),
      findsOneWidget,
    );
    await tester.tapAt(tester.getCenter(status));
    await tester.pump();
    expect(
      calls.where((c) => c.$1 == 'input.button').map((c) => c.$2['down']),
      [true, false],
    );
    calls.clear();
    final before = tester.getCenter(launcher);
    await tester.drag(launcher, const Offset(-220, 75));
    await tester.pump();
    expect(tester.getCenter(launcher).dx, lessThan(before.dx));
    expect(calls, isEmpty);
    expect(find.byKey(const Key('mobile-status-toggle')), findsNothing);
    await tester.tap(find.byKey(const Key('mobile-open-controls')));
    await tester.pumpAndSettle();
    final toggle = find.byKey(const Key('mobile-status-toggle'));
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(status, findsNothing);
    await tester.tap(find.byTooltip('关闭设置'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stream-surface')), findsOneWidget);
    expect(launcher, findsOneWidget);
  });
}
