import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/permission_onboarding.dart';
import 'package:remote_desktop/ui/settings.dart';

class _FakeProbe implements PermissionProbe {
  _FakeProbe(this.platform, this.state);
  @override
  final String platform;
  final Map<PermissionKind, bool?> state;
  final requests = <PermissionKind>[];
  final opened = <PermissionKind>[];
  int reads = 0;

  /// Simulates the user flipping the switch in System Settings.
  bool grantOnRequest = true;

  @override
  Future<PermissionSnapshot> read() async {
    reads++;
    return PermissionSnapshot(platform, Map.of(state));
  }

  @override
  Future<void> request(PermissionKind kind) async {
    requests.add(kind);
    if (grantOnRequest) state[kind] = true;
  }

  @override
  Future<void> openSettings(PermissionKind kind) async => opened.add(kind);
}

class _MemoryStore extends OnboardingStore {
  _MemoryStore() : super(File('unused-onboarding.json'));
  bool flag = false;
  @override
  Future<bool> done() async => flag;
  @override
  Future<void> markDone() async => flag = true;
}

PermissionSnapshot _mac({bool? screen, bool? input, bool? mic}) =>
    PermissionSnapshot('macos', {
      PermissionKind.screen: screen,
      PermissionKind.input: input,
      PermissionKind.microphone: mic,
    });

void main() {
  group('auto-open rule', () {
    test('offers the guide only on a fresh install with a missing permission',
        () {
      expect(
        shouldOfferPermissionOnboarding(
          done: false,
          snapshot: _mac(screen: false, input: true),
        ),
        isTrue,
      );
      expect(
        shouldOfferPermissionOnboarding(
          done: true,
          snapshot: _mac(screen: false, input: false),
        ),
        isFalse,
        reason: 'permission_onboarding_done suppresses the guide',
      );
      expect(
        shouldOfferPermissionOnboarding(
          done: false,
          snapshot: _mac(screen: true, input: true, mic: false),
        ),
        isFalse,
        reason: 'an optional microphone never nags',
      );
      expect(
        shouldOfferPermissionOnboarding(
          done: false,
          snapshot: _mac(screen: null, input: null),
        ),
        isFalse,
        reason: 'unreadable state is not treated as missing',
      );
      expect(
        shouldOfferPermissionOnboarding(
          done: false,
          snapshot: const PermissionSnapshot('linux', {}),
        ),
        isFalse,
      );
    });

    test('Windows steps cover control, capture and the optional VDD', () {
      final steps = permissionSteps('windows');
      expect(steps.map((s) => s.kind), [
        PermissionKind.screen,
        PermissionKind.input,
        PermissionKind.virtualDisplay,
      ]);
      expect(steps.last.optional, isTrue);
      expect(steps.every((s) => !s.canRequest), isTrue);
      final snap = PermissionSnapshot('windows', {
        PermissionKind.screen: true,
        PermissionKind.input: true,
        PermissionKind.virtualDisplay: false,
      });
      expect(snap.requiredReady, isTrue);
      expect(shouldOfferPermissionOnboarding(done: false, snapshot: snap), isFalse);
    });
  });

  test('store persists permission_onboarding_done', () async {
    final dir = await Directory.systemTemp.createTemp('rd-onboarding');
    addTearDown(() => dir.delete(recursive: true));
    final store = OnboardingStore(File('${dir.path}/ui/onboarding.json'));
    expect(await store.done(), isFalse);
    await store.markDone();
    expect(await OnboardingStore(store.file).done(), isTrue);
    expect(
      await store.file.readAsString(),
      contains(OnboardingStore.doneKey),
    );
    await store.file.writeAsString('not json');
    expect(await store.done(), isFalse);
  });

  Future<void> open(
    WidgetTester t,
    _FakeProbe probe, {
    OnboardingStore? store,
    List<bool>? results,
    Duration? poll,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1000, 820);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        theme: deskTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                final ok = await showPermissionOnboarding(
                  context,
                  probe: probe,
                  store: store,
                  poll: poll,
                );
                results?.add(ok);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
  }

  testWidgets('walks the user through each macOS permission', (t) async {
    final probe = _FakeProbe('macos', {
      PermissionKind.screen: false,
      PermissionKind.input: false,
      PermissionKind.microphone: false,
    });
    final store = _MemoryStore();
    final results = <bool>[];
    await open(t, probe, store: store, results: results);

    expect(find.byKey(const Key('permission-onboarding')), findsOneWidget);
    expect(find.text('屏幕录制'), findsOneWidget);
    expect(find.text('辅助功能（远程键鼠）'), findsOneWidget);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('未开启'), findsNWidgets(2));
    expect(find.text('已完成 0 / 3'), findsOneWidget);
    FilledButton done() =>
        t.widget<FilledButton>(find.byKey(const Key('permission-onboarding-done')));
    expect(done().onPressed, isNull, reason: 'required permissions missing');

    await t.tap(find.byKey(const Key('permission-enable-screen')));
    await t.pumpAndSettle();
    expect(probe.requests, [PermissionKind.screen]);
    expect(
      find.descendant(
        of: find.byKey(const Key('permission-step-screen')),
        matching: find.text('已开启 ✓'),
      ),
      findsOneWidget,
    );
    expect(find.text('已完成 1 / 3'), findsOneWidget);

    // A request the OS does not grant right away: the app still asks itself,
    // then opens the exact System Settings pane and says so.
    probe.grantOnRequest = false;
    await t.tap(find.byKey(const Key('permission-enable-input')));
    await t.pumpAndSettle();
    expect(probe.requests, [PermissionKind.screen, PermissionKind.input]);
    expect(probe.opened, [PermissionKind.input]);
    expect(
      find.byKey(const Key('permission-feedback-input')),
      findsOneWidget,
    );
    // Every press asks the OS again instead of only jumping to Settings.
    await t.tap(find.byKey(const Key('permission-enable-input')));
    await t.pumpAndSettle();
    expect(probe.requests, [
      PermissionKind.screen,
      PermissionKind.input,
      PermissionKind.input,
    ]);

    // The user flips the switch in Settings and comes back to the app.
    probe.state[PermissionKind.input] = true;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const Key('permission-step-input')),
        matching: find.text('已开启 ✓'),
      ),
      findsOneWidget,
    );
    expect(done().onPressed, isNotNull, reason: 'microphone is optional');

    await t.tap(find.byKey(const Key('permission-onboarding-done')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('permission-onboarding')), findsNothing);
    expect(results, [true]);
    expect(store.flag, isTrue);
  });

  testWidgets('skipping keeps the app usable and records the choice', (
    t,
  ) async {
    final probe = _FakeProbe('windows', {
      PermissionKind.screen: true,
      PermissionKind.input: false,
      PermissionKind.virtualDisplay: false,
    });
    final store = _MemoryStore();
    final results = <bool>[];
    await open(t, probe, store: store, results: results);

    expect(find.text('虚拟显示器驱动'), findsOneWidget);
    expect(find.text('可选 · 未开启'), findsOneWidget);
    await t.tap(find.byKey(const Key('permission-enable-virtualDisplay')));
    await t.pumpAndSettle();
    expect(probe.requests, isEmpty, reason: 'Windows has no in-app prompt');
    expect(probe.opened, [PermissionKind.virtualDisplay]);

    await t.tap(find.text('仅作为主控端使用，稍后再说'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('permission-onboarding')), findsNothing);
    expect(results, [false]);
    expect(store.flag, isTrue);
  });

  testWidgets('startup hook respects the stored flag and current state', (
    t,
  ) async {
    final store = _MemoryStore();
    late BuildContext ctx;
    await t.pumpWidget(
      MaterialApp(
        theme: deskTheme(),
        home: Builder(
          builder: (context) {
            ctx = context;
            return const SizedBox();
          },
        ),
      ),
    );

    final ready = _FakeProbe('macos', {
      PermissionKind.screen: true,
      PermissionKind.input: true,
    });
    expect(
      await maybeShowPermissionOnboarding(
        () => ctx,
        probe: ready,
        store: store,
        poll: null,
      ),
      isFalse,
    );
    expect(ready.reads, 1);
    expect(find.byKey(const Key('permission-onboarding')), findsNothing);

    store.flag = true;
    final missing = _FakeProbe('macos', {PermissionKind.screen: false});
    expect(
      await maybeShowPermissionOnboarding(
        () => ctx,
        probe: missing,
        store: store,
        poll: null,
      ),
      isFalse,
    );
    expect(missing.reads, 0, reason: 'a finished guide is not re-probed');

    store.flag = false;
    final shown = maybeShowPermissionOnboarding(
      () => ctx,
      probe: missing,
      store: store,
      poll: null,
    );
    await t.pumpAndSettle();
    expect(find.byKey(const Key('permission-onboarding')), findsOneWidget);
    await t.tap(find.byKey(const Key('permission-onboarding-skip')));
    await t.pumpAndSettle();
    expect(await shown, isTrue);
    expect(store.flag, isTrue);
  });

  testWidgets('dialog polls every second and turns green on its own', (
    t,
  ) async {
    final probe = _FakeProbe('macos', {
      PermissionKind.screen: false,
      PermissionKind.input: true,
      PermissionKind.microphone: true,
    });
    final results = <bool>[];
    await open(
      t,
      probe,
      store: _MemoryStore(),
      results: results,
      poll: const Duration(seconds: 1),
    );
    expect(find.text('自动检测中 · 在系统设置开启后自动更新'), findsOneWidget);
    Finder screenOn() => find.descendant(
      of: find.byKey(const Key('permission-step-screen')),
      matching: find.text('已开启 ✓'),
    );
    expect(screenOn(), findsNothing);

    // Granted in System Settings while the app stays in the background.
    probe.state[PermissionKind.screen] = true;
    final before = probe.reads;
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(probe.reads, greaterThan(before));
    expect(screenOn(), findsOneWidget);
    expect(find.text('必需权限已全部就绪 ✓'), findsOneWidget);

    // Nothing left to wait for: the poll goes quiet.
    final settled = probe.reads;
    await t.pump(const Duration(seconds: 3));
    expect(probe.reads, settled);

    await t.tap(find.byKey(const Key('permission-onboarding-done')));
    await t.pumpAndSettle();
    expect(results, [true]);
  });

  testWidgets('native "changed" signal refreshes the guide immediately', (
    t,
  ) async {
    final probe = _FakeProbe('macos', {
      PermissionKind.screen: true,
      PermissionKind.input: false,
    });
    await open(t, probe, store: _MemoryStore());
    expect(find.text('切回筝序时自动检测权限状态'), findsOneWidget);
    probe.state[PermissionKind.input] = true;
    PermissionSignals.emit();
    await t.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const Key('permission-step-input')),
        matching: find.text('已开启 ✓'),
      ),
      findsOneWidget,
    );
    await t.tap(find.byKey(const Key('permission-onboarding-done')));
    await t.pumpAndSettle();
  });

  testWidgets('settings page polls missing permissions and stops on dispose', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1100, 2400);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final d = DeskController(initial: NodeConfig(name: '工作室'));
    var reads = 0;
    Obj state = {'screen': false, 'input': false};
    Widget page() => MaterialApp(
      theme: deskTheme(),
      home: Scaffold(
        body: SettingsPage(
          d,
          permissionPoll: const Duration(seconds: 1),
          permissionReader: () async {
            reads++;
            return Map.of(state);
          },
        ),
      ),
    );
    await t.pumpWidget(page());
    await t.pumpAndSettle();
    expect(find.text('待授权'), findsNWidgets(2));

    // Granted in System Settings: the rows flip within one interval.
    state = {'screen': true, 'input': true};
    var before = reads;
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(reads, greaterThan(before));
    expect(find.text('已允许'), findsNWidgets(2));
    expect(find.text('待授权'), findsNothing);

    // Everything granted: no more background reads while the page is open.
    before = reads;
    await t.pump(const Duration(seconds: 3));
    expect(reads, before);

    // A page with something missing keeps polling until it is closed …
    await t.pumpWidget(const SizedBox());
    state = {'screen': true, 'input': false};
    await t.pumpWidget(page());
    await t.pumpAndSettle();
    before = reads;
    await t.pump(const Duration(seconds: 2));
    expect(reads, greaterThan(before));

    // … and releases its timer and signal subscription on dispose.
    await t.pumpWidget(const SizedBox());
    final closed = reads;
    await t.pump(const Duration(seconds: 5));
    PermissionSignals.emit();
    await t.pump();
    expect(reads, closed, reason: 'no pending poll after dispose');
  });
}
