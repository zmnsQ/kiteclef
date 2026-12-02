import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/ui/file_browser.dart';

void main() {
  testWidgets(
    'Two restricted folders support multi-select and confirm destructive actions',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(960, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final log = <({String method, Map<String, dynamic> p})>[];
      Future<Map<String, dynamic>> rpc(
        String m, [
        Map<String, dynamic> p = const {},
      ]) async {
        log.add((method: m, p: p));
        if (m == 'fs.status') {
          return {'shared': true, 'name': p['side'], 'lease': p['side']};
        }
        if (m == 'fs.list') {
          return {
            'entries': [
              for (final x in ['alpha', 'beta'])
                {'path': '${p['side']}-$x', 'kind': 'file', 'size': 25},
            ],
          };
        }
        return m == 'fs.job' ? {'state': 'idle'} : {'job_id': 'j'};
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FileBrowser(
              rpc: rpc,
              maySend: true,
              mayReceive: true,
              pickDirectory: () async => null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('local-alpha'));
      await tester.tap(find.text('local-beta'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('fs-copy-local')));
      await tester.pumpAndSettle();
      final copy = log.singleWhere((e) => e.method == 'fs.copy').p;
      expect(copy['paths'], unorderedEquals(['local-alpha', 'local-beta']));
      expect(copy, containsPair('source_lease', 'local'));
      expect(copy, containsPair('destination_lease', 'remote'));
      await tester.tap(find.text('local-alpha'));
      await tester.tap(find.text('local-beta'));
      await tester.pump();
      await tester.tap(find.byTooltip('删除所选').first);
      await tester.pumpAndSettle();
      expect(find.text('永久删除 2 项？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(log.where((e) => e.method == 'fs.delete'), isEmpty);
      await tester.tap(find.byTooltip('删除所选').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fs-confirm-delete')));
      await tester.pumpAndSettle();
      final delete = log.singleWhere((e) => e.method == 'fs.delete').p;
      expect(delete, containsPair('confirmed', true));
      expect(delete['lease'], 'local');
      expect(delete['paths'], ['local-alpha', 'local-beta']);
    },
  );

  testWidgets(
    'Narrow folders retain selection and withhold remote reads without permission',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(410, 540));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final remoteReads = <String>[];
      Future<Map<String, dynamic>> rpc(
        String m, [
        Map<String, dynamic> p = const {},
      ]) async {
        if (m == 'fs.status') {
          return {'shared': true, 'lease': 'selected', 'name': 'share'};
        }
        if (m == 'fs.list') {
          if (p['side'] == 'remote') remoteReads.add(m);
          return {
            'entries': [
              {'path': 'note', 'kind': 'file', 'size': 8},
            ],
          };
        }
        return {'state': 'idle'};
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FileBrowser(
              rpc: rpc,
              maySend: true,
              mayReceive: false,
              pickDirectory: () async => null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('note'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('对方'));
      await tester.pumpAndSettle();
      expect(find.text('对方仅开放接收文件'), findsOneWidget);
      expect(remoteReads, isEmpty);
      await tester.tap(find.text('本机'));
      await tester.pumpAndSettle();
      expect(find.text('发送到对方 (1)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'Dragging folder selections and files across panes respects direction, target and conflicts',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 620));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final copies = <Map<String, dynamic>>[];
      Map<String, dynamic> state = {'state': 'idle'};
      Future<Map<String, dynamic>> rpc(
        String method, [
        Map<String, dynamic> p = const {},
      ]) async {
        if (method == 'fs.status') {
          return {'shared': true, 'lease': p['side'], 'name': p['side']};
        }
        if (method == 'fs.list') {
          final local = p['side'] == 'local';
          return {
            'entries': [
              {
                'path': local ? 'archive' : 'drop',
                'kind': 'directory',
                'size': 0,
              },
              {
                'path': local ? 'a.txt' : 'answer.txt',
                'kind': 'file',
                'size': 3,
              },
            ],
          };
        }
        if (method == 'fs.copy') {
          copies.add(p);
          state = copies.length == 1
              ? {'state': 'complete', 'files': 2, 'bytes': 6, 'total': 6}
              : {
                  'state': 'failed',
                  'path': 'answer.txt',
                  'error': 'DESTINATION_EXISTS',
                  'bytes': 0,
                  'total': 3,
                };
          return {'job_id': 'j'};
        }
        return state;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FileBrowser(
              rpc: rpc,
              maySend: true,
              mayReceive: true,
              pickDirectory: () async => null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> drag(Finder from, Offset to) async {
        final start = tester.getCenter(from);
        final gesture = await tester.startGesture(
          start,
          kind: PointerDeviceKind.mouse,
        );
        await gesture.moveTo(start + Offset(to.dx > start.dx ? 30 : -30, 0));
        await tester.pump();
        await gesture.moveTo(to);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
      }

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('fs-drag-local-archive')),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.tap(find.text('a.txt'));
      await tester.pumpAndSettle();
      await drag(find.text('a.txt'), tester.getCenter(find.text('drop')));
      expect(copies, hasLength(1));
      expect(copies.first['paths'], unorderedEquals(['archive', 'a.txt']));
      expect(copies.first, containsPair('side', 'local'));
      expect(copies.first, containsPair('destination', 'drop'));
      expect(find.textContaining('已校验 2 个文件'), findsOneWidget);
      final area = tester.getRect(find.byKey(const ValueKey('fs-drop-local-')));
      await drag(
        find.text('answer.txt'),
        Offset(area.center.dx, area.bottom - 85),
      );
      expect(copies, hasLength(2));
      expect(copies.last, containsPair('side', 'remote'));
      expect(copies.last, containsPair('destination', ''));
      expect(copies.last['paths'], ['answer.txt']);
      expect(find.textContaining('“answer.txt” · 目标已有同名文件'), findsOneWidget);
      await drag(find.text('a.txt'), tester.getCenter(find.text('archive')));
      expect(copies, hasLength(2));
      expect(tester.takeException(), isNull);
    },
  );
}
