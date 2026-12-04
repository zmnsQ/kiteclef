import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'feature_calls.dart';

/// The fixture replaces only the endpoints. Both peers use real Opus and DTLS.
Future<void> exerciseAvInput(
  FeatureRpc host,
  FeatureRpc viewer,
  Directory temp,
) async {
  Future<Map<String, dynamic>> until(
    FeatureRpc rpc,
    String kind,
    bool Function(Map<String, dynamic>) ok,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    Map<String, dynamic> state;
    do {
      state = await rpc('$kind.status', {});
      if (ok(state)) return state;
      await Future<void>.delayed(const Duration(milliseconds: 45));
    } while (DateTime.now().isBefore(deadline));
    fail('$kind did not reach expected state: $state');
  }

  // This case covers manual approval even when the account allows auto-attach.
  await host('gamepad.set', {'enabled': false});
  await viewer('gamepad.set', {'enabled': false});
  for (final rpc in [host, viewer]) {
    await until(
      rpc,
      'gamepad',
      (s) => s['enabled'] == false && s['peer_enabled'] == false,
    );
    for (final kind in ['mic', 'gamepad']) {
      final s = await rpc('$kind.status', {});
      expect(s['backend'], 'test_fixture');
      expect(s['enabled'], false);
      expect(s['active'], false);
    }
  }
  try {
    final source = (await viewer('mic.devices', {}))['devices'] as List;
    final sink = (await host('mic.devices', {}))['devices'] as List;
    expect(source.single['name'], 'Fixture microphone');
    expect(sink.single['name'], 'Fixture output');
    await expectLater(host('mic.set', {'enabled': true}), throwsA(anything));
    await viewer('mic.set', {'enabled': true, 'device': source.single['id']});
    await until(
      host,
      'mic',
      (s) => s['peer_enabled'] == true && s['active'] == false,
    );
    expect((await viewer('mic.status', {}))['frames'], 0);
    await host('mic.configure', {'device': sink.single['id']});
    await host('mic.set', {'enabled': true});
    final decoded = await until(
      host,
      'mic',
      (s) => s['active'] == true && s['frames'] >= 4 && s['level'] > 0,
    );
    expect(decoded['level'], lessThanOrEqualTo(1));
    await viewer('mic.set', {'enabled': true, 'muted': true});
    await until(
      host,
      'mic',
      (s) =>
          s['active'] == true &&
          s['frames'] >= 3 &&
          s['level'] == 0 &&
          s['peak'] == 0,
    );
    await viewer('mic.set', {'enabled': false});
    await until(
      host,
      'mic',
      (s) => s['active'] == false && s['peer_enabled'] == false,
    );

    final pads = (await viewer('gamepad.devices', {}))['devices'] as List;
    expect(pads.map((d) => d['slot']).toList(), [0, 1]);
    await viewer('gamepad.set', {
      'enabled': true,
      'slots': [0, 1],
    });
    await until(
      host,
      'gamepad',
      (s) => s['peer_enabled'] == true && s['active'] == false,
    );
    await host('gamepad.set', {
      'enabled': true,
      'slots': [0, 1],
    });
    final state = await until(
      host,
      'gamepad',
      (s) =>
          s['active'] == true &&
          s['connected'][0] &&
          s['connected'][1] &&
          s['fixture_axes'][1] == 123,
    );
    expect(state['connected'], [true, true, false, false]);
    await host('gamepad.test.rumble', {'slot': 1});
    expect(state['fixture_axes'], [0, 123, null, null]);
    final feedback = await until(viewer, 'gamepad', (s) => s['rumble'] >= 1);
    expect(feedback['fixture_rumble'], [1, 3800, 7600, 50]);
    await expectLater(
      host('gamepad.test.rumble', {'slot': 3}),
      throwsA(anything),
    );
    // Restore the outer scope immediately. Neither endpoint may reuse its old
    // local consent or submit a queued frame to the previous virtual devices.
    await host('session.permissions.set', {'input': false});
    await host('session.permissions.set', {'input': true});
    for (final peer in [host, viewer]) {
      final released = await until(
        peer,
        'gamepad',
        (s) =>
            s['permitted'] == true &&
            s['enabled'] == false &&
            s['active'] == false,
      );
      expect(released['connected'], [false, false, false, false]);
    }
    await expectLater(
      host('gamepad.test.rumble', {'slot': 0}),
      throwsA(anything),
    );
    await host('gamepad.set', {'enabled': false});
    await until(
      viewer,
      'gamepad',
      (s) => s['peer_enabled'] == false && s['active'] == false,
    );
    expect((await host('gamepad.status', {}))['connected'], [
      false,
      false,
      false,
      false,
    ]);
  } finally {
    for (final rpc in [viewer, host]) {
      for (final kind in ['gamepad', 'mic']) {
        await rpc('$kind.set', {'enabled': false});
      }
    }
  }
}
