import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/ui/device_session_tools.dart';
import 'package:remote_desktop/state/desk_controller.dart';

class _FailedTool extends DeskController {
  int released = 0;

  @override
  Future<void> disconnect() async {
    released++;
  }
}

void main() {
  testWidgets('native creation failure releases the tool without opening a modal', (
    t,
  ) async {
    const channel = MethodChannel('dev.remotedesktop/tool-window');
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    NativeDeviceToolWindows.start();
    addTearDown(() {
      NativeDeviceToolWindows.stop();
      messenger.setMockMethodCallHandler(channel, null);
    });
    final desk = _FailedTool()
      ..peer = 'peer-a'
      ..sessionCapability = 'terminal';
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(builder: (context) {
          return TextButton(
            onPressed: () => openDedicatedTool(
              context, desk, 'peer-a', 'terminal',
            ),
            child: const Text('工具'),
          );
        }),
      ),
    ));
    await t.tap(find.text('工具'));
    await t.pumpAndSettle();
    expect(desk.released, 1);
    expect(find.byType(Dialog), findsNothing);
    desk.dispose();
  });

  testWidgets('native port windows reuse a peer key and release one view', (
    t,
  ) async {
    const channel = MethodChannel('dev.remotedesktop/tool-window');
    final messenger = t.binding.defaultBinaryMessenger;
    final opened = <String, int>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'open');
      final key = (call.arguments as Map)['key'] as String;
      return opened.putIfAbsent(key, () => 10 + opened.length);
    });
    NativeDeviceToolWindows.start();
    addTearDown(() {
      NativeDeviceToolWindows.stop();
      messenger.setMockMethodCallHandler(channel, null);
    });

    Future<bool> open(String peer, int attempt, {String tool = 'ports'}) =>
        NativeDeviceToolWindows.open(
          peer: peer,
          tool: tool,
          attempt: attempt,
          title: peer,
          build: (_, _) => const SizedBox(),
        );

    expect(await open('device-a', 1), isTrue);
    final original = NativeDeviceToolWindows.views.value[10];
    expect(await open('device-a', 1), isTrue);
    expect(NativeDeviceToolWindows.views.value[10]?.$2, same(original?.$2));
    expect(await open('device-b', 1), isTrue);
    expect(await open('device-b', 1, tool: 'avinput'), isFalse);
    expect(opened, hasLength(2));
    expect(NativeDeviceToolWindows.views.value.keys, unorderedEquals([10, 11]));

    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('closed', 10)),
      (_) {},
    );
    expect(NativeDeviceToolWindows.views.value.keys, [11]);
  });

  testWidgets('different dedicated tools for the same peer keep separate views', (
    t,
  ) async {
    const channel = MethodChannel('dev.remotedesktop/tool-window');
    final messenger = t.binding.defaultBinaryMessenger;
    final opened = <String, int>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'open');
      final key = (call.arguments as Map)['key'] as String;
      return opened.putIfAbsent(key, () => 31 + opened.length);
    });
    NativeDeviceToolWindows.start();
    addTearDown(() {
      NativeDeviceToolWindows.stop();
      messenger.setMockMethodCallHandler(channel, null);
    });
    final closed = <String>[];
    for (final tool in ['files', 'terminal', 'seamless', 'ports', 'usb']) {
      expect(await NativeDeviceToolWindows.open(
        peer: 'same-peer',
        tool: tool,
        attempt: 1,
        title: tool,
        build: (_, _) => const SizedBox(),
        onClosed: () => closed.add(tool),
      ), isTrue);
    }
    expect(opened.length, 5);
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('closed', 32)),
      (_) {},
    );
    expect(closed, ['terminal']);
    expect(NativeDeviceToolWindows.views.value.keys,
        unorderedEquals([31, 33, 34, 35]));
  });

  testWidgets('closing USB for one device releases only its current window', (
    t,
  ) async {
    const channel = MethodChannel('dev.remotedesktop/tool-window');
    final messenger = t.binding.defaultBinaryMessenger;
    final ids = <String, int>{};
    final closed = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'open');
      final key = (call.arguments as Map)['key'] as String;
      return ids.putIfAbsent(key, () => 20 + ids.length);
    });
    NativeDeviceToolWindows.start();
    addTearDown(() {
      NativeDeviceToolWindows.stop();
      messenger.setMockMethodCallHandler(channel, null);
    });
    Future<bool> open(String peer, int attempt, String mark) =>
        NativeDeviceToolWindows.open(
          peer: peer,
          tool: 'usb',
          attempt: attempt,
          title: peer,
          build: (_, _) => const SizedBox(),
          onClosed: () => closed.add(mark),
        );
    Future<void> emitClose(int view) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('closed', view)),
        (_) {},
      );
    }

    expect(await open('device-a', 1, 'old-a'), isTrue);
    expect(await open('device-a', 2, 'new-a'), isTrue);
    expect(await open('device-a', 1, 'stale-a'), isTrue);
    expect(await open('device-b', 1, 'b'), isTrue);
    expect(ids, hasLength(2));
    await emitClose(20);
    await emitClose(20);
    expect(closed, ['new-a']);
    expect(NativeDeviceToolWindows.views.value.keys, [21]);
    await emitClose(21);
    expect(closed, ['new-a', 'b']);
  });
}
