import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'feature_calls.dart';

/// Both RPC functions address the existing authenticated session, with a
/// different real Rust process behind each. Only this test's directories are shared.
Future<void> exerciseFiles(
  FeatureRpc host,
  FeatureRpc viewer,
  Directory temp,
) async {
  final h = await Directory('${temp.path}/host-share').create();
  final v = await Directory('${temp.path}/viewer-share').create();
  expect((await host('fs.status', {'side': 'local'}))['shared'], false);
  expect((await viewer('fs.status', {'side': 'remote'}))['shared'], false);
  final hl = (await host('fs.share', {'path': h.path}))['lease'];
  final vl = (await viewer('fs.share', {'path': v.path}))['lease'];
  Future<Map<String, dynamic>> remote(
    FeatureRpc peer,
    String m,
    dynamic lease,
    Map<String, dynamic> p,
  ) => peer('fs.$m', {'side': 'remote', 'lease': lease, ...p});
  await remote(viewer, 'mkdir', hl, {'path': 'drop'});
  await remote(host, 'mkdir', vl, {'path': 'project'});
  await remote(host, 'rename', vl, {'from': 'project', 'to': 'media'});
  await Directory('${v.path}/media/empty').create();
  expect(
    (await remote(host, 'list', vl, {'path': ''}))['entries'],
    contains(isA<Map>().having((x) => x['path'], 'directory', 'media')),
  );
  await expectLater(
    remote(host, 'list', vl, {'path': '../'}),
    throwsA(anything),
  );
  await expectLater(
    remote(viewer, 'mkdir', hl, {'path': '../blocked'}),
    throwsA(anything),
  );
  if (!Platform.isWindows) {
    final outside = await Directory('${temp.path}/outside-file-test').create();
    await File('${outside.path}/sentinel').writeAsString('unshared');
    await Link('${v.path}/escape').create(outside.path);
    await expectLater(
      remote(host, 'list', vl, {'path': 'escape'}),
      throwsA(anything),
    );
    await expectLater(
      remote(host, 'delete', vl, {
        'paths': ['escape/sentinel'],
        'recursive': true,
        'confirmed': true,
      }),
      throwsA(anything),
    );
    expect(await File('${outside.path}/sentinel').readAsString(), 'unshared');
  }
  await File('${v.path}/media/small.txt').writeAsString('内容\n');
  final large = Uint8List.fromList(
    List.generate(2 * 1024 * 1024 + 7, (i) => (i * 73 + i ~/ 4096) & 255),
  );
  await File('${v.path}/large.bin').writeAsBytes(large);
  Future<Map<String, dynamic>> waitJob(
    FeatureRpc who,
    bool Function(Map<String, dynamic>) ok,
  ) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(minutes: 2)) {
      final r = await who('fs.job');
      if (ok(r)) return r;
      if (r['state'] == 'failed') fail('batch failed: ${r['error']}');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('timed out waiting for file batch');
  }

  final job = await viewer('fs.copy', {
    'side': 'local',
    'source_lease': vl,
    'destination_lease': hl,
    'base': '',
    'destination': 'drop',
    'paths': ['large.bin', 'media'],
  });
  await waitJob(
    viewer,
    (r) => r['state'] == 'running' && ((r['bytes'] ?? 0) as int) > 0,
  );
  await viewer('fs.pause', {'job_id': job['job_id']});
  await waitJob(viewer, (r) => r['state'] == 'paused');
  expect(await File('${h.path}/drop/large.bin').exists(), false);
  await viewer('fs.resume', {'job_id': job['job_id']});
  final done = await waitJob(viewer, (r) => r['state'] == 'complete');
  expect(done['resumed_bytes'], greaterThan(0));
  expect(done['files'], 2);
  expect(
    sha256.convert(await File('${h.path}/drop/large.bin').readAsBytes()),
    sha256.convert(large),
  );
  expect(await Directory('${h.path}/drop/media/empty').exists(), true);
  expect(await File('${h.path}/drop/media/small.txt').readAsString(), '内容\n');
  // Initiate the reverse direction as a pull, including an empty directory.
  await host('fs.copy', {
    'side': 'remote',
    'source_lease': vl,
    'destination_lease': hl,
    'base': '',
    'destination': '',
    'paths': ['media'],
  });
  await waitJob(host, (r) => r['state'] == 'complete');
  await File('${h.path}/media/from-host.txt').writeAsString('reverse');
  await viewer('fs.copy', {
    'side': 'remote',
    'source_lease': hl,
    'destination_lease': vl,
    'base': 'media',
    'destination': '',
    'paths': ['media/from-host.txt'],
  });
  await waitJob(viewer, (r) => r['state'] == 'complete');
  expect(await File('${v.path}/from-host.txt').readAsString(), 'reverse');
  await expectLater(
    remote(host, 'delete', vl, {
      'paths': ['from-host.txt'],
      'recursive': true,
    }),
    throwsA(anything),
  );
  expect(await File('${v.path}/from-host.txt').exists(), true);
  await remote(host, 'delete', vl, {
    'paths': ['from-host.txt'],
    'recursive': false,
    'confirmed': true,
  });
  expect(await File('${v.path}/from-host.txt').exists(), false);
  await File('${v.path}/collision.txt').writeAsString('new');
  await File('${h.path}/collision.txt').writeAsString('original');
  final conflict = await viewer('fs.copy', {
    'side': 'local',
    'source_lease': vl,
    'destination_lease': hl,
    'base': '',
    'destination': '',
    'paths': ['collision.txt'],
  });
  final failed = await waitJob(viewer, (r) => r['state'] == 'failed');
  expect(failed['error'], 'DESTINATION_EXISTS');
  expect(failed['path'], 'collision.txt');
  expect(await File('${h.path}/collision.txt').readAsString(), 'original');
  await remote(viewer, 'rename', hl, {
    'from': 'collision.txt',
    'to': 'preserved.txt',
  });
  await viewer('fs.resume', {'job_id': conflict['job_id']});
  await waitJob(viewer, (r) => r['state'] == 'complete');
  expect(await File('${h.path}/collision.txt').readAsString(), 'new');
  expect(await File('${h.path}/preserved.txt').readAsString(), 'original');
  // Revocation and immediate regrant must retire queued writes and both leases.
  await File('${v.path}/toggle.bin').writeAsBytes(large);
  final interrupted = await viewer('fs.copy', {
    'side': 'local',
    'source_lease': vl,
    'destination_lease': hl,
    'base': '',
    'destination': '',
    'paths': ['toggle.bin'],
  });
  await waitJob(
    viewer,
    (r) => r['state'] == 'running' && (r['bytes'] as num? ?? 0) > 0,
  );
  await host('session.permissions.set', {'file': false});
  await host('session.permissions.set', {'file': true});
  await waitJob(
    viewer,
    (r) => r['state'] == 'paused' || r['state'] == 'failed',
  );
  expect(await File('${h.path}/toggle.bin').exists(), false);
  await expectLater(
    remote(viewer, 'list', hl, {'path': ''}),
    throwsA(anything),
  );
  // The same root can resume only after a fresh, explicit local command.
  await viewer('fs.resume', {'job_id': interrupted['job_id']});
  final restored = await waitJob(viewer, (r) => r['state'] == 'complete');
  expect(restored['resumed_bytes'], greaterThan(0));
  expect(
    sha256.convert(await File('${h.path}/toggle.bin').readAsBytes()),
    sha256.convert(large),
  );
  await host('fs.unshare');
  await viewer('fs.unshare');
  await expectLater(
    remote(viewer, 'list', hl, {'path': ''}),
    throwsA(anything),
  );
}
