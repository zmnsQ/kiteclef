import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/state/windows_gamepad_driver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const security = MethodChannel('dev.remotedesktop/process-security');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(security, null));

  ProcessResult reply(int code, Map<String, Object?> data) =>
      ProcessResult(42, code, jsonEncode({'driver': 'ViGEmBus', ...data}), '');

  testWidgets(
    'Windows startup begins once while the signed-out workspace remains usable',
    (t) async {
      final d = DeskController(initial: NodeConfig(bidirectional: false));
      final pending = Completer<String>();
      var starts = 0;
      Future<String> ensure() {
        starts++;
        return pending.future;
      }

      Widget app() =>
          DeskApp(controller: d, ensureWindowsGamepadDriver: ensure);
      await t.pumpWidget(app());
      await t.pumpAndSettle();
      expect(d.signedIn, false);
      expect(d.sid, isNull);
      expect(starts, 1);
      await t.tap(find.byKey(const Key('account-login')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('login')), findsOneWidget);
      await t.pumpWidget(app());
      expect(starts, 1);
      pending.complete('cancelled');
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox());
      d.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  test('elevated, missing, unknown and failing token checks never spawn any helper', () async {
    final d = WindowsGamepadDriver(
      isWindows: true,
      runHelper: (operation) async {
        fail('unexpected helper launch $operation');
      },
    );
    for (final response in [
      'elevated',
      'unknown',
      'invalid',
      'channel_error',
      'missing',
    ]) {
      messenger.setMockMethodCallHandler(
        security,
        response == 'missing'
            ? null
            : (call) async {
                expect(call.method, 'isElevated');
                if (response == 'channel_error') {
                  throw PlatformException(code: 'token_open_failed');
                }
                return switch (response) {
                  'elevated' => true,
                  'invalid' => 'false',
                  _ => null,
                };
              },
      );
      final expected = response == 'elevated' ? 'elevated' : 'unavailable';
      expect(await d.ensure(), expected);
      expect(await d.probe(), expected);
      expect(await d.install(), expected);
    }
  });

  test('automatic startup and manual repair share a running installation; detection waits for it', () async {
    messenger.setMockMethodCallHandler(security, (_) async => false);
    final pending = Completer<ProcessResult>();
    final calls = <String>[];
    final d = WindowsGamepadDriver(
      isWindows: true,
      runHelper: (op) async {
        calls.add(op);
        if (op == '--probe') return reply(0, {'available': true});
        return pending.future;
      },
    );
    final opening = d.ensure(),
        alsoOpening = d.ensure(),
        manual = d.install(),
        probe = d.probe();
    pending.complete(reply(0, {'status': 'ready'}));
    expect(
      await Future.wait([opening, alsoOpening, manual, probe]),
      everyElement('ready'),
    );
    expect(calls, ['--ensure-driver', '--probe']);
  });

  test('an existing version attempt is not readiness; manual repair remains available', () async {
    messenger.setMockMethodCallHandler(security, (_) async => false);
    final calls = <String>[];
    final d = WindowsGamepadDriver(
      isWindows: true,
      runHelper: (op) async {
        calls.add(op);
        return switch (op) {
          '--ensure-driver' => reply(0, {'status': 'already_attempted'}),
          '--probe' => reply(0, {
            'available': false,
            'install_supported': true,
          }),
          _ => reply(1223, {'status': 'cancelled'}),
        };
      },
    );
    final opening = d.ensure(), repair = d.install();
    expect(await opening, 'already_attempted');
    expect(await repair, 'cancelled');
    expect(await d.probe(), 'missing');
    expect(calls, ['--ensure-driver', '--install-driver', '--probe']);
  });
}
