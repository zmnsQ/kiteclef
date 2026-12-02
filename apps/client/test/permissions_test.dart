import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';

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
}
