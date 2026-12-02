import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/state/gaming_layout.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/gaming.dart';

class _Config extends DeskController {
  int revision = 4;
  Obj preferences = {'target_fps': '60'};
  final puts = <Obj>[];
  Completer<void>? readGate;
  @override
  Future<Obj> call(String m, [Obj p = const {}]) async {
    if (m == 'config.get') {
      await readGate?.future;
    } else if (m == 'config.put') {
      puts.add(p);
      if (p['expected_revision'] != revision) {
        throw const RpcFailure('CONFLICT', 'revision changed');
      }
      preferences = p['preferences'];
      revision++;
    } else {
      throw StateError('unexpected RPC: $m');
    }
    return {'revision': revision, 'preferences': Map.of(preferences)};
  }
}

void main() {
  test(
    'layout codec preserves data, clamps moves and accepts empty library',
    () {
      final original = GamingLibrary.initial;
      expect(
        GamingLibrary.fromJson(original.toJson()).toJson(),
        original.toJson(),
      );
      final oldKey = GamingKey.fromJson({
        'id': 'a',
        'label': 'A',
        'usage': 4,
        'x': .1,
        'y': .2,
      });
      expect([oldKey.shape, oldKey.scale, oldKey.opacity], ['key', 1, .82]);
      expect(
        () => GamingKey.fromJson({...oldKey.toJson(), 'opacity': 1.1}),
        throwsFormatException,
      );
      final key = original.current.keys.first.copy(x: -.5, y: 2);
      expect([key.x, key.y], [0, 1]);
      expect(
        GamingLibrary.fromJson({'version': 1, 'selected': '', 'layouts': []})
            .layouts,
        isEmpty,
      );
      expect(
        () => GamingLibrary.fromJson({...original.toJson(), 'version': 2}),
        throwsFormatException,
      );
      expect(
        () => GamingKey.fromJson({...key.toJson(), 'x': double.infinity}),
        throwsFormatException,
      );
      expect(
        () => GamingKey.fromJson({...key.toJson(), 'usage': 1}),
        throwsFormatException,
      );
    },
  );

  test(
    'merge preserves independent edits and both sides of a divergent plan',
    () {
      const base = GamingLibrary.initial;
      final ours = base.replace(base.current.copy(name: '我的移动'));
      final remoteRacing = base.layouts[1].copy(name: '云端赛车');
      final remote = base
          .replace(base.current.copy(name: '另一台的移动'))
          .replace(remoteRacing);
      final merged = GamingLibrary.merge(base, ours, remote);
      expect(
        merged.layouts.map((l) => l.name),
        containsAll(['另一台的移动', '云端赛车', '我的移动（本地副本）']),
      );
      expect(merged.current.name, '我的移动（本地副本）');
      expect(GamingLibrary.merge(base, base, remote).toJson(), remote.toJson());
    },
  );

  testWidgets('drag, edit, create, save CAS and export a versioned layout', (
    t,
  ) async {
    t.view.physicalSize = const Size(1150, 850);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final d = _Config();
    String? exported;
    await t.pumpWidget(
      MaterialApp(
        theme: deskTheme(),
        home: Scaffold(
          body: GamingPage(
            d,
            exportFile: (name, data) async {
              exported = data;
            },
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final w = find.byKey(const ValueKey('canvas-w'));
    expect(w, findsOneWidget);
    await t.drag(w, const Offset(85, -30));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('gaming-edit-key')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('gaming-key-label')), '前进');
    await t.tap(find.byKey(const Key('gaming-key-submit')));
    await t.pumpAndSettle();
    final opacity = find.byKey(const ValueKey('gaming-key-opacity'));
    final scale = find.byKey(const ValueKey('gaming-key-scale'));
    await t.tapAt(
      t.getTopLeft(opacity) +
          Offset(t.getSize(opacity).width * .4, t.getSize(opacity).height / 2),
    );
    await t.pumpAndSettle();
    await t.tapAt(
      t.getTopLeft(scale) +
          Offset(t.getSize(scale).width * .82, t.getSize(scale).height / 2),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('shape-w')));
    await t.pumpAndSettle();
    await t.tap(find.text('圆形按钮').last);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('gaming-save')));
    await t.pumpAndSettle();
    expect(d.puts.single['expected_revision'], 4);
    expect(d.preferences['target_fps'], '60');
    final saved = GamingLibrary.fromJson(d.preferences['gaming']);
    final moved = saved.current.keys.first;
    expect(moved.label, '前进');
    expect(moved.scale, greaterThan(1));
    expect(moved.opacity, lessThan(.82));
    expect(moved.shape, 'round');
    expect(moved.x, greaterThan(.20));
    expect(moved.y, lessThan(.51));
    expect(find.text('云端修订 5'), findsOneWidget);
    await t.tap(find.byKey(const Key('gaming-add-plan')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('gaming-name')), '自定义赛车');
    await t.pump();
    await t.tap(find.text('确定'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('gaming-add-key')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('gaming-key-submit')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('gaming-export')));
    await t.pumpAndSettle();
    final exportedLib = GamingLibrary.fromJson(jsonDecode(exported!));
    expect(exportedLib.current.name, '自定义赛车');
    expect(exportedLib.current.keys.single.usage, 44);
    expect(d.revision, 5, reason: 'export must not publish edits');
  });

  testWidgets(
    'conflicting saves retain a local draft and preserve new remote preferences',
    (t) async {
      final d = _Config();
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(body: GamingPage(d)),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('plan-racing')));
      await t.pumpAndSettle();
      d.preferences = {'target_fps': '144', 'keyboard_layout': 'us'};
      d.revision++;
      await t.tap(find.byKey(const Key('gaming-save')));
      await t.pumpAndSettle();
      expect(find.text('版本冲突'), findsOneWidget);
      await t.tap(find.byKey(const Key('gaming-merge')));
      await t.pumpAndSettle();
      expect(d.puts.map((p) => p['expected_revision']), [4, 5]);
      expect(d.preferences['keyboard_layout'], 'us');
      expect(d.preferences['target_fps'], '144');
      expect(d.preferences['gaming']['selected'], 'racing');
      expect(find.text('云端修订 6'), findsOneWidget);
    },
  );

  testWidgets(
    'returning to the page during a cloud read shares its completion',
    (t) async {
      final d = _Config()..readGate = Completer();
      Widget app(bool shown) => MaterialApp(
        home: Scaffold(body: shown ? GamingPage(d) : const SizedBox()),
      );
      await t.pumpWidget(app(true));
      await t.pump();
      await t.pumpWidget(app(false));
      await t.pump();
      await t.pumpWidget(app(true));
      await t.pump();
      d.readGate!.complete();
      await t.pumpAndSettle();
      expect(find.text('云端修订 4'), findsOneWidget);
    },
  );
}
