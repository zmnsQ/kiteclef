import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/ui/device_stage.dart';
import 'package:remote_desktop/ui/devices.dart';

import 'pairing_test.dart' show PairDesk, layout, localId, peerId, remoteDevice;

const _second = '00000000-0000-4000-8000-000000000003';

class _RoutingDesk extends PairDesk {
  _RoutingDesk({bool secondOnline = true}) {
    devices = [
      remoteDevice,
      {
        ...remoteDevice,
        'device_id': _second,
        'display_name': '第二台设备',
        'presence': secondOnline ? 'online' : 'offline',
      },
    ];
  }

  final wakes = <String>[];
  final disconnects = <String?>[];
  final related = <_RoutingDesk>[];
  @override
  List<_RoutingDesk> get toolSessions => related;
  @override
  Future<void> wake(String device) async => wakes.add(device);
  @override
  Future<void> disconnect() async => disconnects.add(sid);
}

void main() {
  test(
    'stop sharing ends desktop and seamless only for the chosen peer',
    () async {
      _RoutingDesk active(String peer, String? cap, String sid) =>
          _RoutingDesk()
            ..peer = peer
            ..sid = sid
            ..sessionCapability = cap;
      final desk = active(peerId, null, 'screen');
      final window = active(peerId, 'seamless', 'window');
      final files = active(peerId, 'files', 'files');
      final other = active(_second, 'seamless', 'other');
      desk.related.addAll([window, files, other]);
      await desk.stopSharingWith(peerId);
      expect(desk.disconnects, ['screen']);
      expect(window.disconnects, ['window']);
      expect(files.disconnects, isEmpty);
      expect(other.disconnects, isEmpty);
      for (final d in [desk, window, files, other]) {
        d.dispose();
      }
    },
  );
  testWidgets('device badges use platform marks at sidebar size', (t) async {
    await layout(
      t,
      Row(
        children: [
          platformIcon('macos', size: 19),
          platformIcon('android', size: 19),
          KeyedSubtree(
            key: const Key('windows-mark'),
            child: platformIcon('windows', size: 19),
          ),
        ],
      ),
    );
    expect(find.byIcon(Icons.apple), findsOneWidget);
    expect(find.byIcon(Icons.android), findsOneWidget);
    final windows = find.byKey(const Key('windows-mark'));
    expect(t.getSize(windows), const Size.square(19));
    expect(
      find.descendant(of: windows, matching: find.byType(ColoredBox)),
      findsNWidgets(4),
    );
  });

  testWidgets('device window can be raised while the first frame is pending', (
    t,
  ) async {
    final d = _RoutingDesk()
      ..sid = 'connecting-session'
      ..peer = peerId
      ..sessionRole = 'viewer'
      ..connecting = true;
    var opened = 0;
    await layout(
      t,
      DevicesPage(
        d,
        selectedDeviceId: peerId,
        onAssist: () {},
        onCanvas: () => opened++,
      ),
    );
    expect(find.text('正在建立远程连接'), findsOneWidget);
    await t.tap(find.byKey(const Key('device-stage-primary')));
    expect(opened, 1);
    expect(d.attempts, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    d.dispose();
  });

  testWidgets(
    'an active canvas, notice and tools follow their selected peer and session',
    (t) async {
      final d = _RoutingDesk()
        ..ready = true
        ..sid = 'session-one'
        ..peer = peerId
        ..sessionRole = 'viewer'
        ..scopes = {'view'};
      final selection = ValueNotifier(peerId);
      final opened = <String?>[];
      await layout(
        t,
        ValueListenableBuilder<String>(
          valueListenable: selection,
          builder: (_, id, _) => DevicesPage(
            d,
            selectedDeviceId: id,
            onAssist: () {},
            onCanvas: () => opened.add(d.peer),
          ),
        ),
      );
      final primary = find.byKey(const Key('device-stage-primary'));
      expect(find.text('显示远控窗口'), findsOneWidget);
      await t.tap(primary);
      final oldCanvas = t.widget<FilledButton>(primary).onPressed!;
      final oldDisconnect = t
          .widget<TextButton>(
            find.byKey(const Key('device-stage-notice-action')),
          )
          .onPressed!;
      expect(opened, [peerId]);

      // A context menu can remain on the navigator while selection is replaced.
      await t.tap(find.byTooltip('设备选项'));
      await t.pumpAndSettle();
      selection.value = _second;
      await t.pumpAndSettle();
      final wakeMenuItem = find.widgetWithText(
        PopupMenuItem<DeviceStageAction>,
        '远程开机',
      );
      if (wakeMenuItem.evaluate().isNotEmpty) {
        await t.tap(wakeMenuItem);
        await t.pumpAndSettle();
      }
      expect(d.wakes, isEmpty);
      expect(find.text('第二台设备'), findsOneWidget);
      expect(find.byKey(const Key('device-stage-notice-action')), findsNothing);
      expect(t.widget<FilledButton>(primary).onPressed, isNull);
      expect(
        t.widget<InkWell>(find.byKey(const Key('device-files'))).onTap,
        isNotNull,
      );

      // Events may replace the active session before the next input/frame.
      d
        ..sid = 'replacement-session'
        ..peer = _second;
      oldCanvas();
      oldDisconnect();
      expect(opened, [peerId]);
      expect(d.disconnects, isEmpty);
      expect(d.attempts, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
      selection.dispose();
      d.dispose();
    },
  );

  testWidgets(
    'file browser and view-only mode request exact grants from their selected devices',
    (t) async {
      final d = _RoutingDesk();
      final selection = ValueNotifier(peerId);
      await layout(
        t,
        ValueListenableBuilder<String>(
          valueListenable: selection,
          builder: (_, id, _) =>
              DevicesPage(d, selectedDeviceId: id, onAssist: () {}),
        ),
      );

      await t.tap(find.byKey(const Key('device-files')));
      await t.pumpAndSettle();
      expect(d.attempts.single['device'], peerId);
      expect(d.attempts.single['scopes'], {'file.read', 'file.write'});
      expect(d.attempts.single['capability'], 'files');
      expect(d.openToolOnConnect, isNull);
      selection.value = _second;
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('更多设备功能'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('device-watch')));
      await t.pumpAndSettle();
      expect(d.attempts.length, 2);
      expect(d.attempts.last['device'], _second);
      expect(d.attempts.last['scopes'], {'view'});
      expect(d.openToolOnConnect, isNull);
      expect(d.openFilesOnConnect, isFalse);

      d
        ..sid = 'view-only'
        ..peer = _second
        ..ready = true
        ..sessionRole = 'viewer'
        ..scopes = {'view'};
      selection.value = peerId;
      await t.pump();
      selection.value = _second;
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('device-files')));
      await t.pump();
      expect(d.attempts.last['capability'], 'files');
      expect(d.attempts.last['device'], _second);
      expect(d.sid, 'view-only');
      expect(d.disconnects, isEmpty);
      expect(find.text('双栏文件管理'), findsNothing);
      expect(d.attempts.length, 3);
      expect(d.rpcs, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
      selection.dispose();
      d.dispose();
    },
  );

  testWidgets('device dock routes each feature with its own grant and target', (
    t,
  ) async {
    final d = _RoutingDesk();
    await layout(t, DevicesPage(d, selectedDeviceId: peerId, onAssist: () {}));

    Future<void> choose(String key, String tool, Set<String> scopes) async {
      await t.tap(find.byKey(Key('device-$key')));
      await t.pumpAndSettle();
      expect(
        d.attempts.last['capability'] ?? d.openToolOnConnect,
        tool,
        reason: '$key opens its own feature',
      );
      expect(d.attempts.last['device'], peerId);
      expect(
        d.attempts.last['scopes'],
        scopes,
        reason: '$key requests minimum grants',
      );
    }

    await choose('terminal', 'terminal', {'terminal'});
    await choose('ports', 'ports', {'ports'});
    await t.tap(find.byTooltip('更多设备功能'));
    await t.pumpAndSettle();
    await choose('usb', 'usb', {'usb'});
    expect(d.attempts.last['capability'], 'usb');
    expect(d.openToolOnConnect, isNull);
    expect(d.sid, isNull);
    await t.tap(find.byTooltip('更多设备功能'));
    await t.pumpAndSettle();
    await choose('avinput', 'avinput', {'view', 'audio', 'input'});
    await t.tap(find.byTooltip('更多设备功能'));
    await t.pumpAndSettle();
    await choose('gaming', 'gaming', {'view'});

    await choose('seamless', 'seamless', {'seamless'});
    expect(d.attempts.length, 6);

    await t.pumpWidget(const SizedBox.shrink());
    d.dispose();
  });

  testWidgets(
    'offline devices only wake their own ID and guest mode hides the cached directory',
    (t) async {
      final d = _RoutingDesk(secondOnline: false);
      await layout(
        t,
        DevicesPage(d, selectedDeviceId: _second, onAssist: () {}),
      );
      expect(find.text('设备离线'), findsOneWidget);
      expect(
        t.widget<InkWell>(find.byKey(const Key('device-files'))).onTap,
        isNull,
      );
      await t.tap(find.byKey(const Key('device-stage-primary')));
      await t.pumpAndSettle();
      expect(d.wakes, [_second]);
      expect(d.attempts, isEmpty);

      d.identity = {'device_id': localId, 'guest': true};
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DevicesPage(d, selectedDeviceId: peerId, onAssist: () {}),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(DeviceStage), findsNothing);
      expect(find.text('绘图工作站'), findsNothing);
      expect(find.text('第二台设备'), findsNothing);
      expect(find.byKey(const Key('guest-connect')), findsOneWidget);
      expect(d.attempts, isEmpty);
      expect(d.rpcs, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );
}
