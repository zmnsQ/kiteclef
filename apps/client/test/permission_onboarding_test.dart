import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/permission_onboarding.dart';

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
                  poll: null,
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

    // A denied request: the second press deep-links to System Settings.
    probe.grantOnRequest = false;
    await t.tap(find.byKey(const Key('permission-enable-input')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('permission-enable-input')));
    await t.pumpAndSettle();
    expect(probe.requests, [PermissionKind.screen, PermissionKind.input]);
    expect(probe.opened, [PermissionKind.input]);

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
}
