import 'support/feature_calls.dart';
import 'support/files_interop.dart';
import 'support/ports_interop.dart';
import 'support/avinput_interop.dart';
import 'support/usb_interop.dart';
import 'support/terminal_interop.dart';
import 'support/seamless_interop.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:remote_desktop/main.dart';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

/// Subscribe before each command, retaining events that can arrive before its reply.
class Peer {
  Peer(this.rpc) {
    sub = rpc.events.listen((e) {
      if ([
        'media.pcm',
        'media.audio',
        'media.video',
        'heartbeat',
      ].contains(e.method)) {
        return;
      }
      queue.add(e);
      if (queue.length > 600) queue.removeAt(0);
    });
  }
  final NodeRpcClient rpc;
  final queue = <NodeEvent>[];
  late final StreamSubscription<NodeEvent> sub;
  Future<Obj> event(String name, [bool Function(Obj)? where]) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 20)) {
      final i = queue.indexWhere(
        (e) => e.method == name && (where?.call(e.data) ?? true),
      );
      if (i >= 0) return queue.removeAt(i).data;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw StateError(
      'Timed out waiting for $name. Events: ${queue.map((e) => e.method).toSet()}, stderr: ${rpc.diagnostics}',
    );
  }

  Future<void> close() async {
    await sub.cancel();
    await rpc.close();
  }

  Future<Obj> call(String method, [Obj params = const {}]) async {
    try {
      return await rpc.call(method, params);
    } catch (error) {
      if (error is! RpcFailure || error.code != 'CLOSED') rethrow;
      final exitCode = await rpc.processExitCode;
      final stderr = rpc.diagnostics
          .map((line) {
            var redacted = line;
            for (final value in params.values.whereType<String>()) {
              if (value.isNotEmpty) {
                redacted = redacted.replaceAll(value, '[redacted]');
              }
            }
            return redacted;
          })
          .join('\n');
      throw TestFailure(
        'RPC $method failed: $error; process exit: '
        '${exitCode == null ? 'still running or unavailable' : '0x${exitCode.toRadixString(16)} ($exitCode)'}; '
        'node stderr:\n$stderr',
      );
    }
  }
}

void main() {
  LiveTestWidgetsFlutterBinding().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'one identity per desktop: invited signup, assistance, media and files, then reverse control without logging in again',
    (tester) async {
      final client = Directory.current, root = client.parent.parent;
      final temp = await Directory.systemTemp.createTemp('rd-flutter-test-');
      addTearDown(() => temp.delete(recursive: true));
      Future<void> run(String command, List<String> args, String dir) async {
        final r = await Process.run(command, args, workingDirectory: dir);
        expect(r.exitCode, 0, reason: r.stderr.toString());
      }

      final suffix = Platform.isWindows ? '.exe' : '';
      final controlBinary = '${temp.path}/control$suffix';
      await Future.wait([
        run('go', [
          'build',
          '-o',
          controlBinary,
          './cmd/control',
        ], '${root.path}/services/control'),
        run('cargo', [
          'build',
          '--locked',
          '--features',
          'interop-tests',
          '-p',
          'rd-host',
          '-p',
          'rd-viewer',
          '-p',
          'rd-seamless',
        ], root.path),
        run('go', ['run', 'tool/local_ca.go', temp.path], client.path),
      ]);
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      const email = 'flutter@example.test';
      String randomSecret() => base64UrlEncode(
        List.generate(24, (_) => Random.secure().nextInt(256)),
      );
      final password = randomSecret(), inviteCode = randomSecret();
      final guestPassword = randomSecret();
      final control = await Process.start(
        controlBinary,
        [],
        includeParentEnvironment: false,
        environment: {
          ...Map.of(Platform.environment)..removeWhere(
            (key, _) => {
              'DATABASE_URL',
              'CONTROL_KEY',
              'TURN_SECRET',
              'TURN_URLS',
            }.contains(key.toUpperCase()),
          ),
          'CONTROL_ADDR': '127.0.0.1:$port',
          'SEED_EMAIL': 'seed@example.test',
          'SEED_PASSWORD': guestPassword,
          'REGISTRATION_MODE': 'invite',
          'REGISTRATION_INVITE_CODES': inviteCode,
          'TLS_CERT': '${temp.path}/server.pem',
          'TLS_KEY': '${temp.path}/server.key',
        },
      );
      final serverLog = control.stderr.transform(utf8.decoder).join();
      unawaited(control.stdout.drain<void>());
      addTearDown(() async {
        control.kill();
        await control.exitCode;
        await serverLog;
      });
      final ca = await File('${temp.path}/ca.pem').readAsBytes();
      final trust = SecurityContext()..setTrustedCertificatesBytes(ca);
      for (var i = 0; ; i++) {
        try {
          final s = await SecureSocket.connect(
            '127.0.0.1',
            port,
            context: trust,
          );
          s.destroy();
          break;
        } on SocketException {
          if (i == 100) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      await tester.binding.setSurfaceSize(const Size(1130, 760));
      tester.view.physicalSize = const Size(1130, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> waitFor(
        bool Function() condition,
        String label, {
        String Function()? details,
      }) async {
        final elapsed = Stopwatch()..start();
        while (!condition()) {
          if (elapsed.elapsed > const Duration(seconds: 15)) {
            fail('等待 $label 超时${details == null ? '' : '\n${details()}'}');
          }
          await tester.pump(const Duration(milliseconds: 35));
        }
      }

      final binaries =
          Platform.environment['CARGO_TARGET_DIR'] ?? '${root.path}/target';
      final registrationEvents = <NodeEvent>[];
      final registrationEventSubscriptions = <StreamSubscription<NodeEvent>>[];
      Future<NodeTransport> startRegistrationNode(NodeConfig config) async {
        final node = await NodeRpcClient.start(config);
        registrationEventSubscriptions.add(
          node.events.listen((event) {
            if ({
              'session.invited',
              'session.ready',
              'session.closed',
              'dtls.verified',
              'engine',
            }.contains(event.method)) {
              registrationEvents.add(event);
              if (registrationEvents.length > 40) {
                registrationEvents.removeAt(0);
              }
            }
          }),
        );
        return node;
      }

      final registration = DeskController(
        starter: startRegistrationNode,
        initial: NodeConfig(
          bidirectional: true,
          name: 'Flutter Viewer',
          server: 'https://127.0.0.1:$port/v1',
          executable: '$binaries/debug/rd-host$suffix',
          ca: '${temp.path}/ca.der',
          environment: {
            'RD_IDENTITY_DIR': '${temp.path}/registration/identity',
            'RD_INBOX': '${temp.path}/registration/inbox',
            'RD_LOOPBACK_ICE': '1',
          },
        ),
      );
      addTearDown(registration.dispose);
      addTearDown(() async {
        for (final subscription in registrationEventSubscriptions) {
          await subscription.cancel();
        }
      });
      await tester.pumpWidget(
        DeskApp(key: const Key('register-account'), controller: registration),
      );
      await waitFor(
        () => registration.authenticated && registration.isGuest,
        '打开工作台并注册临时被控设备',
      );
      expect(find.byKey(const Key('login')), findsNothing);
      expect(registration.signedIn, isFalse);
      await tester.tap(find.byKey(const Key('account-login')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('open-registration')));
      await tester.tap(find.byKey(const Key('open-registration')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('register-email')), email);
      await tester.enterText(
        find.byKey(const Key('register-password')),
        password,
      );
      final inviteField = find.byKey(const Key('register-invite'));
      await waitFor(() => inviteField.evaluate().isNotEmpty, '读取真实服务的邀请码注册策略');
      await tester.enterText(inviteField, 'invalid-invitation');
      await tester.tap(find.byKey(const Key('submit-registration')));
      await waitFor(
        () => find.textContaining('服务器未开放注册').evaluate().isNotEmpty,
        '无效邀请码提示',
      );
      await tester.enterText(
        find.byKey(const Key('register-invite')),
        inviteCode,
      );
      await tester.tap(find.byKey(const Key('submit-registration')));
      await waitFor(
        () => find.byKey(const Key('submit-registration')).evaluate().isEmpty,
        '注册完成并返回登录',
      );
      expect(registration.signedIn, isFalse);
      await tester.tap(find.byKey(const Key('account-cancel')));
      await tester.pumpAndSettle();
      expect(registration.devices, isEmpty);

      final usbHost = await UsbFixture.start('1-7', 7),
          usbViewer = await UsbFixture.start('1-9', 9);
      addTearDown(usbHost.close);
      addTearDown(usbViewer.close);
      Future<Peer> node(String name, {bool unavailableInput = false}) async {
        final p = Peer(
          await NodeRpcClient.start(
            NodeConfig(
              bidirectional: true,
              executable: '$binaries/debug/rd-host$suffix',
              ca: '${temp.path}/ca.der',
              inputBackend: unavailableInput ? 'os' : 'echo',
              environment: {
                if (unavailableInput)
                  'RD_SCREEN_HELPER': '${temp.path}/missing-input-helper',
                'RD_IDENTITY_DIR': '${temp.path}/$name/identity',
                'RD_AVINPUT_FIXTURE': '1',
                'RD_TEST_USBIP_DAEMON': name == 'studio'
                    ? usbHost.address
                    : usbViewer.address,
                'RD_INBOX': '${temp.path}/$name/inbox',
                'RD_LOOPBACK_ICE': '1',
                'RD_FORCE_TURN': '0',
                'RD_STUN_URL': '',
              },
            ),
          ),
        );
        addTearDown(p.close);
        return p;
      }

      final host = await node('studio'), viewer = await node('desk');
      Future<Obj> login(Peer peer, String name) => peer.call('login', {
        'server': 'https://127.0.0.1:$port/v1',
        'email': email,
        'password': password,
        'name': name,
      });
      final hi = await login(host, 'Flutter Host');
      expect(hi['mode'], 'bidirectional');
      expect((await host.call('incoming.get'))['enabled'], true);

      // The host may lack OS accessibility permission even when same-account
      // access is enabled. Its input lease must fail closed while video starts.
      final limitedHost = await node('limited-input', unavailableInput: true);
      final limitedId = await login(limitedHost, 'Read-only workstation');
      final limited = await host.call('connect', {
        'peer_id': limitedId['device_id'],
        // The released Android 0.2.3 viewer requests these optional scopes.
        'scopes': [
          'view',
          'audio',
          'input',
          'clipboard.read',
          'clipboard.write',
          'file.read',
          'file.write',
        ],
      });
      bool limitedSession(Obj event) => event['sid'] == limited['sid'];
      final automatic = await limitedHost.event(
        'session.invited',
        limitedSession,
      );
      expect(automatic['approval_policy'], 'auto');
      expect(
        automatic['granted_scopes'],
        unorderedEquals(['view', 'audio', 'input']),
      );
      for (final end in [host, limitedHost]) {
        await end.event('session.ready', limitedSession);
        final lost = await end.event('session.input_degraded', limitedSession);
        expect(lost['reason'], 'host_input_permission');
      }
      await host.event('media.preview', limitedSession);
      await host.call('disconnect', {'sid': limited['sid'], 'generation': 1});
      for (final end in [host, limitedHost]) {
        await end.event('session.closed', limitedSession);
      }
      await limitedHost.close();

      // A guest has no account credentials. The signed-in caller still needs
      // both the assistance grant and a local click on the incoming prompt.
      final helper = await node('guest-helper');
      final helperId = await helper.call('login', {
        'server': 'https://127.0.0.1:$port/v1',
        'name': 'Guest Support',
        'email': 'seed@example.test',
        'password': guestPassword,
      });
      final guestDevice = registration.identity!['device_id'];
      final help = await registration.call('assist.create', {
        'scopes': ['view'],
      });
      expect(help['code'], matches(RegExp(r'^\d{8}$')));
      await expectLater(
        registration.call('assist.redeem', {'code': help['code']}),
        throwsA(isA<RpcFailure>()),
      );
      await expectLater(
        registration.call('connect', {
          'peer_id': helperId['device_id'],
          'scopes': ['view'],
        }),
        throwsA(isA<RpcFailure>()),
      );
      await expectLater(
        registration.call('assist.create', {
          'scopes': ['view', 'terminal'],
        }),
        throwsA(isA<RpcFailure>()),
      );
      final grant = await helper.call('assist.redeem', {'code': help['code']});
      final guestVisit = await helper.call('connect', {
        'peer_id': guestDevice,
        'grant_id': grant['grant']['grant_id'],
        'scopes': ['view'],
      });
      await waitFor(
        () =>
            registration.invite?['sid'] == guestVisit['sid'] &&
            find.byKey(const Key('pair-submit')).evaluate().isNotEmpty,
        '访客本机收到审批',
      );
      expect(registration.ready, isFalse);
      await tester.tap(find.byKey(const Key('pair-submit')));
      await waitFor(
        () => registration.ready && registration.isSessionHost,
        '免登录被控端完成手工审批',
        details: () =>
            'host state: sid=${registration.sid}, role=${registration.sessionRole}, '
            'ready=${registration.ready}, connecting=${registration.connecting}, '
            'invite=${registration.invite == null ? 'cleared' : 'pending'}, '
            'error=${registration.error ?? 'none'}; '
            'host events=${registrationEvents.map((e) => e.method).join(',')}; '
            'host session markers=${registrationEvents.map((e) => '${e.method} '
                'sid=${e.data['sid'] ?? '-'} gen=${e.data['generation'] ?? '-'} '
                'role=${e.data['role'] ?? '-'} reason=${e.data['reason'] ?? '-'}').join(' | ')}; '
            'requester events=${helper.queue.map((e) => e.method).toSet().join(',')}',
      );
      await helper.event('media.preview', (p) => p['sid'] == guestVisit['sid']);
      expect(registration.signedIn, isFalse);
      await registration.disconnect();
      await helper.event(
        'session.closed',
        (p) => p['sid'] == guestVisit['sid'],
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await registration.logout();
      final d = DeskController(
        starter: (config) async =>
            config.renderMedia ? viewer.rpc : (await node('desk-guest')).rpc,
        initial: NodeConfig(
          bidirectional: true,
          name: 'Flutter Viewer',
          server: 'https://127.0.0.1:$port/v1',
          email: email,
          password: password,
        ),
      );

      await tester.pumpWidget(DeskApp(controller: d));
      await waitFor(() => d.authenticated && d.isGuest, '第二台电脑先以访客进入');
      final beforeLogin = await d.call('assist.create', {
        'scopes': ['view'],
      });
      await tester.tap(find.byKey(const Key('account-login')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('login')));
      await tester.tap(find.byKey(const Key('login')));
      await waitFor(
        () => !d.busy && find.text('Flutter Host').evaluate().isNotEmpty,
        '真实设备列表',
      );
      await expectLater(
        host.call('assist.redeem', {'code': beforeLogin['code']}),
        throwsA(isA<RpcFailure>()),
      );
      expect(d.signedIn, isTrue);
      final vi = d.identity!;
      expect(vi['mode'], 'bidirectional');
      expect(d.allowIncoming, true);
      await d.setAllowIncoming(false);
      expect(hi['public_key'], isNot(vi['public_key']));
      final issued = await host.call('assist.create', {'scopes': allScopes});
      final code = issued['code'] as String;
      expect(code, matches(RegExp(r'^[0-9]{8}$')));
      await tester.tap(find.byKey(const Key('open-assist')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('assist-digits')), code);
      await tester.pump();
      await tester.tap(find.byKey(const Key('assist-submit')));
      await waitFor(() => d.sid != null, '输入协助码直接发出请求');
      expect(find.byKey(const Key('pair-submit')), findsNothing);
      await expectLater(
        viewer.call('assist.redeem', {'code': code}),
        throwsA(isA<RpcFailure>()),
      );
      final sid = d.sid;
      final invite = await host.event('session.invited');
      expect(invite['sid'], sid);
      expect(invite['role'], 'host');
      expect(invite['approval_policy'], 'ask');
      expect(invite['peer_key'], vi['public_key']);
      expect(invite['peer_id'], vi['device_id']);
      await host.call('approve', {
        'sid': sid,
        'peer_id': vi['device_id'],
        'pinned_key': vi['public_key'],
        'scopes': allScopes,
      });
      for (final end in [host, viewer]) {
        await end.event('dtls.verified');
        final ready = await end.event('session.ready');
        expect(ready['sid'], sid);
        expect(ready['role'], end == host ? 'host' : 'viewer');
      }
      Future<Obj> command(Peer end, String m, [Obj param = const {}]) =>
          end.call(m, {'sid': sid, 'generation': 1, ...param});
      FeatureRpc endpoint(Peer peer) =>
          (String m, [Obj p = const {}]) => command(peer, m, p);
      final hostFeature = endpoint(host), viewerFeature = endpoint(viewer);
      for (final unavailable in ['terminal.list', 'seamless.status']) {
        await expectLater(
          viewerFeature(unavailable),
          throwsA(
            isA<RpcFailure>().having(
              (e) => e.code,
              'code',
              'CAPABILITY_UNAVAILABLE',
            ),
          ),
        );
      }
      await exercisePorts(hostFeature, viewerFeature, temp);
      await exerciseFiles(hostFeature, viewerFeature, temp);
      await exerciseAvInput(hostFeature, viewerFeature, temp);
      try {
        await exerciseUsb(hostFeature, viewerFeature, usbHost, usbViewer);
      } catch (error) {
        fail(
          '$error\nHost node diagnostics:\n${host.rpc.diagnostics.join('\n')}\n'
          'Viewer node diagnostics:\n${viewer.rpc.diagnostics.join('\n')}',
        );
      }
      final config = await viewer.call('config.get');
      final revision = config['revision'];
      final updated = await viewer.call('config.put', {
        'expected_revision': revision,
        'preferences': {
          ...config['preferences'],
          'desktop_settings': {'quality': 'qhd', 'boss_key': 'F9'},
        },
      });
      expect(updated['revision'], revision + 1);
      expect(
        (await viewer.call(
          'config.get',
        ))['preferences']['desktop_settings']['quality'],
        'qhd',
      );
      await expectLater(
        viewer.call('config.put', {
          'expected_revision': revision,
          'preferences': {},
        }),
        throwsA(isA<RpcFailure>()),
      );
      final diagnostic = await viewer.call('network.diagnose');
      expect(diagnostic['control_ok'], isTrue);
      // A viewer cannot mutate the host topology. Synthetic and echo hosts also
      // reject OS actions before any native display or input helper is started.
      for (final (end, method, params) in <(Peer, String, Obj)>[
        (
          viewer,
          'virtual_display.create',
          {'width': 1920, 'height': 1080, 'fps': 60},
        ),
        (host, 'display.select', {'display_id': 'missing-fixture-display'}),
        (
          host,
          'media.profile.set',
          {
            'codec': 'h264',
            'width': 1920,
            'height': 1080,
            'fps': 60,
            'bitrate': 12000000,
          },
        ),
        (host, 'host_input_lock.set', {'enabled': true}),
      ]) {
        await expectLater(
          command(end, method, params),
          throwsA(isA<RpcFailure>()),
        );
      }
      final jpeg = await viewer.event('media.preview');
      expect(jpeg['mime'], 'image/jpeg');
      await waitFor(
        () => viewer.queue.any(
          (e) => e.method == 'engine' && e.data['type'] == 'presented',
        ),
        '工作台渲染 JPEG 并回执',
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('hud-metrics')),
          matching: find.textContaining('LAN'),
        ),
        findsOneWidget,
      );
      await waitFor(
        () => tester
            .widgetList<RawImage>(find.byType(RawImage))
            .any((w) => w.image?.width == 320 && w.image?.height == 180),
        '320 × 180 的已解码预览帧',
      );
      final stats = await viewer.event(
        'session.stats',
        (p) =>
            (p['video']?['frames'] ?? 0) > 1 &&
            (p['audio']?['packets'] ?? 0) > 0,
      );
      expect(stats['path']['badge'], 'LAN');
      await command(viewer, 'input.key', {'usage': 4, 'down': true});
      await host.event('input.state', (p) => p['state']['keys'].contains(4));
      await command(viewer, 'input.state', {'keys': [], 'buttons': []});
      await host.event('input.state', (p) => p['state']['keys'].isEmpty);
      // A new input grant establishes a fresh baseline for cumulative motion.
      await command(viewer, 'input.motion', {'x_total': 0, 'y_total': 0});
      await command(viewer, 'input.motion', {'x_total': 13, 'y_total': -4});
      await host.event('input.motion', (p) => p['dx'] == 13 && p['dy'] == -4);
      await command(viewer, 'input.absolute', {'x': 0.75, 'y': 0.25});
      await host.event(
        'input.absolute',
        (p) => p['payload']['x'] == 0.75 && p['payload']['y'] == 0.25,
      );
      await command(viewer, 'input.wheel', {'dx': -2, 'dy': 3});
      await host.event('input.wheel', (p) => p['payload']['dy'] == 3);
      for (final bad in [
        {'x': -0.1, 'y': 0.5},
        {'x': 0.5, 'y': 0.5, 'display_id': 'other'},
      ]) {
        await expectLater(
          command(viewer, 'input.absolute', bad),
          throwsA(isA<RpcFailure>()),
        );
      }
      for (final (from, to, msg) in [
        (host, viewer, '来自 Host ✓'),
        (viewer, host, '来自 Viewer ✓'),
      ]) {
        await command(from, 'clipboard.set', {'text': msg});
        await to.event('clipboard.changed', (p) => p['text'] == msg);
        expect(
          (await command(to, 'clipboard.set', {'text': msg}))['suppressed'],
          true,
        );
      }
      final content = Uint8List.fromList(
        List.generate(65570, (i) => (i * 37) % 256),
      );
      final file = File('${temp.path}/source.bin');
      await file.writeAsBytes(content);
      final digest = sha256.convert(content).toString();
      final outgoing = await command(viewer, 'file.send', {'path': file.path});
      final id = outgoing['file_id'];
      final offer = await host.event('file.offered', (p) => p['file_id'] == id);
      expect(offer['sha256'], digest);
      await command(host, 'file.accept', {'file_id': id});
      final received = await host.event(
        'file.received',
        (p) => p['file_id'] == id,
      );
      expect(received['sha256'], digest);
      expect(await File(received['path']).readAsBytes(), content);
      expect(
        (await viewer.event(
          'file.result',
          (p) => p['file_id'] == id,
        ))['status'],
        'complete',
      );
      if (find.byKey(const Key('disconnect')).evaluate().isEmpty) {
        await tester.tap(find.byKey(const Key('session-open-controls')));
        await tester.pump();
      }
      final disconnect = find.byKey(const Key('disconnect')).hitTestable();
      await waitFor(() => disconnect.evaluate().isNotEmpty, '展开远控工具栏的断开按钮');
      await tester.tap(disconnect);
      await host.event('session.closed', (p) => p['sid'] == sid);
      await waitFor(() => d.sid == null && !d.connecting, '返回设备页');

      // Exercise each desktop extension only after the Host explicitly approves
      // the fresh signed scopes, including on same-account reconnection.
      Future<String> workbench({String? code}) async {
        const scopes = ['view', 'input', 'terminal', 'seamless'];
        final request = await viewer.call('connect', {
          'peer_id': hi['device_id'],
          'scopes': scopes,
          'grant_id': ?code,
        });
        final wsid = request['sid'] as String;
        final invitation = await host.event(
          'session.invited',
          (p) => p['sid'] == wsid,
        );
        expect(invitation['approval_policy'], 'ask');
        await host.call('approve', {
          'sid': wsid,
          'peer_id': vi['device_id'],
          'scopes': scopes,
        });
        for (final end in [host, viewer]) {
          await end.event('dtls.verified', (p) => p['sid'] == wsid);
          final ready = await end.event(
            'session.ready',
            (p) => p['sid'] == wsid,
          );
          expect(
            ready['extensions'],
            containsAll([
              'rd.term.v1',
              if (Platform.isMacOS || Platform.isWindows) 'rd.seamless.v1',
            ]),
          );
        }
        return wsid;
      }

      FeatureRpc workbenchRpc(Peer end, String forSession) =>
          (String method, [Obj args = const {}]) =>
              end.call(method, {'sid': forSession, 'generation': 1, ...args});
      Future<void> closeWorkbench(String wsid) async {
        await viewer.call('disconnect', {'sid': wsid, 'generation': 1});
        for (final end in [viewer, host]) {
          await end.event('session.closed', (p) => p['sid'] == wsid);
        }
      }

      // Start a real data-only USB session and issue runtime RPCs after ready.
      // The earlier desktop exerciseUsb call independently covers legacy view.
      final previousTools =
          (await host.call('incoming.get'))['account_capabilities']
              as List<dynamic>;
      await host.call('incoming.set', {
        'account_capabilities': [...previousTools, 'usb'],
      });
      final usbSession = await viewer.call('connect', {
        'peer_id': hi['device_id'],
        'capability': 'usb',
        'scopes': ['usb'],
      });
      final usbSid = usbSession['sid'] as String;
      bool signedUsbSession(Obj p) => p['sid'] == usbSid;
      for (final end in [host, viewer]) {
        final ready = await end.event('session.ready', signedUsbSession);
        expect(ready['scopes'], ['usb']);
        expect(ready['extensions'], ['usb']);
        final rpc = workbenchRpc(end, usbSid);
        expect((await rpc('usb.status'))['remote'], isEmpty);
        await rpc('usb.refresh');
        expect((await rpc('usb.status'))['local']['devices'], isNotEmpty);
      }
      await host.call('incoming.set', {'account_capabilities': previousTools});
      for (final end in [host, viewer]) {
        await end.event('session.closed', signedUsbSession);
        await expectLater(
          workbenchRpc(end, usbSid)('usb.status'),
          throwsA(isA<RpcFailure>()),
        );
      }

      final desk = await workbench();
      final hv = workbenchRpc(host, desk), vv = workbenchRpc(viewer, desk);
      await exerciseTerminal(hv, vv, viewer.event);
      final savedTab = await seedTerminal(vv);
      var disconnectedWithOpenWindow = false;
      await exerciseSeamless(
        hv,
        vv,
        temp,
        disconnect: () async {
          await closeWorkbench(desk);
          disconnectedWithOpenWindow = true;
        },
      );
      if (!disconnectedWithOpenWindow) await closeWorkbench(desk);
      final oneOff = await host.call('assist.create', {
        'scopes': ['view', 'input', 'terminal', 'seamless'],
      });
      final temporary = await viewer.call('assist.redeem', {
        'code': oneOff['code'],
      });
      final guestDesk = await workbench(
        code: temporary['grant']['grant_id'] as String,
      );
      await checkTerminalResume(
        workbenchRpc(viewer, guestDesk),
        savedTab,
        retained: false,
      );
      await closeWorkbench(guestDesk);
      final resumed = await workbench();
      await checkTerminalResume(
        workbenchRpc(viewer, resumed),
        savedTab,
        retained: true,
      );
      await closeWorkbench(resumed);

      final reverse = {
        'peer_id': vi['device_id'],
        'scopes': ['view', 'input'],
      };
      // The first caller has kept incoming access off throughout the session.
      // The same signed-in device rejects the opposite direction before approval.
      final denied = await host.call('connect', reverse);
      expect(denied['role'], 'viewer');
      await host.event('session.closed', (p) => p['sid'] == denied['sid']);
      expect(d.invite, isNull);
      expect(d.ready, false);

      // Both original processes and WSS connections remain alive. Reverse the
      // invitation; same-account access uses local policy and can be stopped at any time.
      await d.setAllowIncoming(true);
      await host.call('incoming.set', {'enabled': false});
      final back = await host.call('connect', reverse);
      expect(back['sid'], isNot(sid));
      await waitFor(
        () => d.sid == back['sid'] && d.ready && d.isSessionHost,
        '同一账号直接反向连接',
      );
      expect(find.byKey(const Key('pair-submit')), findsNothing);
      final returnReady = await host.event(
        'session.ready',
        (p) => p['sid'] == back['sid'],
      );
      expect(returnReady['role'], 'viewer');
      final returned = await host.event(
        'media.preview',
        (p) => p['sid'] == back['sid'],
      );
      expect(returned['mime'], 'image/jpeg');
      await host.call('input.key', {
        'sid': back['sid'],
        'generation': 1,
        'usage': 5,
        'down': true,
      });
      await viewer.event(
        'input.state',
        (p) => p['sid'] == back['sid'] && p['state']['keys'].contains(5),
      );
      await host.call('input.state', {
        'sid': back['sid'],
        'generation': 1,
        'keys': [],
        'buttons': [],
      });
      await viewer.event(
        'input.state',
        (p) => p['sid'] == back['sid'] && p['state']['keys'].isEmpty,
      );
      await d.setAllowIncoming(false);
      await host.event('session.closed', (p) => p['sid'] == back['sid']);
      await waitFor(() => !d.ready && d.sid == null, '关闭本机被控并退出入站会话');
      final guest = await node('guest');
      final outsider = await guest.call('login', {
        'server': 'https://127.0.0.1:$port/v1',
        'email': 'seed@example.test',
        'password': guestPassword,
        'name': 'Support Mac',
      });
      await d.setAllowIncoming(true);
      await d.refresh();
      expect(
        d.devices.map((e) => e['device_id']),
        isNot(contains(outsider['device_id'])),
      );
      await expectLater(
        guest.call('connect', {
          'peer_id': vi['device_id'],
          'scopes': ['view'],
        }),
        throwsA(isA<RpcFailure>()),
      );
      final shared = await d.call('assist.create', {
        'scopes': ['view', 'file.read', 'file.write'],
      });
      final redeemed = await guest.call('assist.redeem', {
        'code': shared['code'],
      });
      final assisted = await guest.call('connect', {
        'peer_id': vi['device_id'],
        'grant_id': redeemed['grant']['grant_id'],
        'scopes': ['view', 'file.read', 'file.write'],
      });
      await waitFor(
        () =>
            d.invite?['sid'] == assisted['sid'] &&
            find.byKey(const Key('pair-submit')).evaluate().isNotEmpty,
        '外账号来访等待批准',
      );
      expect(d.ready, false);
      expect(
        find.textContaining(outsider['public_key'] as String),
        findsNothing,
      );
      expect(
        find.textContaining(outsider['device_id'] as String),
        findsNothing,
      );
      for (final scope in ['file.read', 'file.write']) {
        await tester.tap(find.text(scopeNames[scope]!));
        await tester.pump();
      }
      await tester.tap(find.byKey(const Key('pair-submit')));
      await waitFor(() => d.ready && d.sid == assisted['sid'], '批准外账号协助');
      await guest.event('media.preview', (p) => p['sid'] == assisted['sid']);
      expect(find.byKey(const Key('incoming-panel')), findsOneWidget);
      final activeSid = assisted['sid'];
      Future<Obj> guestCommand(String method, Obj args) =>
          guest.call(method, {'sid': activeSid, 'generation': 1, ...args});
      final incomingTools = find
          .byKey(const Key('incoming-tools'))
          .hitTestable();
      await waitFor(() => incomingTools.evaluate().isNotEmpty, '来访工具可点击');
      await tester.tap(incomingTools);
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开传输中心'));
      await waitFor(
        () =>
            find.text('传输中心').evaluate().isNotEmpty &&
            find.byKey(const Key('transfer-connect')).evaluate().isNotEmpty,
        '来访中打开传输中心',
      );
      final offeredFile = await guestCommand('file.send', {'path': file.path});
      await waitFor(() => find.text('接受').evaluate().isNotEmpty, '被控工作台展示入站文件');
      await tester.tap(find.text('接受'));
      await waitFor(
        () => d.transfers[offeredFile['file_id']]?['state'] == '已完成',
        '被控主窗口接受并校验文件',
      );
      final savedPath = d.transfers[offeredFile['file_id']]!['path'] as String;
      expect(
        sha256.convert(await File(savedPath).readAsBytes()).toString(),
        digest,
      );
      expect(find.byKey(const Key('incoming-disconnect')), findsOneWidget);
      await d.setSessionGrant('file', false);
      expect(d.canSend('file'), false);
      await expectLater(d.sendFile(file.path), throwsA(isA<RpcFailure>()));
      await d.setSessionGrant('file', true);
      await d.sendFile(file.path);
      final backOffer = await guest.event(
        'file.offered',
        (e) => e['sid'] == activeSid,
      );
      await guestCommand('file.accept', {'file_id': backOffer['file_id']});
      final backSaved = await guest.event(
        'file.received',
        (e) => e['file_id'] == backOffer['file_id'],
      );
      expect(
        sha256.convert(await File(backSaved['path']).readAsBytes()).toString(),
        digest,
      );
      await waitFor(
        () => d.transfers[backOffer['file_id']]?['state'] == '已完成',
        '来访中从本机回传文件',
      );
      expect(find.text('历史记录'), findsOneWidget);
      await d.setAllowIncoming(false);
      await guest.event('session.closed', (p) => p['sid'] == assisted['sid']);
      await waitFor(() => d.sid == null, '外账号退出');
      expect(d.identity!['device_id'], vi['device_id']);
      final directory = await host.call('devices.list');
      final ids = (directory['devices'] as List).map(
        (item) => item['device_id'],
      );
      expect(
        ids,
        unorderedEquals([
          vi['device_id'],
          hi['device_id'],
          limitedId['device_id'],
        ]),
      );
      expect((await host.call('incoming.get'))['enabled'], false);
      await tester.pumpWidget(const SizedBox.shrink());
      await d.logout();
      d.dispose();
      final restarted = await node('desk');
      final afterRestart = await login(restarted, 'Flutter Viewer');
      expect(afterRestart['device_id'], vi['device_id']);
      expect(afterRestart['public_key'], vi['public_key']);
      expect(afterRestart['incoming_enabled'], false);
      final paired = await restarted.call('pairings.list');
      expect(
        paired['pairings'],
        contains(
          predicate(
            (entry) =>
                entry is Map &&
                entry['device_id'] == hi['device_id'] &&
                entry['public_key'] == hi['public_key'],
          ),
        ),
      );
      // ignore: avoid_print
      print(
        'Flutter real stack: ${stats['path']['badge']} ${stats['path']['local_type']}/${stats['path']['remote_type']}, first=${stats['video']['first_frame_ms']} ms, frames=${stats['video']['frames']}, fps=${stats['video']['fps']}, audio=${stats['audio']['packets']}, sha256=$digest',
      );
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
