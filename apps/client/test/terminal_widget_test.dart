import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/terminal.dart';
import 'package:remote_desktop/ui/devices.dart' show PairDialog;

import 'pairing_test.dart' show PairDesk, layout, remoteDevice;

import 'package:terminal_view/terminal_view.dart' as vt;

void main() {
  testWidgets(
    'Host grants only the new tools explicitly selected for this visit',
    (t) async {
      final d = PairDesk();
      final request = {
        'sid': 'current',
        'peer_name': '绘图工作站',
        'grant_id': 'assistance',
        'scopes': ['view', 'terminal', 'seamless'],
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 3))
            .toIso8601String(),
      };
      d.invite = request;
      await layout(
        t,
        Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDialog<void>(
              context: ctx,
              builder: (_) => PairDialog(d, remoteDevice, invite: request),
            ),
            child: const Text('访问请求'),
          ),
        ),
      );
      await t.tap(find.text('访问请求'));
      await t.pumpAndSettle();
      final terminal = find.widgetWithText(FilterChip, '远程终端');
      final seamless = find.widgetWithText(FilterChip, '融合桌面');
      expect(t.widget<FilterChip>(terminal).selected, isFalse);
      expect(t.widget<FilterChip>(seamless).selected, isFalse);
      await t.tap(terminal);
      await t.pump();
      await t.tap(find.byKey(const Key('pair-submit')));
      await t.pumpAndSettle();
      expect(d.attempts.single['scopes'], {'view', 'terminal'});
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );
  testWidgets(
    'Demo terminal renders split UTF8 and ANSI per tab, detaches and restores confirmed output without replaying input',
    (t) async {
      final bus = StreamController<NodeEvent>.broadcast(sync: true);
      addTearDown(bus.close);
      final calls = <({String m, Obj p})>[];
      final tabs = <String, Obj>{};
      var count = 0;
      Future<Obj> rpc(String m, [Obj p = const {}]) async {
        calls.add((m: m, p: p));
        final key = p['term_id'];
        if (m == 'terminal.list') return {'tabs': tabs.values.toList()};
        if (m == 'terminal.open') {
          count++;
          final id =
              '550e8400-e29b-41d4-a716-${count.toString().padLeft(12, '0')}';
          final tab = {
            'term_id': id,
            'number': count,
            'title': '标签 $count',
            'shell': count == 1 ? 'demo' : '/bin/zsh',
            'cwd': count == 1 ? '/' : '/Users/editor/project',
            'state': {'state': 'running'},
          };
          tabs[id] = tab;
          return {'term': tab};
        }
        if (m == 'terminal.close') tabs.remove(key);
        return {'term': tabs[key]};
      }

      Future<void> pump(String sid) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TerminalConsole(
                key: ValueKey(sid),
                sid: sid,
                rpc: rpc,
                events: bus.stream,
              ),
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 150));
      }

      await pump('first');
      expect(find.text('暂无终端标签'), findsOneWidget);
      expect(calls.map((e) => e.m), ['terminal.list']);
      await t.tap(find.byKey(const Key('terminal-new')));
      await t.pump();
      expect(find.text('回显演示 · 运行中'), findsOneWidget);
      final first = tabs.keys.single;
      final bytes = utf8.encode('\x1b[31m红\x1b[0mZ');
      void emit(String sid, int seq, List<int> bytes) => bus.add(
        NodeEvent('terminal.output', {
          'sid': sid,
          'generation': 1,
          'term_id': first,
          'seq': seq,
          'data': base64Encode(bytes),
        }),
      );
      emit('other', 0, utf8.encode('ignored'));
      emit('first', 0, bytes.sublist(0, 6));
      emit('first', 6, bytes.sublist(6));
      emit('first', 0, bytes);
      await t.pump();
      vt.Terminal term() =>
          t.widget<vt.TerminalView>(find.byType(vt.TerminalView)).terminal;
      expect(term().buffer.getText(), contains('红Z'));
      expect(term().buffer.getText(), isNot(contains('ignored')));
      expect(
        term().buffer.lines[0].getForeground(0),
        isNot(term().buffer.lines[0].getForeground(2)),
      );
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      term().textInput('background');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      term().textInput('hi');
      await t.pump();
      expect(
        utf8.decode(
          base64Decode(
            calls.lastWhere((x) => x.m == 'terminal.data').p['data'],
          ),
        ),
        'hi',
      );
      await t.tap(find.text('挂到后台'));
      await t.pump();
      expect(
        calls.lastWhere((x) => x.m == 'terminal.detach').p['term_id'],
        first,
      );
      await t.tap(find.text('标签 1'));
      await t.pump();
      expect(
        calls.lastWhere((x) => x.m == 'terminal.attach').p['since_seq'],
        bytes.length,
      );
      await t.tap(find.byKey(const Key('terminal-new')));
      await t.pump();
      expect(tabs, hasLength(2));
      expect(find.text('标签 2'), findsOneWidget);
      expect(
        find.text('/bin/zsh · 启动目录 /Users/editor/project · 运行中'),
        findsOneWidget,
      );
      await t.tap(find.text('关闭标签'));
      await t.pumpAndSettle();
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(tabs, hasLength(2));
      await t.tap(find.text('关闭标签'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(TextButton, '保持后台运行'));
      await t.pumpAndSettle();
      expect(tabs, hasLength(2));
      expect(find.byType(vt.TerminalView), findsNothing);
      await t.tap(find.text('标签 2'));
      await t.pump();
      await t.tap(find.text('关闭标签'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, '彻底结束'));
      await t.pumpAndSettle();
      expect(tabs, hasLength(1));
      expect(find.textContaining('550e8400'), findsNothing);
      await pump('reauthorized');
      expect(find.text('标签 1'), findsOneWidget);
      expect(find.byType(vt.TerminalView), findsNothing);
      await t.tap(find.text('标签 1'));
      await t.pump();
      expect(calls.where((x) => x.m == 'terminal.data'), hasLength(1));
      expect(
        calls
            .lastWhere((x) => x.m == 'terminal.attach')
            .p
            .containsKey('since_seq'),
        false,
      );
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(milliseconds: 200));
    },
  );
}
