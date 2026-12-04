import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'feature_calls.dart';

/// Capture a dedicated window behind another window, over a real authenticated
/// connection. Only the allowed project fixture is sampled or photographed.
Future<void> exerciseSeamless(
  FeatureRpc host,
  FeatureRpc viewer,
  Directory temp, {
  Future<void> Function()? disconnect,
}) async {
  if (!(Platform.isMacOS || Platform.isWindows)) return;
  FeatureRpc traced(FeatureRpc endpoint, String role) =>
      (String method, [Map<String, dynamic> params = const {}]) async {
        try {
          return await endpoint(method, params);
        } catch (e) {
          throw StateError('$role $method: $e');
        }
      };
  host = traced(host, 'Host');
  viewer = traced(viewer, 'Viewer');
  final flags = Platform.environment;
  final mustCapture = flags['RD_SEAMLESS_REQUIRE_NATIVE'] == '1';
  final screenshot = flags['RD_SEAMLESS_SCREENSHOT'];
  final showcase = Platform.isMacOS && screenshot != null;
  final repo = Directory.current.parent.parent.path;
  final initial = await viewer('seamless.status', {});
  expect(initial['enabled'], false);
  expect(initial['windows'], isEmpty);
  await expectLater(
    viewer('seamless.window.attach', {'window_id': 'unshared'}),
    throwsA(anything),
  );
  Future<Map<String, dynamic>> waitFor(
    FeatureRpc rpc,
    String method,
    Map<String, dynamic> p,
    bool Function(Map<String, dynamic>) check,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 16));
    Map<String, dynamic> last = {};
    do {
      final state = await rpc(method, p);
      last = state;
      if (check(state)) return state;
      await Future<void>.delayed(const Duration(milliseconds: 85));
    } while (DateTime.now().isBefore(deadline));
    fail(
      'Window operation timed out: $method, enabled=${last["enabled"]}, revision=${last["revision"]}, windows=${(last["windows"] as List?)?.length}, attached=${last["attached"]}, reason=${last["reason"]}',
    );
  }

  Future<void> checked(String executable, List<String> args) async {
    final result = await Process.run(executable, args);
    if (result.exitCode != 0) {
      fail('$executable exited with ${result.exitCode}: ${result.stderr}');
    }
  }

  Future<void> nativeExited(int pid) async {
    final deadline = DateTime.now().add(const Duration(seconds: 4));
    do {
      final result = Platform.isMacOS
          ? await Process.run('/bin/ps', ['-p', '$pid', '-o', 'comm='])
          : await Process.run('tasklist.exe', ['/FI', 'PID eq $pid', '/NH']);
      if (!result.stdout.toString().contains('rd-seamless-window')) return;
      await Future<void>.delayed(const Duration(milliseconds: 80));
    } while (DateTime.now().isBefore(deadline));
    fail('Native surface process remained alive after release.');
  }

  late Process fixture;
  StreamSubscription<String>? fixtureStderr;
  final fixtureStderrTail = <String>[];
  final fixtureClock = Stopwatch();
  var fixturePhase = 'process starting';
  if (Platform.isMacOS) {
    final base = '$repo/crates/seamless/native/macos';
    final contents = Directory('${temp.path}/SeamlessSample.app/Contents');
    final bin = Directory('${contents.path}/MacOS')
      ..createSync(recursive: true);
    await File('${contents.path}/Info.plist').writeAsString(
      '''<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.kiteclef.seamless.fixture.${DateTime.now().microsecondsSinceEpoch}</string><key>CFBundleName</key><string>Kiteclef Sample</string><key>CFBundleExecutable</key><string>KiteclefSample</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>''',
    );
    final executable = '${bin.path}/KiteclefSample';
    await checked('xcrun', [
      'clang',
      '-fobjc-arc',
      '-fblocks',
      '-framework',
      'Cocoa',
      '-framework',
      'ApplicationServices',
      '-framework',
      'ScreenCaptureKit',
      '-framework',
      'CoreMedia',
      '-framework',
      'CoreVideo',
      '-framework',
      'QuartzCore',
      '$base/fixture.m',
      '$base/backend.m',
      '-o',
      executable,
    ]);
    fixtureClock.start();
    fixture = await Process.start(executable, [if (showcase) '--showcase']);
  } else {
    final script = File('${temp.path}/seamless_window_fixture.ps1');
    await script.writeAsString(r'''
$ErrorActionPreference='Stop'
[Console]::Error.WriteLine("fixture:entry pid=$PID session=$([System.Diagnostics.Process]::GetCurrentProcess().SessionId) interactive=$([System.Environment]::UserInteractive) apartment=$([System.Threading.Thread]::CurrentThread.ApartmentState)")
[Console]::Error.Flush()
[Console]::Error.WriteLine('fixture:forms-load-begin')
[Console]::Error.Flush()
Add-Type -AssemblyName System.Windows.Forms
[Console]::Error.WriteLine('fixture:forms-loaded')
[Console]::Error.Flush()
Add-Type -AssemblyName System.Drawing
[Console]::Error.WriteLine('fixture:drawing-loaded')
[Console]::Error.Flush()
$a=New-Object Windows.Forms.Form
$a.Text='rd-seamless green'
$a.BackColor=[Drawing.Color]::Lime
$a.Size=New-Object Drawing.Size(300,220)
[Console]::Error.WriteLine('fixture:first-form-created')
[Console]::Error.Flush()
$a.Show()
[Console]::Error.WriteLine('fixture:first-form-shown')
[Console]::Error.Flush()
$b=New-Object Windows.Forms.Form
$b.Text='rd-seamless red'
$b.BackColor=[Drawing.Color]::Red
$b.Size=$a.Size
[Console]::Error.WriteLine('fixture:second-form-created')
[Console]::Error.Flush()
$b.Show()
[Console]::Error.WriteLine('fixture:second-form-shown')
[Console]::Error.Flush()
$b.Location=$a.Location
[Console]::WriteLine("$PID ready")
[Console]::Out.Flush()
[Console]::Error.WriteLine('fixture:ready-flushed')
[Console]::Error.Flush()
[Windows.Forms.Application]::Run($a)
''');
    fixtureClock.start();
    fixture = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-STA',
      '-File',
      script.path,
    ]);
  }
  stderr.writeln(
    'seamless-fixture: process started pid=${fixture.pid} elapsed=${fixtureClock.elapsed}',
  );
  fixtureStderr = fixture.stderr
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(
        (line) {
          final record = line.length > 2048 ? line.substring(0, 2048) : line;
          if (fixtureStderrTail.length == 32) fixtureStderrTail.removeAt(0);
          fixtureStderrTail.add(record);
          if (record.startsWith('fixture:')) fixturePhase = record;
          stderr.writeln(
            'seamless-fixture: child at ${fixtureClock.elapsed}: $record',
          );
        },
        onError: (Object error) {
          if (fixtureStderrTail.length == 32) fixtureStderrTail.removeAt(0);
          fixtureStderrTail.add('stderr decode error: $error');
        },
      );
  final lines = StreamIterator(
    fixture.stdout.transform(utf8.decoder).transform(const LineSplitter()),
  );
  try {
    final readyLine = lines.moveNext();
    var hasReadyLine = false;
    try {
      hasReadyLine = await readyLine.timeout(const Duration(seconds: 10));
    } on TimeoutException {
      final exitCode = await fixture.exitCode.timeout(
        const Duration(milliseconds: 100),
        onTimeout: () => -1,
      );
      if (exitCode != -1) {
        fail(
          'Seamless fixture exited before ready: pid=${fixture.pid}, '
          'exitCode=$exitCode, elapsed=${fixtureClock.elapsed}, '
          'phase=$fixturePhase, stderr=${fixtureStderrTail.join(' | ')}',
        );
      }
      stderr.writeln(
        'seamless-fixture: startup still pending at ${fixtureClock.elapsed}; '
        'phase=$fixturePhase, continuing to the 30s hard deadline',
      );
      hasReadyLine = await readyLine.timeout(
        const Duration(seconds: 20),
        onTimeout: () async {
          final lateExitCode = await fixture.exitCode.timeout(
            const Duration(milliseconds: 100),
            onTimeout: () => -1,
          );
          fail(
            'Seamless fixture ready deadline exceeded: pid=${fixture.pid}, '
            'exitCode=${lateExitCode == -1 ? 'still running or unknown' : lateExitCode}, '
            'elapsed=${fixtureClock.elapsed}, phase=$fixturePhase, '
            'stderr=${fixtureStderrTail.join(' | ')}',
          );
        },
      );
    }
    if (!hasReadyLine) {
      final exitCode = await fixture.exitCode.timeout(
        const Duration(milliseconds: 100),
        onTimeout: () => -1,
      );
      fail(
        'Seamless fixture exited before ready: pid=${fixture.pid}, '
        'exitCode=${exitCode == -1 ? 'still running or unknown' : exitCode}, '
        'elapsed=${fixtureClock.elapsed}, phase=$fixturePhase, '
        'stderr=${fixtureStderrTail.join(' | ')}',
      );
    }
    stderr.writeln(
      'seamless-fixture: parent received stdout at ${fixtureClock.elapsed}: ${lines.current}',
    );
    final pid = int.parse(lines.current.split(' ').first);
    final filter = {'owner_pid': pid};
    final preflight = await host('seamless.local.list', filter);
    if (preflight['screen_permission'] != true) {
      expect(initial['attached'], isEmpty);
      if (mustCapture) {
        fail('Screen recording permission was not granted to the Host.');
      }
      stdout.writeln(
        'Seamless: native screen capture permission unavailable, empty authorization verified.',
      );
      return;
    }
    final catalog = await waitFor(
      host,
      'seamless.local.list',
      filter,
      (state) => (state['windows'] as List).length >= 2,
    );
    final title = showcase ? '城市色彩采样' : 'rd-seamless green';
    final options = (catalog['windows'] as List).cast<Map>();
    final selected = options.singleWhere((w) => w['title'] == title);
    final allowControl = catalog['input_permission'] == true;
    await host('seamless.share', {
      'window_ids': [selected['id']],
      'app_ids': [],
      'control': allowControl,
      'allow_launch': false,
    });
    final shared = await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) => s['enabled'] == true && (s['windows'] as List).length == 1,
    );
    final info = (shared['windows'] as List).single as Map;
    expect(info['title'], title);
    expect(info['bundle_or_exe'], '');
    expect(shared['apps'], isEmpty);
    final response = await viewer('seamless.window.attach', {
      'window_id': info['window_id'],
    });
    final binding = Map<String, dynamic>.from(response['binding'] as Map);
    final status = await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) => (s['attached'] as List).any((w) => w['frames'] >= 3),
    );
    final surface = (status['attached'] as List).single as Map;
    final inspect = await viewer('seamless.window.inspect', binding);
    final rgb = (inspect['center_rgb'] as List).cast<int>();
    if (!showcase) {
      expect(rgb[1], greaterThan(190));
      expect(rgb[0], lessThan(65));
      expect(rgb[2], lessThan(65));
    }
    expect(inspect['native_surfaces'], 1);
    final view = inspect['viewport'] as Map;
    final point = {
      ...binding,
      'x': view['x'] + view['w'] / 2,
      'y': view['y'] + view['h'] / 2,
    };
    final mapped = await viewer('seamless.window.map_input', point);
    expect(
      (mapped['point']['pixel_x'] - surface['width'] / 2).abs(),
      lessThanOrEqualTo(1),
    );
    expect(
      (mapped['point']['pixel_y'] - surface['height'] / 2).abs(),
      lessThanOrEqualTo(1),
    );
    if (!allowControl) {
      await expectLater(
        viewer('seamless.window.focus', binding),
        throwsA(anything),
      );
    }
    if (showcase) {
      await checked('/usr/sbin/screencapture', [
        '-x',
        '-o',
        '-l',
        '${surface['native_window_id']}',
        screenshot,
      ]);
      expect(File(screenshot).lengthSync(), greaterThan(1000));
    }
    await viewer('seamless.window.detach', binding);
    await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) => (s['attached'] as List).isEmpty,
    );
    await expectLater(
      viewer('seamless.window.inspect', binding),
      throwsA(anything),
    );
    await nativeExited(inspect['native_pid'] as int);
    final second =
        (await viewer('seamless.window.attach', {
              'window_id': info['window_id'],
            }))['binding']
            as Map;
    expect(second['lease'], isNot(binding['lease']));
    // Repeating an older detach cannot close a freshly attached window.
    await viewer('seamless.window.detach', binding);
    await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) => (s['attached'] as List).any(
        (w) => w['lease'] == second['lease'] && w['frames'] > 0,
      ),
    );

    final localApp = (catalog['apps'] as List).single;
    // The macOS fixture has a unique test bundle. On Windows the forms reside
    // in PowerShell, so authorize just these two HWNDs, never its application.
    await host('seamless.share', {
      'window_ids': Platform.isMacOS
          ? []
          : options.map((w) => w['id']).toList(),
      'app_ids': Platform.isMacOS ? [localApp['id']] : [],
      'control': false,
      'allow_launch': Platform.isMacOS,
    });
    await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) => (s['windows'] as List).length == 2,
    );
    expect(
      (await viewer('seamless.windows.list', {}))['windows'],
      hasLength(2),
    );
    if (Platform.isMacOS) {
      expect((await viewer('seamless.apps.list', {}))['app_ids'], [
        localApp['id'],
      ]);
      await expectLater(
        viewer('seamless.app.launch', {'app_id': 'unapproved'}),
        throwsA(anything),
      );
      await viewer('seamless.app.launch', {'app_id': localApp['id']});
      // WindowServer can remove and recreate an application's window handles
      // during activation. Drive that transition on this specific test app.
      Future<void> fixtureCommand(String command) async {
        fixture.stdin.writeln(command);
        await fixture.stdin.flush();
        expect(
          await lines.moveNext().timeout(const Duration(seconds: 4)),
          true,
        );
        expect(lines.current, 'ok');
      }

      final before = await waitFor(viewer, 'seamless.windows.list', {}, (
        state,
      ) {
        return (state['windows'] as List).any((w) => w['title'] == title);
      });
      final old = (before['windows'] as List)
          .where((w) => w['title'] == title)
          .single['window_id'];
      await fixtureCommand('hide');
      await waitFor(viewer, 'seamless.windows.list', {}, (state) {
        final windows = state['windows'] as List;
        return windows.length == 1 &&
            windows.single['title'] == 'rd-seamless red';
      });
      await fixtureCommand('cover');
      final reopened = await waitFor(viewer, 'seamless.windows.list', {}, (
        state,
      ) {
        return (state['windows'] as List).any((w) => w['title'] == title);
      });
      final newWindow = (reopened['windows'] as List).singleWhere(
        (w) => w['title'] == title,
      );
      expect(newWindow['window_id'], isNot(old));
      await expectLater(
        viewer('seamless.window.attach', {'window_id': old}),
        throwsA(predicate((e) => e.toString().contains('FORBIDDEN'))),
      );
    }
    // Select from the current host directory, after launch and window creation.
    for (final label in [title, 'rd-seamless red']) {
      final current = await waitFor(viewer, 'seamless.windows.list', {}, (
        state,
      ) {
        final windows = state['windows'] as List;
        return windows.length == 2 && windows.any((w) => w['title'] == label);
      });
      final row = (current['windows'] as List).singleWhere(
        (w) => w['title'] == label,
      );
      await viewer('seamless.window.attach', {'window_id': row['window_id']});
    }
    final paired = await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) =>
          (s['attached'] as List).length == 2 &&
          (s['attached'] as List).every((w) => w['frames'] >= 1),
    );
    final pair = (paired['attached'] as List).cast<Map>();
    expect(pair.map((w) => w['native_window_id']).toSet(), hasLength(2));
    final newPid = pair.first['native_pid'] as int;
    for (final win in pair) {
      final readback = await viewer('seamless.window.inspect', {
        'window_id': win['window_id'],
        'lease': win['lease'],
      });
      expect(readback['native_surfaces'], 2);
    }
    await host('seamless.share', {
      'window_ids': [],
      'app_ids': [],
      'control': false,
      'allow_launch': false,
    });
    await waitFor(
      viewer,
      'seamless.status',
      {},
      (s) =>
          s['enabled'] == false &&
          (s['attached'] as List).isEmpty &&
          (s['windows'] as List).isEmpty,
    );
    await nativeExited(newPid);
    if (disconnect != null) {
      final local = await host('seamless.local.list', filter);
      final chosen = (local['windows'] as List).singleWhere(
        (w) => w['title'] == title,
      );
      await host('seamless.share', {
        'window_ids': [chosen['id']],
        'app_ids': [],
        'control': false,
        'allow_launch': false,
      });
      final finalShare = await waitFor(viewer, 'seamless.status', {}, (state) {
        final windows = state['windows'] as List;
        return state['enabled'] == true &&
            windows.length == 1 &&
            windows.single['title'] == title;
      });
      final window = (finalShare['windows'] as List).single;
      await viewer('seamless.window.attach', {
        'window_id': window['window_id'],
      });
      final active = await waitFor(viewer, 'seamless.status', {}, (state) {
        final attached = state['attached'] as List;
        return attached.length == 1 && attached.single['frames'] > 0;
      });
      final surfacePid =
          (active['attached'] as List).single['native_pid'] as int;
      await disconnect();
      await nativeExited(surfacePid);
    }
    stdout.writeln(
      'Seamless native window: ${surface['width']}×${surface['height']}, presented=${surface['frames']}, center RGB=$rgb, native surfaces 1→0 and 2→0, scoped coordinate mapping=verified, OS control granted=$allowControl, revoke cleanup verified, live-window disconnect cleanup=${disconnect != null}.',
    );
  } finally {
    await fixture.stdin.close();
    if (Platform.isWindows) fixture.kill();
    await fixture.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        fixture.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    await lines.cancel();
    await fixtureStderr.cancel();
  }
}
