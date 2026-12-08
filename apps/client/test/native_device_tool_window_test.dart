import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/device_session_tools.dart';
import 'package:remote_desktop/ui/ports.dart';

import 'pairing_test.dart' show PairDesk, peerId;

class _ToolDesk extends PairDesk {
  int disconnects = 0;

  @override
  Future<void> disconnect() async {
    disconnects++;
    ready = false;
    sid = null;
    changed();
  }

  @override
  Future<Obj> active(String m, [Obj p = const {}]) async => {'rules': <Obj>[]};
}

void main() {
  const channel = MethodChannel('dev.remotedesktop/tool-window');

  Future<_ToolDesk> mount(WidgetTester t) async {
    t.view.physicalSize = const Size(1280, 820);
    t.view.devicePixelRatio = 1;
    final desk = _ToolDesk()
      ..sessionCapability = 'ports'
      ..peer = peerId
      ..ready = true
      ..sid = 'ports-session'
      ..scopes = {'ports'}
      ..sessionExtensions = {'ports'};
    addTearDown(() {
      NativeDeviceToolWindows.stop();
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
      desk.dispose();
    });
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  openDedicatedTool(context, desk, peerId, 'ports'),
              child: const Text('打开工具'),
            ),
          ),
        ),
      ),
    );
    return desk;
  }

  testWidgets('native tool builder fills its view without a nested dialog', (
    t,
  ) async {
    final desk = await mount(t);
    final calls = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return call.method == 'open' ? 42 : null;
    });
    NativeDeviceToolWindows.start();
    await t.tap(find.text('打开工具'));
    await t.pump();
    expect(calls, ['open']);
    final native = NativeDeviceToolWindows.views.value[42]!.$2;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Builder(builder: native)),
      ),
    );
    await t.pump();
    expect(find.byType(Dialog), findsNothing);
    expect(find.byTooltip('返回设备'), findsNothing);
    final content = find.byKey(const Key('native-device-tool-content'));
    expect(t.getSize(content), const Size(1280, 820));
    expect(t.getSize(find.byType(PortsPage)), const Size(1280, 820));
    t.view.physicalSize = const Size(520, 380);
    await t.pump();
    expect(t.getSize(find.byType(PortsPage)), const Size(520, 380));
    expect(t.takeException(), isNull);

    // The real native closed-event path still releases this tool connection.
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('closed', 42),
      ),
      (_) {},
    );
    await t.pump();
    expect(NativeDeviceToolWindows.views.value, isEmpty);
    expect(desk.disconnects, 1);
    expect(find.text('正在连接'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('legacy hosts retain a single dialog as their tool fallback', (
    t,
  ) async {
    await mount(t);
    await t.tap(find.text('打开工具'));
    await t.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byKey(const Key('native-device-tool-content')), findsNothing);
    expect(find.byType(PortsPage), findsOneWidget);
    await t.tap(find.byTooltip('返回设备'));
    await t.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
