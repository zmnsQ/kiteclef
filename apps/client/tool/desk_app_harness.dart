// Runs the production DeskApp, session workspace and both bundled RPC nodes.
// Fixture files are private to one invocation of measure_native_media.py.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:remote_desktop/main.dart' show DeskApp;
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final work = Directory(Platform.environment['RD_NATIVE_TEST_DIR']!);
  final config = jsonDecode(
    await File('${work.path}/control.json').readAsString(),
  );
  DeskController node(bool host) {
    final role = host ? 'host' : 'viewer';
    return DeskController(
      initial: NodeConfig(
        host: host,
        name: 'DeskApp $role',
        email: config['email'],
        password: config['password'],
        server: config['server'],
        ca: '${work.path}/ca.der',
        source: 'synthetic',
        inputBackend: 'echo',
        environment: {
          'RD_LOOPBACK_ICE': '1',
          'RD_FORCE_TURN': '0',
          'RD_STUN_URL': '',
          'RD_IDENTITY_DIR': '${work.path}/$role/identity',
          'RD_INBOX': '${work.path}/$role/inbox',
        },
      ),
    );
  }

  final host = node(true), viewer = node(false)..viewerMuted = true;
  runApp(DeskApp(controller: viewer));
  Future<void> until(bool Function() check, String step) async {
    final watch = Stopwatch()..start();
    while (!check()) {
      if (watch.elapsed > const Duration(seconds: 20) ||
          await File('${work.path}/stop').exists()) {
        throw StateError(
          '$step · ${viewer.error ?? host.error ?? 'timed out'}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  Map<String, dynamic> result;
  try {
    await Future.wait([host.login(), viewer.login()]);
    if (host.identity == null || viewer.identity == null) {
      throw StateError(host.error ?? viewer.error ?? 'login failed');
    }
    final media = viewer.nativeMedia;
    if (media == null) {
      throw StateError('bundled Viewer could not open the native plugin');
    }
    await media.setMuted(true);
    const scopes = {'view', 'audio'};
    final issued = await host.call('assist.create', {
      'scopes': scopes.toList(),
    });
    final grant = await viewer.call('assist.redeem', {'code': issued['code']});
    final connectAt = DateTime.now().microsecondsSinceEpoch;
    final watch = Stopwatch()..start();
    await viewer.connect(
      device: host.identity!['device_id'],
      key: host.identity!['public_key'],
      grants: scopes,
      mode: 'builtin.rtc',
      fallback: false,
      grantId: grant['grant']['grant_id'],
    );
    await until(() => host.invite != null, 'invitation');
    await host.connect(
      device: viewer.identity!['device_id'],
      key: viewer.identity!['public_key'],
      grants: scopes,
      mode: 'builtin.rtc',
      fallback: false,
      approval: host.invite!['sid'],
    );
    await until(() => viewer.ready && host.ready, 'approval');
    Map<String, dynamic> stats = {};
    bool mountedTexture = false;
    void inspect(Element e) {
      if (e.widget case final Texture texture
          when texture.textureId == media.textureId) {
        mountedTexture = true;
      }
      e.visitChildElements(inspect);
    }

    while (true) {
      stats = await media.stats();
      mountedTexture = false;
      final root = WidgetsBinding.instance.rootElement;
      if (root != null) inspect(root);
      if (mountedTexture &&
          stats['muted'] == true &&
          stats['hardware_decode'] == true &&
          (stats['presented_frames'] ?? 0) >= 45 &&
          (stats['audio_played'] ?? 0) >= 20 &&
          (stats['render_fps'] ?? 0) > 0) {
        break;
      }
      if (watch.elapsed > const Duration(seconds: 25) ||
          await File('${work.path}/stop').exists()) {
        throw StateError(
          'DeskApp texture mounted=$mountedTexture native=$stats',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
    result = {
      'ok': true,
      'mode': 'DeskApp',
      'source': 'synthetic',
      'path': viewer.path,
      'dtls_verified': viewer.proof.isNotEmpty,
      'texture_in_session_widget': mountedTexture,
      'scope': viewer.scopes.toList(),
      'observation_ms': watch.elapsedMilliseconds,
      'connect_to_first_texture_ms':
          ((stats['first_copy_unix_us'] as int) - connectAt) / 1000,
      ...stats,
    };
  } catch (e) {
    result = {'ok': false, 'error': e.toString()};
  } finally {
    try {
      if (viewer.ready) await viewer.disconnect();
    } finally {
      await Future.wait([host.logout(), viewer.logout()]);
    }
  }
  final temp = File('${work.path}/desk.part');
  await temp.writeAsString(jsonEncode(result), flush: true);
  await temp.rename('${work.path}/desk.json');
  exit(result['ok'] == true ? 0 : 1);
}
