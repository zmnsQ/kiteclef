import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/ui/flat_art.dart' show KiteMark;
import 'package:remote_desktop/ui/session_chrome.dart';

void main() {
  testWidgets(
    'status never intercepts input; launcher drag does not open menu',
    (tester) async {
      var inputs = 0;
      var toggles = 0;
      var show = true;
      var open = false;
      late StateSetter change;
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(800, 450));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                change = setState;
                return Stack(
                  children: [
                    Positioned.fill(
                      child: Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (_) => inputs++,
                        child: const ColoredBox(color: Colors.black),
                      ),
                    ),
                    Positioned.fill(
                      child: SessionChrome(
                        showStatus: show,
                        menuOpen: open,
                        onToggleMenu: () => setState(() {
                          open = !open;
                          toggles++;
                        }),
                        status: const SizedBox(width: 220, height: 28),
                        menu: TextButton(
                          onPressed: () => setState(() {
                            show = !show;
                            open = false;
                          }),
                          child: const Text('隐藏/显示状态栏'),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      const statusKey = Key('session-passive-status');
      const launcherKey = Key('session-floating-launcher');
      const buttonKey = Key('session-open-controls');
      final status = find.byKey(statusKey);
      final launcher = find.byKey(launcherKey);
      final button = find.byKey(buttonKey);
      final mark = find.descendant(of: button, matching: find.byType(KiteMark));
      expect(mark, findsOneWidget);
      final statusCenter = tester.getCenter(status);
      await tester.tapAt(statusCenter);
      expect(inputs, 1);
      expect(toggles, 0);
      final before = tester.getCenter(launcher);
      await tester.drag(launcher, const Offset(-285, 140));
      await tester.pump();
      expect(tester.getCenter(launcher).dx, lessThan(before.dx));
      expect(tester.getCenter(launcher).dy, greaterThan(before.dy));
      expect(toggles, 0);
      expect(inputs, 1);
      await tester.binding.setSurfaceSize(const Size(320, 200));
      await tester.pump();
      final small = tester.getRect(launcher);
      expect(small.left, greaterThanOrEqualTo(0));
      expect(small.right, lessThanOrEqualTo(320));
      expect(small.bottom, lessThanOrEqualTo(200));
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(toggles, 1);
      expect(mark, findsOneWidget);
      expect(find.byKey(const Key('session-floating-menu')), findsOneWidget);
      await tester.tap(find.text('隐藏/显示状态栏'));
      await tester.pumpAndSettle();
      expect(status, findsNothing);
      expect(tester.getRect(launcher), small);
      change(() => show = true);
      await tester.pump();
      await tester.tapAt(tester.getCenter(status));
      expect(inputs, 2);
    },
  );
}
