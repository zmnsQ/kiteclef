import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/device_access.dart';

class _Policy extends DeskController {
  _Policy({required this.selected});
  final bool selected;
  Obj? written;

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    switch (method) {
      case 'account.tools.get':
        return {
          'ports': <Obj>[],
          'apps': selected ? ['example.app'] : null,
          'background_apps': <String>[],
          if (!selected) 'badge_apps': ['example.app'],
        };
      case 'account.tools.apps':
        return {
          'apps': [
            {'identifier': 'example.app', 'name': 'Example'},
          ],
          'dock_badges': {'supported': true, 'accessibility': true},
        };
      case 'account.tools.set':
        written = params;
        return {};
      default:
        throw StateError('Unexpected method $method');
    }
  }
}

void main() {
  Future<Finder> open(WidgetTester tester, _Policy d) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => showDeviceAccess(ctx, d, 'peer', 'Peer'),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final badge = find.byKey(const ValueKey('dock-badge:example.app'));
    await tester.ensureVisible(badge);
    return badge;
  }

  testWidgets('badge defaults off and saves only separate local rule', (
    tester,
  ) async {
    final d = _Policy(selected: true);
    addTearDown(d.dispose);
    final badge = await open(tester, d);
    expect(tester.widget<CheckboxListTile>(badge).value, isFalse);
    await tester.tap(badge);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存共享设置'));
    await tester.pumpAndSettle();
    expect(d.written, {
      'peer_id': 'peer',
      'badge_apps': ['example.app'],
    });
  });

  testWidgets('broad share permits revocation, not adding a badge', (
    tester,
  ) async {
    final d = _Policy(selected: false);
    addTearDown(d.dispose);
    final badge = await open(tester, d);
    expect(tester.widget<CheckboxListTile>(badge).value, isTrue);
    await tester.tap(badge);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(badge).onChanged, isNull);
    await tester.tap(find.text('保存共享设置'));
    await tester.pumpAndSettle();
    expect(d.written, {'peer_id': 'peer', 'badge_apps': <String>[]});
  });
}
