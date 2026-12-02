import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/terminal/terminal_transport.dart';
import 'package:remote_mobile/terminal/terminal_workspace.dart';
import 'package:terminal_view/terminal_view.dart' as vt;
import 'fixture.dart';

const enter = '打开工作台';

Future<void> mount(WidgetTester tester, FixtureTransport port) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) =>
                    TerminalWorkspacePage(transport: port, deviceName: '设计工作站'),
              ),
            ),
            child: const Text(enter),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text(enter));
  await tester.pumpAndSettle();
}

Future<void> click(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('unavailable route exposes no interactive terminal or spawning', (
    tester,
  ) async {
    final port = FixtureTransport(available: false);
    addTearDown(port.dispose);
    await mount(tester, port);
    expect(find.text('终端暂不可用'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == '新建终端',
            ),
          )
          .onPressed,
      isNull,
    );
    expect(port.calls, isEmpty);
    await click(tester, find.byTooltip('返回'));
    expect(find.text(enter), findsOneWidget);
  });

  testWidgets('demo sessions display as echo demos in tabs and inventory', (
    tester,
  ) async {
    final port = FixtureTransport();
    addTearDown(port.dispose);
    const demo = TerminalTab(
      id: 'demo-tab',
      number: 1,
      title: '演示会话',
      shell: 'demo',
      cwd: '/',
      cols: 80,
      rows: 24,
      attached: false,
      uptimeMs: 3000,
      state: 'running',
      firstSeq: 0,
      nextSeq: 0,
    );
    port.tabs[demo.id] = demo;
    await mount(tester, port);
    await click(tester, find.text('查看后台会话'));
    expect(find.textContaining('· 回显演示'), findsOneWidget);
    await click(tester, find.text('演示会话'));
    expect(find.text('回显演示'), findsOneWidget);
    expect(find.textContaining('/'), findsNothing);
  });

  testWidgets(
    'new, switch, rename and resume a background tab, keep and stop independently',
    (tester) async {
      final port = FixtureTransport()..add('构建日志');
      addTearDown(port.dispose);
      await mount(tester, port);
      expect(port.calls, ['list']);
      await click(tester, find.text('查看后台会话'));
      expect(find.textContaining('运行中 · 1 分 5 秒'), findsOneWidget);
      await click(tester, find.text('构建日志'));
      expect(port.attached, {'tab-1'});
      expect(find.text('zsh   /Users/demo'), findsOneWidget);
      expect(find.byTooltip('/bin/zsh\n/Users/demo'), findsOneWidget);
      await click(tester, find.byTooltip('新建终端'));
      expect(port.attached, {'tab-1', 'tab-2'});
      await click(tester, find.byKey(const ValueKey('tab-tab-1')));
      await click(tester, find.byTooltip('标签操作'));
      await click(tester, find.text('重命名'));
      await tester.enterText(find.byType(TextField), '安装日志');
      await click(tester, find.text('保存'));
      expect(find.text('安装日志'), findsOneWidget);
      await click(tester, find.byTooltip('标签操作'));
      await click(tester, find.text('关闭标签'));
      expect(find.text('停止并结束会话'), findsOneWidget);
      await click(tester, find.text('保持后台运行（下次连上继续）'));
      expect(port.tabs.keys, contains('tab-1'));
      expect(port.attached, {'tab-2'});
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('离开终端工作台？'), findsOneWidget);
      await click(tester, find.text('停止并结束会话'));
      expect(find.text(enter), findsOneWidget);
      expect(
        port.calls,
        containsAllInOrder([
          'rename tab-1 安装日志',
          'detach tab-1',
          'close tab-2',
        ]),
      );
      expect(port.tabs.keys, ['tab-1']);
    },
  );

  testWidgets(
    'Ctrl latch and mobile shortcut strip send exact VT bytes with explicit paste',
    (tester) async {
      final port = FixtureTransport();
      addTearDown(port.dispose);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': '中文'};
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await mount(tester, port);
      expect(find.text('在「设计工作站」上新建终端会话。'), findsOneWidget);
      await click(tester, find.text('新建会话'));
      await click(tester, find.byKey(const ValueKey('shortcut-Ctrl')));
      final terminal = tester
          .widget<vt.TerminalView>(find.byType(vt.TerminalView))
          .terminal;
      terminal.textInput('c');
      await tester.pump();
      for (final key in ['Esc', 'Tab', '↑', '↓', '←', '→', '|', '~', '粘贴']) {
        final control = find.byKey(ValueKey('shortcut-$key'));
        await tester.ensureVisible(control);
        await click(tester, control);
      }
      expect(port.writes.map((w) => utf8.decode(w.$2)).toList(), [
        '\x03',
        '\x1b',
        '\t',
        '\x1b[A',
        '\x1b[B',
        '\x1b[D',
        '\x1b[C',
        '|',
        '~',
        '中文',
      ]);
      expect(port.calls.any((c) => c.startsWith('resize tab-1 ')), isTrue);
    },
  );

  testWidgets(
    'portrait and short landscape keyboard area keep the VT view reachable',
    (tester) async {
      final port = FixtureTransport();
      addTearDown(port.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 760);
      addTearDown(tester.view.reset);
      await mount(tester, port);
      await click(tester, find.text('新建会话'));
      expect(
        tester.getSize(find.byType(vt.TerminalView)).height,
        greaterThan(220),
      );
      tester.view.physicalSize = const Size(760, 330);
      tester.view.viewInsets = const FakeViewPadding(bottom: 120);
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byType(vt.TerminalView)).height,
        greaterThan(50),
      );
      expect(tester.takeException(), isNull);
      port.online(false);
      await tester.pumpAndSettle();
      expect(find.textContaining('连接已中断'), findsOneWidget);
      expect(
        tester.widget<vt.TerminalView>(find.byType(vt.TerminalView)).readOnly,
        isTrue,
      );
      await click(tester, find.byTooltip('返回'));
      expect(find.text('重新连接设备后可结束远端会话。'), findsOneWidget);
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, '停止并结束会话'))
            .enabled,
        isFalse,
      );
      await click(tester, find.text('保持后台运行（下次连上继续）'));
      expect(find.text(enter), findsOneWidget);
      expect(port.calls.any((c) => c.startsWith('close')), isFalse);
    },
  );
}
