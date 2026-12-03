import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/permission_onboarding.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'Host requests only the missing TCC identity after passive preflight',
    () async {
      final temp = await Directory.systemTemp.createTemp('rd-permission-test');
      addTearDown(() => temp.delete(recursive: true));
      final helper = File('${temp.path}/helper');
      await helper.writeAsString(r'''#!/bin/sh
dir=$(dirname "$0")
echo "$*" >> "$dir/calls"
if [ "$1" = "--request-permission" ]; then : > "$dir/allowed"; fi
if [ -f "$dir/allowed" ]; then val=true; else val=false; fi
printf '{"screen":true,"input":%s}\n' "$val"
''');
      expect((await Process.run('chmod', ['700', helper.path])).exitCode, 0);
      final calls = <String>[];
      var runnerInput = false;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(NodeConfig.permissionChannel, (
        MethodCall m,
      ) async {
        calls.add(m.method);
        if (m.method == 'requestInput') {
          expect(m.arguments, {'role': 'host'});
          runnerInput = true;
        }
        return {'screen': true, 'input': runnerInput};
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          NodeConfig.permissionChannel,
          null,
        ),
      );
      final config = NodeConfig(
        host: true,
        environment: {'RD_SCREEN_HELPER': helper.path},
      );
      expect((await config.permissions())['input'], false);
      expect(calls, ['status']);
      expect((await config.permissions(request: 'input'))['input'], false);
      expect(calls, ['status', 'status', 'requestInput']);
      final log = File('${temp.path}/calls');
      expect(
        (await log.readAsLines()).contains('--request-permission input'),
        false,
      );
      expect((await config.permissions(request: 'input'))['input'], true);
      expect(
        (await log.readAsLines()).where(
          (s) => s == '--request-permission input',
        ),
        hasLength(1),
      );
      await config.permissions(request: 'input');
      expect(calls.where((s) => s == 'requestInput'), hasLength(1));
      expect(
        (await log.readAsLines()).where(
          (s) => s == '--request-permission input',
        ),
        hasLength(1),
      );
      config.host = false;
      await expectLater(
        config.permissions(request: 'input'),
        throwsA(isA<RpcFailure>()),
      );
    },
    skip: !Platform.isMacOS,
  );

  group('helper unavailable', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<MethodCall> calls;
    late bool screen;
    setUp(() {
      calls = [];
      screen = false;
      messenger.setMockMethodCallHandler(NodeConfig.permissionChannel, (
        MethodCall m,
      ) async {
        calls.add(m);
        if (m.method == 'requestScreen') screen = true;
        return {'screen': screen, 'input': false};
      });
    });
    tearDown(
      () =>
          messenger.setMockMethodCallHandler(NodeConfig.permissionChannel, null),
    );
    NodeConfig config() => NodeConfig(
      host: true,
      environment: {
        'RD_SCREEN_HELPER': '/nonexistent/rd-screen-helper',
        'RD_PERMISSION_STATUS_BIN': '',
      },
    );

    test('request() still raises the native Runner prompt', () async {
      final c = config();
      final before = await c.permissions();
      expect(before['helper_available'], false);
      expect(before['screen'], false);
      final after = await c.permissions(request: 'screen');
      expect(calls.map((m) => m.method), ['status', 'status', 'requestScreen']);
      expect(calls.last.arguments, {'role': 'host'});
      expect(after['screen'], true, reason: 'a missing helper never hides a grant');
      expect(after['helper_available'], false);
    });

    test('SystemPermissionProbe asks the OS before anything else', () async {
      final opened = <String>[];
      final probe = SystemPermissionProbe(
        DeskController(initial: config()),
        platform: 'macos',
        launcher: (target) async => opened.add(target),
      );
      expect((await probe.read())[PermissionKind.screen], false);
      calls.clear();
      await probe.request(PermissionKind.screen);
      expect(calls.first.method, 'requestScreen');
      expect(calls.first.arguments, {'role': 'host'});
      expect((await probe.read())[PermissionKind.screen], true);
      expect(opened, isEmpty);
      await probe.openSettings(PermissionKind.input);
      expect(opened, [
        'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility',
      ]);
    });
  });
}
