import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/device_access.dart';

import 'pairing_test.dart' show PairDesk, layout, peerId;

class _Access extends PairDesk {
  final calls = <(String, Obj)>[];
  List<String>? apps = ['studio', 'player'];
  bool? ax;
  List<String> background = [];
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    calls.add((method, params));
    if (method == 'account.tools.apps') {
      return {
        'background_actions': {'supported': true, 'accessibility': ax},
        'apps': [
          {'identifier': 'studio', 'name': '调色台'},
          {'identifier': 'other', 'name': '其他应用'},
        ],
      };
    }
    return {
      if (ax != null) 'background_apps': background,
      'apps': apps,
      'ports': [
        {'name': '本机服务', 'local_role': 'target', 'local_port': 8080},
      ],
    };
  }
}

void main() {
  testWidgets(
    'local AX and viewing rights gate enabling background operations; revoke works after permission is lost',
    (t) async {
      final d = _Access()..ax = true;
      await layout(
        t,
        Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDeviceAccess(ctx, d, peerId, '工作室'),
            child: const Text('管理权限'),
          ),
        ),
      );
      Future<void> open() async {
        await t.tap(find.text('管理权限'));
        await t.pumpAndSettle();
      }

      Future<void> choose() async {
        await t.ensureVisible(find.text('调色台'));
        await t.tap(find.text('调色台'));
        await t.pumpAndSettle();
        await t.ensureVisible(find.text('保存共享设置'));
        await t.tap(find.text('保存共享设置'));
        await t.pumpAndSettle();
      }

      await open();
      expect(
        t
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, '其他应用'),
            )
            .onChanged,
        isNull,
      );
      await choose();
      expect(d.calls.last.$2, {
        'peer_id': peerId,
        'background_apps': ['studio'],
      });
      d
        ..ax = false
        ..background = ['studio'];
      await open();
      await choose();
      expect(d.calls.last.$2, {'peer_id': peerId, 'background_apps': []});
      d.dispose();
    },
  );
  testWidgets(
    'explicit deny and default window sharing remain distinct on reload',
    (t) async {
      final d = _Access()..apps = null;
      await layout(
        t,
        Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDeviceAccess(ctx, d, peerId, '工作室'),
            child: const Text('管理权限'),
          ),
        ),
      );
      Future<void> change(String label) async {
        await t.tap(find.text('管理权限'));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('app-share-mode')));
        await t.pumpAndSettle();
        await t.tap(find.text(label).last);
        await t.pumpAndSettle();
        await t.tap(find.text('保存共享设置'));
        await t.pumpAndSettle();
      }

      await change('不共享任何窗口');
      expect(d.calls.last.$2, {'peer_id': peerId, 'apps': []});
      d.apps = [];
      await change('本机可共享的普通窗口');
      expect(d.calls.last.$2, {'peer_id': peerId, 'apps': null});
      d.dispose();
    },
  );
  testWidgets(
    'revoking one remembered app preserves the other app and exact local-port grants',
    (t) async {
      final d = _Access();
      await layout(
        t,
        Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDeviceAccess(ctx, d, peerId, '工作室'),
            child: const Text('管理权限'),
          ),
        ),
      );
      await t.tap(find.text('管理权限'));
      await t.pumpAndSettle();
      expect(find.text('本机服务 · 127.0.0.1:8080'), findsOneWidget);
      await t.tap(find.text('studio'));
      await t.pump();
      await t.tap(find.text('撤销所选授权'));
      await t.pumpAndSettle();
      expect(d.calls.where((c) => c.$1 == 'account.tools.set').single.$2, {
        'peer_id': peerId,
        'apps': ['player'],
      });
      d.dispose();
    },
  );
}
