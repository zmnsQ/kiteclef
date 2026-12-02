import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/state/tray_bridge.dart';

void main() {
  testWidgets(
    'native close preference, state synchronization and tray menu callbacks',
    (t) async {
      const channel = MethodChannel('dev.remotedesktop/tray');
      final messenger = t.binding.defaultBinaryMessenger;
      var enabled = true, toggles = 0, updates = 0;
      final states = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setCloseToTray') enabled = call.arguments as bool;
        if (call.method == 'sync') {
          states.add(call.arguments);
          return null;
        }
        return enabled;
      });
      final bridge = TrayBridge();
      await bridge.initialize(
        toggleIncoming: () async {
          toggles++;
        },
        checkUpdates: () async {
          updates++;
        },
      );
      expect(bridge.closeToTray, isTrue);
      await bridge.setCloseToTray(false);
      expect(bridge.closeToTray, isFalse);
      for (var i = 0; i < 2; i++) {
        await bridge.sync(online: true, incoming: false, canToggle: true);
      }
      expect(states, [
        {'online': true, 'incoming': false, 'canToggle': true},
      ]);
      for (final name in ['toggleIncoming', 'checkUpdates']) {
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(name)),
          null,
        );
      }
      expect((toggles, updates), (1, 1));
      await expectLater(
        bridge.openLink(Uri.parse('file:///tmp/file')),
        throwsFormatException,
      );
      bridge.dispose();
      final restarted = TrayBridge();
      await restarted.initialize(
        toggleIncoming: () async {},
        checkUpdates: () async {},
      );
      expect(restarted.closeToTray, isFalse);
      restarted.dispose();
    },
  );
}
