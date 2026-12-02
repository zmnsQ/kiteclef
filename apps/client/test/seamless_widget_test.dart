import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/seamless.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/desktop_tools.dart' show extensionFor;

void main() {
  testWidgets(
    'Shared window selection is explicit and survives refresh; native permission requests require a host action',
    (t) async {
      final bus = StreamController<NodeEvent>.broadcast(sync: true);
      addTearDown(bus.close);
      final shares = <Obj>[], permissions = <String>[];
      bool granted = false;
      Future<Obj> rpc(String m, [Obj p = const {}]) async {
        if (m == 'seamless.status') {
          return {
            'enabled':
                shares.isNotEmpty &&
                (shares.last['window_ids'] as List).isNotEmpty,
            'control': shares.isNotEmpty && shares.last['control'] == true,
            'allow_launch': false,
            'windows': [],
          };
        }
        if (m == 'seamless.local.list') {
          return {
            'windows': [
              {'id': 'win', 'title': '剪辑时间线', 'app_name': '工作室'},
            ],
            'apps': [
              {'id': 'app', 'name': '调色台'},
            ],
            'selected_windows': shares.isEmpty ? [] : shares.last['window_ids'],
            'selected_apps': shares.isEmpty ? [] : shares.last['app_ids'],
            'screen_permission': granted,
            'input_permission': true,
          };
        }
        expect(m, 'seamless.share');
        shares.add(p);
        return {};
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SeamlessWorkspace(
              sid: 's',
              host: true,
              mayControl: true,
              rpc: rpc,
              events: bus.stream,
              requestPermission: (key) async {
                permissions.add(key);
                granted = true;
              },
            ),
          ),
        ),
      );
      await t.pump();
      expect(permissions, isEmpty);
      expect(shares, isEmpty);
      await t.tap(find.text('申请录屏权限'));
      await t.pump();
      expect(permissions, ['screen']);
      await t.tap(find.text('剪辑时间线'));
      await t.tap(find.text('调色台'));
      await t.pump();
      await t.tap(find.byTooltip('刷新窗口'));
      await t.pump();
      expect(
        t
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, '剪辑时间线'),
            )
            .value,
        true,
      );
      await t.tap(find.text('允许操作已选窗口'));
      await t.pump();
      await t.tap(find.byKey(const Key('seamless-share')));
      await t.pump();
      expect(shares.single, {
        'window_ids': ['win'],
        'app_ids': ['app'],
        'control': true,
        'allow_launch': false,
      });
      await t.tap(find.text('停止窗口共享'));
      await t.pump();
      expect(shares.last['window_ids'], isEmpty);
      expect(shares.last['app_ids'], isEmpty);
      expect(shares.last['control'], false);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'Viewer opens an independent window and distinguishes removing local view from closing remote window',
    (t) async {
      final bus = StreamController<NodeEvent>.broadcast(sync: true);
      addTearDown(bus.close);
      const id = '550e8400-e29b-41d4-a716-446655440000';
      var attached = false;
      final actions = <({String m, Obj args})>[];
      Future<Obj> rpc(String m, [Obj p = const {}]) async {
        if (m == 'seamless.status') {
          return {
            'enabled': true,
            'control': true,
            'allow_launch': false,
            'windows': [
              {
                'window_id': id,
                'title': '字幕预览',
                'app_name': '工作室',
                'bounds': {'x': 1, 'y': 2, 'w': 480, 'h': 270},
              },
            ],
            'attached': [
              if (attached) {'window_id': id, 'lease': 37},
            ],
            'apps': [],
          };
        }
        actions.add((m: m, args: p));
        if (m == 'seamless.window.attach') attached = true;
        if (m == 'seamless.window.detach') attached = false;
        return {};
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SeamlessWorkspace(
              sid: 's',
              host: false,
              mayControl: true,
              rpc: rpc,
              events: bus.stream,
              requestPermission: (_) async =>
                  fail('viewer cannot request host permissions'),
            ),
          ),
        ),
      );
      await t.pump();
      expect(actions, isEmpty);
      await t.tap(find.text('独立打开'));
      await t.pump();
      expect(actions.single.m, 'seamless.window.attach');
      await t.tap(find.byTooltip('管理独立窗口'));
      await t.pumpAndSettle();
      await t.tap(find.text('关闭对方窗口'));
      await t.pumpAndSettle();
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(actions, hasLength(1));
      await t.tap(find.byTooltip('管理独立窗口'));
      await t.pumpAndSettle();
      await t.tap(find.text('移除本机窗口'));
      await t.pumpAndSettle();
      expect(actions.last.m, 'seamless.window.detach');
      expect(actions.last.args, {'window_id': id, 'lease': 37});
      expect(find.textContaining(id), findsNothing);
      expect(allScopes, isNot(contains('terminal')));
      expect(allScopes, isNot(contains('seamless')));
      expect(requestableScopes, containsAll(['terminal', 'seamless']));
      expect(extensionFor('terminal'), 'rd.term.v1');
      expect(extensionFor('seamless'), 'rd.seamless.v1');
    },
  );
}
