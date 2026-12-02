import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';

void main() {
  test('ordinary launches use one bidirectional node, including existing role shortcuts', () {
    for (final role in [null, 'host', 'viewer']) {
      final env = {'RD_UI_ROLE': ?role, 'RD_DATA_DIR': '/private/test/device'};
      final config = NodeConfig.local(macOS: true, environment: env);
      expect(config.bidirectional, isTrue);
      expect(
        config.binary,
        endsWith(Platform.isWindows ? 'rd-host.exe' : 'rd-host'),
      );
      expect(config.arguments, [
        '--rpc',
        '--bidirectional',
        '--source',
        'screen',
        '--input-backend',
        'os',
      ]);
      expect(config.environment['RD_DATA_DIR'], env['RD_DATA_DIR']);
    }
    final demo = NodeConfig.local(
      macOS: true,
      environment: {'RD_UI_SOURCE': 'synthetic'},
    );
    expect(demo.arguments, [
      '--rpc',
      '--bidirectional',
      '--source',
      'synthetic',
      '--input-backend',
      'echo',
    ]);
  });
  test('stdio correlates reversed responses, receives UTF-8, times out and fails pending calls on EOF', () async {
    final node = await NodeRpcClient.launch(
      Platform.environment['FLUTTER_ROOT'] != null
          ? '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/${Platform.isWindows ? 'dart.exe' : 'dart'}'
          : 'dart',
      ['test/fixtures/stdio_node.dart'],
      environment: Platform.environment,
      timeout: const Duration(seconds: 5),
    );
    addTearDown(node.close);
    final event = node.events.firstWhere((e) => e.method == 'presence');
    final a = node.call('one', {'name': '中文'}),
        b = node.call('two', {'sequence': 2});
    expect(await b, {'sequence': 2});
    expect(await a, {'name': '中文'});
    expect((await event).data, {'name': '设备 ✓'});
    expect(node.diagnostics, contains('node diagnostics'));
    Future<void> code(String m, String c) => expectLater(
      node.call(m),
      throwsA(isA<RpcFailure>().having((e) => e.code, 'code', c)),
    );
    await code('fail', 'FORBIDDEN');
    await code('ignore', 'TIMEOUT');
    await code('eof', 'CLOSED');
    await node.close();
    await code('late', 'CLOSED');
  });
}
