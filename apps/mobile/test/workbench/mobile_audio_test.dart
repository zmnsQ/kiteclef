import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/workbench/mobile_audio.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  test(
    'only a confirmed user capture grants the embedded RTC document microphone access',
    () async {
      final attached = Completer<bool>();
      bool ready = true, approved = true;
      late MobileAudioGate gate;
      gate = MobileAudioGate(
        canSend: () => ready,
        requestPermission: () async => approved,
        setTrack: (on) async {
          if (!on) return false;
          expect(
            gate.accepts({WebViewPermissionResourceType.microphone}),
            isTrue,
          );
          expect(gate.accepts({WebViewPermissionResourceType.camera}), isFalse);
          expect(
            gate.accepts({
              WebViewPermissionResourceType.microphone,
              WebViewPermissionResourceType.camera,
            }),
            isFalse,
          );
          return attached.future;
        },
      );
      expect(gate.accepts({WebViewPermissionResourceType.microphone}), isFalse);
      final result = gate.setEnabled(true);
      expect(identical(gate.setEnabled(true), result), isTrue);
      await Future<void>.delayed(Duration.zero);
      attached.complete(true);
      expect(await result, isTrue);
      expect(gate.enabled, isTrue);
      expect(gate.accepts({WebViewPermissionResourceType.microphone}), isFalse);
      expect(await gate.setEnabled(false), isFalse);
      approved = false;
      await expectLater(gate.setEnabled(true), throwsStateError);
      ready = false;
      await expectLater(gate.setEnabled(true), throwsStateError);
      gate.close();
      expect(await gate.setEnabled(true), isFalse);
    },
  );
  test(
    'closing while native microphone permission is pending never starts the page track',
    () async {
      final approved = Completer<bool>();
      var attached = false;
      final gate = MobileAudioGate(
        canSend: () => true,
        requestPermission: () => approved.future,
        setTrack: (on) async => attached = on,
      );
      final result = gate.setEnabled(true);
      gate.close();
      approved.complete(true);
      expect(await result, isFalse);
      expect(attached, isFalse);
    },
  );
  test(
    'hiding during an Android permission prompt cancels the pending capture',
    () async {
      final approved = Completer<bool>();
      final changes = <bool>[];
      final gate = MobileAudioGate(
        canSend: () => true,
        requestPermission: () => approved.future,
        setTrack: (on) async {
          changes.add(on);
          return on;
        },
      );
      final previous = gate.setEnabled(true);
      await gate.suspend();
      approved.complete(true);
      expect(await previous, isFalse);
      expect(changes, [false]);
      expect(await gate.setEnabled(true), isTrue);
      await gate.suspend();
      expect(changes, [false, true, false]);
      expect(gate.enabled, isFalse);
    },
  );
  test(
    'WebView audio negotiation, track lifecycle and measured RTC statistics',
    () async {
      final r = await Process.run('node', [
        '--test',
        'test/workbench/mobile_audio_test.mjs',
        'test/workbench/rtc_stats_test.mjs',
      ]);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    },
  );
}
