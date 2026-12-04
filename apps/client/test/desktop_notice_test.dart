import "dart:ui" show PointerDeviceKind;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/ui/design.dart';

void main() {
  final card = find.byKey(const ValueKey('desktop-notice'));
  final close = find.byTooltip('关闭通知');

  testWidgets(
    'short notices hug the bottom-right and leave other controls clickable',
    (t) async {
      final nav = GlobalKey<NavigatorState>();
      var taps = 0;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1000, 650);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          navigatorKey: nav,
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomLeft,
              child: TextButton(
                onPressed: () => taps++,
                child: const Text('发送'),
              ),
            ),
          ),
        ),
      );
      showDeskNotice(
        nav.currentState!.overlay!,
        const DeskNotice('协助码已复制', kind: NoticeKind.success),
      );
      await t.pump();
      final wide = t.getRect(card);
      expect(wide.width, lessThan(300));
      expect(wide.height, lessThan(72));
      expect(wide.right, 984);
      expect(wide.bottom, 634);
      expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
      await t.tap(find.text('发送'));
      expect(taps, 1);
      t.view.physicalSize = const Size(300, 320);
      await t.pump();
      final narrow = t.getRect(card);
      expect(narrow.right, 284);
      expect(narrow.bottom, 304);
      expect(narrow.left, greaterThanOrEqualTo(12));
      await t.tap(close);
      await t.pump();
      expect(card, findsNothing);
    },
  );

  testWidgets(
    'long notices at large text scale scroll in a narrow window and keep dismiss visible',
    (t) async {
      final nav = GlobalKey<NavigatorState>();
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(300, 260);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final text = '连接状态发生变化。' * 32;
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              accessibleNavigation: true,
              textScaler: const TextScaler.linear(2),
            ),
            child: child!,
          ),
          home: const Scaffold(body: SizedBox.expand()),
        ),
      );
      showDeskNotice(
        nav.currentState!.overlay!,
        DeskNotice(text, kind: NoticeKind.warning),
      );
      await t.pump();
      final viewport = t.getRect(card);
      expect(viewport.left, greaterThanOrEqualTo(12));
      expect(viewport.height, lessThan(170));
      expect(viewport.contains(t.getCenter(close)), isTrue);
      final scrollable = find.descendant(
        of: card,
        matching: find.byType(Scrollable),
      );
      final position = t.state<ScrollableState>(scrollable).position;
      expect(position.maxScrollExtent, greaterThan(0));
      await t.drag(scrollable, const Offset(0, -85));
      await t.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(find.bySemanticsLabel('提醒。$text'), findsOneWidget);
      await t.pump(const Duration(minutes: 1));
      expect(card, findsOneWidget);
      await t.tap(close);
      await t.pump();
      expect(card, findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'notices queue in order, coalesce duplicates, and an action runs exactly once',
    (t) async {
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(
        MaterialApp(navigatorKey: nav, home: const Scaffold()),
      );
      final overlay = nav.currentState!.overlay!;
      var retried = 0;
      showDeskNotice(overlay, const DeskNotice('路径已改变'));
      showDeskNotice(overlay, const DeskNotice('路径已改变'));
      showDeskNotice(
        overlay,
        const DeskNotice('连接失败', kind: NoticeKind.error),
        action: (label: '重试', onPressed: () => retried++),
      );
      await t.pump();
      expect(find.byIcon(Icons.info_outline_rounded), findsOneWidget);
      await t.pump(const Duration(seconds: 6));
      await t.pump();
      expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
      await t.tap(find.text('重试'));
      await t.pump();
      expect(retried, 1);
      expect(card, findsNothing);
    },
  );

  testWidgets(
    'an error raised in a modal is visible there without closing it',
    (t) async {
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: Builder(
            builder: (ctx) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: ctx,
                  builder: (dialogContext) => AlertDialog(
                    title: const Text('设备设置'),
                    actions: [
                      TextButton(
                        onPressed: () => action(
                          dialogContext,
                          () async => throw StateError('failure'),
                        ),
                        child: const Text('保存'),
                      ),
                    ],
                  ),
                ),
                child: const Text('打开设置'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('打开设置'));
      await t.pumpAndSettle();
      await t.tap(find.text('保存'));
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
      await t.tap(close);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
    },
  );

  testWidgets('identical messages retain each pending action', (t) async {
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(MaterialApp(navigatorKey: nav, home: const Scaffold()));
    const notice = DeskNotice('文件已送达', kind: NoticeKind.file);
    final chosen = <int>[];
    for (final index in [1, 2]) {
      showDeskNotice(
        nav.currentState!.overlay!,
        notice,
        action: (label: '打开', onPressed: () => chosen.add(index)),
      );
    }
    await t.pump();
    await t.tap(find.text('打开'));
    await t.pump();
    await t.tap(find.text('打开'));
    await t.pump();
    expect(chosen, [1, 2]);
    expect(card, findsNothing);
  });

  testWidgets('hover pauses timeout and keyboard focus can dismiss a notice', (
    t,
  ) async {
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(MaterialApp(navigatorKey: nav, home: const Scaffold()));
    showDeskNotice(
      nav.currentState!.overlay!,
      const DeskNotice('收到文件', kind: NoticeKind.file),
    );
    await t.pump();
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: t.getCenter(card));
    await t.pump(const Duration(seconds: 12));
    expect(card, findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(card, findsNothing);
    await mouse.removePointer();
  });
}
