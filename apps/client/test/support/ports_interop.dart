import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'feature_calls.dart';

/// Called with two already authenticated, mutually approved session RPC clients.
Future<void> exercisePorts(
  FeatureRpc host,
  FeatureRpc viewer,
  Directory temp,
) async {
  final loopback = InternetAddress.loopbackIPv4;
  for (final reverse in [false, true]) {
    final name = 'TCP ${reverse ? 'reverse' : 'forward'}';
    final target = await ServerSocket.bind(loopback, 0);
    final reserved = await ServerSocket.bind(loopback, 0);
    final listenPort = reserved.port;
    await reserved.close();
    final payload = Uint8List.fromList(
      List<int>.generate(24577, (n) => (n * 71 + 11) % 251),
    );
    final expected = Uint8List.fromList(payload.reversed.toList());
    final gotRequest = Completer<List<int>>();
    final sub = target.listen((socket) async {
      final bytes = BytesBuilder();
      try {
        await for (final chunk in socket) {
          bytes.add(chunk);
          if (bytes.length >= payload.length) {
            if (!gotRequest.isCompleted) gotRequest.complete(bytes.takeBytes());
            socket.add(expected);
            await socket.flush();
            break;
          }
        }
      } catch (e, st) {
        if (!gotRequest.isCompleted) gotRequest.completeError(e, st);
      } finally {
        await socket.close();
      }
    });
    String? id;
    try {
      final added = await viewer('ports.create', {
        'name': name,
        'direction': reverse ? 'remote_to_local' : 'local_to_remote',
        'local_port': reverse ? target.port : listenPort,
      });
      id = _select(added, name)['rule_id'] as String;
      await _waitRule(host, name, (r) => r['state'] == 'awaiting_local');
      await expectLater(
        Socket.connect(loopback, listenPort),
        throwsA(isA<SocketException>()),
      );
      await host('ports.approve', {
        'rule_id': id,
        'local_port': reverse ? listenPort : target.port,
      });
      await _waitRule(viewer, name, (r) => r['state'] == 'active');
      await _waitRule(host, name, (r) => r['state'] == 'active');
      final client = await Socket.connect(
        loopback,
        listenPort,
        timeout: const Duration(seconds: 3),
      );
      try {
        client.add(payload);
        await client.flush();
        final got = await client
            .fold<BytesBuilder>(BytesBuilder(), (b, part) => b..add(part))
            .timeout(const Duration(seconds: 8));
        expect(got.takeBytes(), orderedEquals(expected));
        expect(
          await gotRequest.future.timeout(const Duration(seconds: 2)),
          orderedEquals(payload),
        );
      } finally {
        client.destroy();
      }
      for (final rpc in [host, viewer]) {
        await _waitRule(
          rpc,
          name,
          (r) =>
              r['uploaded'] == payload.length &&
              r['downloaded'] == expected.length &&
              r['errors'] == 0,
        );
      }
      await host('ports.stop', {'rule_id': id});
      await _waitRule(viewer, name, (r) => r['state'] == 'stopped');
      await expectLater(
        Socket.connect(loopback, listenPort),
        throwsA(isA<SocketException>()),
      );
      await viewer('ports.remove', {'rule_id': id});
      id = null;
    } finally {
      if (id != null) {
        try {
          await viewer('ports.remove', {'rule_id': id});
        } catch (_) {}
      }
      await sub.cancel();
      await target.close();
    }
  }
}

Map<String, dynamic> _select(Map<String, dynamic> result, String name) {
  for (final rule in result['rules'] as List) {
    if (rule is Map && rule['name'] == name) {
      return Map<String, dynamic>.from(rule);
    }
  }
  return {};
}

Future<void> _waitRule(
  FeatureRpc rpc,
  String name,
  bool Function(Map<String, dynamic>) valid,
) async {
  final until = Stopwatch()..start();
  Map<String, dynamic> entry = {};
  while (until.elapsed < const Duration(seconds: 7)) {
    entry = _select(await rpc('ports.list'), name);
    if (valid(entry)) return;
    await Future<void>.delayed(const Duration(milliseconds: 45));
  }
  fail('Port rule $name did not reach expected state: $entry');
}
