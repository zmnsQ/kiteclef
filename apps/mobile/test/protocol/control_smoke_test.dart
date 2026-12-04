import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';

/// Uses a new, loopback-only, in-memory Go instance for every test run.
Future<(Uri, SecurityContext)> launchControl({
  Completer<String>? deliveredCode,
  bool loginVerification = false,
}) async {
  final temp = await Directory.systemTemp.createTemp('mobile-control-smoke-');
  addTearDown(() => temp.delete(recursive: true));
  final binary = '${temp.path}/control';
  final build = await Process.run('go', [
    'build',
    '-o',
    binary,
    './cmd/control',
  ], workingDirectory: '../../services/control');
  expect(build.exitCode, 0, reason: build.stderr.toString());
  final issued = await Process.run('go', [
    'run',
    '../client/tool/local_ca.go',
    temp.path,
  ]);
  expect(issued.exitCode, 0, reason: issued.stderr.toString());
  final trust = SecurityContext()
    ..setTrustedCertificates('${temp.path}/ca.pem');
  final reservation = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = reservation.port;
  await reservation.close();
  final service = await Process.start(
    binary,
    [],
    includeParentEnvironment: false,
    environment: {
      'CONTROL_ADDR': '127.0.0.1:$port',
      'TLS_KEY': '${temp.path}/server.key',
      'TLS_CERT': '${temp.path}/server.pem',
      'REGISTRATION_MODE': 'open',
      if (deliveredCode != null) ...await localMailbox(temp, deliveredCode),
      if (deliveredCode != null)
        (loginVerification
                ? 'RD_LOGIN_EMAIL_2FA'
                : 'RD_REGISTRATION_EMAIL_VERIFICATION'):
            'true',
      'TURN_URLS': 'turn:127.0.0.1:3478',
      'TURN_SECRET': 'ephemeral-control-smoke-ticket-key',
    },
  );
  final log = StringBuffer();
  service.stderr.transform(utf8.decoder).listen(log.write);
  service.stdout.drain<void>();
  addTearDown(() async {
    service.kill();
    await service.exitCode.timeout(const Duration(seconds: 8));
  });
  final uri = Uri.parse('https://127.0.0.1:$port');
  final probe = HttpClient(context: trust)
    ..connectionTimeout = const Duration(milliseconds: 300);
  try {
    for (var i = 0; i < 80; i++) {
      try {
        final response = await (await probe.getUrl(
          uri.resolve('/healthz'),
        )).close();
        await response.drain<void>();
        if (response.statusCode == 204) return (uri, trust);
      } on SocketException {
        /* Service is still binding its socket. */
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('Go control did not start: $log');
  } finally {
    probe.close(force: true);
  }
}

/// A TLS mailbox confined to loopback. It only accepts the synthetic recipient.
Future<Map<String, String>> localMailbox(
  Directory temp,
  Completer<String> code,
) async {
  final tls = SecurityContext()
    ..useCertificateChain('${temp.path}/server.pem')
    ..usePrivateKey('${temp.path}/server.key');
  final server = await SecureServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
    tls,
  );
  addTearDown(server.close);
  server.listen((socket) async {
    socket.write('220 localhost test mailbox\r\n');
    final lines = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final message = <String>[];
    bool data = false;
    await for (final line in lines) {
      if (data) {
        if (line != '.') {
          message.add(line);
          continue;
        }
        final digits = message
            .skipWhile((line) => line.isNotEmpty)
            .where((line) => RegExp(r'^[0-9]{6}$').hasMatch(line))
            .single;
        if (!code.isCompleted) code.complete(digits);
        data = false;
        socket.write('250 queued\r\n');
      } else if (line.startsWith('EHLO ')) {
        socket.write('250-localhost\r\n250 AUTH PLAIN\r\n');
      } else if (line.startsWith('AUTH PLAIN ')) {
        socket.write('235 OK\r\n');
      } else if (line.startsWith('MAIL FROM:') ||
          line.toLowerCase() == 'rcpt to:<android@example.test>') {
        socket.write('250 OK\r\n');
      } else if (line == 'DATA') {
        data = true;
        socket.write('354 continue\r\n');
      } else if (line == 'QUIT') {
        socket.write('221 bye\r\n');
        await socket.close();
        return;
      } else {
        socket.write('550 rejected\r\n');
      }
    }
  });
  return {
    'RD_SMTP_HOST': '127.0.0.1',
    'RD_SMTP_PORT': '${server.port}',
    'RD_SMTP_USERNAME': 'sender@example.test',
    'RD_SMTP_PASSWORD': 'local-fixture',
    'RD_SMTP_CA_FILE': '${temp.path}/ca.pem',
  };
}

void main() {
  test(
    'mobile wire sends optional invite and six-character code only when supplied',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <(String, String, Json)>[];
      server.listen((req) async {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
        received.add((req.method, req.uri.path, body));
        final sending = req.uri.path.endsWith('email-code');
        req.response.statusCode = sending ? 202 : 201;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(
            sending
                ? {'expires_in': 600, 'retry_after': 60}
                : {'account_id': newId()},
          ),
        );
        await req.response.close();
      });
      final client = MobileClient(
        Uri.parse('http://127.0.0.1:${server.port}/v1'),
      );
      addTearDown(client.close);
      const email = 'local@example.test',
          password = 'temporary-fixture-password';
      expect(
        (await client.issueRegistrationEmailCode(
          email,
          inviteCode: 'inv',
        ))['retry_after'],
        60,
      );
      await client.issueRegistrationEmailCode(email);
      await client.registerAccount(
        email,
        password,
        inviteCode: 'inv',
        emailCode: '000492',
      );
      await client.registerAccount(email, password);
      expect(received.map((r) => r.$1), everyElement('POST'));
      expect(received.map((r) => r.$2), [
        '/v1/auth/register/email-code',
        '/v1/auth/register/email-code',
        '/v1/auth/register',
        '/v1/auth/register',
      ]);
      expect(received.map((r) => r.$3), [
        {'email': email, 'invite_code': 'inv'},
        {'email': email},
        {
          'email': email,
          'password': password,
          'invite_code': 'inv',
          'email_code': '000492',
        },
        {'email': email, 'password': password},
      ]);
    },
  );
  test(
    'local Go server verifies a code delivered to a loopback TLS mailbox',
    () async {
      final delivered = Completer<String>();
      final (uri, trust) = await launchControl(deliveredCode: delivered);
      final client = MobileClient(uri, tlsContext: trust);
      addTearDown(client.close);
      const email = 'android@example.test',
          password = 'local-only-android-password';
      expect(
        (await client.instance())['registration_email_verification'],
        true,
      );
      final accepted = await client.issueRegistrationEmailCode(email);
      expect(accepted, {'expires_in': 600, 'retry_after': 60});
      await expectLater(
        client.issueRegistrationEmailCode(email),
        throwsA(
          isA<ProtocolException>().having(
            (e) => e.code,
            'code',
            'RATE_LIMITED',
          ),
        ),
      );
      final code = await delivered.future.timeout(const Duration(seconds: 4));
      final wrong = code == '000000' ? '000001' : '000000';
      await expectLater(
        client.registerAccount(email, password, emailCode: wrong),
        throwsA(
          isA<ProtocolException>().having((e) => e.code, 'code', 'FORBIDDEN'),
        ),
      );
      expect(
        (await client.registerAccount(
          email,
          password,
          emailCode: code,
        ))['account_id'],
        isNotNull,
      );
      expect((await client.login(email, password))['account_id'], isNotNull);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  for (final explicitRemoval in [true, false]) {
    final revokeMethod = explicitRemoval ? 'device list' : 'forget on logout';
    test(
      'real Go login challenge, trusted handset, rotation and revocation via $revokeMethod',
      () async {
        final delivered = Completer<String>();
        final (uri, trust) = await launchControl(
          deliveredCode: delivered,
          loginVerification: true,
        );
        MobileClient client() {
          final c = MobileClient(uri, tlsContext: trust);
          addTearDown(c.close);
          return c;
        }

        final phone = client(), observer = client();
        const email = 'android@example.test',
            password = 'local-login-fixture-password';
        final created = await observer.registerAccount(email, password);
        expect(observer.accountId, created['account_id']);
        expect(await observer.listDevices(), isEmpty);
        final pending = await phone.login(
          email,
          password,
          deviceName: 'My handset',
        );
        expect(pending['mfa_required'], true);
        expect(pending['masked_email'], isNot(email));
        expect(phone.tokens, isNull);
        final id = pending['challenge_id'] as String;
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        final repeated = await phone.login(
          email,
          password,
          deviceName: 'My handset',
        );
        expect(repeated['challenge_id'], id);
        expect(repeated['expires_in'], lessThan(600));
        expect(repeated['retry_after'], inInclusiveRange(0, 59));
        await expectLater(
          phone.resendLoginCode(id),
          throwsA(
            isA<ProtocolException>()
                .having((e) => e.status, 'status', 429)
                .having(
                  (e) => e.retryAfterMs,
                  'retry in milliseconds',
                  inInclusiveRange(1000, 60000),
                ),
          ),
        );
        final code = await delivered.future.timeout(const Duration(seconds: 5));
        await expectLater(
          phone.verifyLogin(
            id,
            code == '000000' ? '000001' : '000000',
            rememberDevice: true,
          ),
          throwsA(
            isA<ProtocolException>().having((e) => e.status, 'status', 401),
          ),
        );
        final verified = await phone.verifyLogin(
          id,
          code,
          rememberDevice: true,
          deviceName: 'My handset',
        );
        final trustToken = verified['trust_token'] as String;
        expect(phone.tokens, isNot(contains('trust_token')));
        expect(
          (await phone.trustedDevices()).single,
          containsPair('current', true),
        );
        await phone.logout();
        final trusted = await phone.login(
          email,
          password,
          trustToken: trustToken,
          deviceName: 'My handset',
        );
        final restored = client()
          ..restoreTokens({'refresh_token': trusted['refresh_token']});
        await Future.wait([
          restored.ensureFreshTokens(),
          restored.ensureFreshTokens(),
          restored.listDevices(),
        ]);
        final fresh = restored.tokens!;
        expect(fresh['refresh_token'], isNot(trusted['refresh_token']));
        final trustedRow = (await restored.trustedDevices()).single;
        expect(trustedRow, containsPair('name', 'My handset'));
        expect(trustedRow, containsPair('current', true));
        expect(
          (await observer.trustedDevices()).single,
          containsPair('current', false),
        );
        if (explicitRemoval) {
          await observer.removeTrustedDevice(trustedRow['id'] as String);
          expect(await restored.trustedDevices(), isEmpty);
        }
        await restored.logout(forgetDevice: !explicitRemoval);
        expect(await observer.trustedDevices(), isEmpty);
        final signedOut = client()
          ..restoreTokens({'refresh_token': fresh['refresh_token']});
        await expectLater(
          signedOut.ensureFreshTokens(),
          throwsA(
            isA<ProtocolException>().having(
              (e) => e.status,
              'revoked refresh',
              401,
            ),
          ),
        );
        expect(signedOut.tokens, isNull);
        // The existing mail cooldown can apply immediately after forgetting a handset.
        try {
          expect(
            (await signedOut.login(
              email,
              password,
              trustToken: trustToken,
            ))['mfa_required'],
            true,
          );
        } on ProtocolException catch (e) {
          expect(e.status, 429);
          expect(e.retryAfterMs, greaterThan(0));
        }
        expect(signedOut.tokens, isNull);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  test(
    'real Go control: registration, REST operations and 17 signaling types across accounts',
    () async {
      final (uri, trust) = await launchControl();
      final host = MobileClient(uri, tlsContext: trust),
          viewer = MobileClient(uri, tlsContext: trust);
      addTearDown(host.close);
      addTearDown(viewer.close);
      const pass = 'Only-ephemeral-smoke-account';
      final instance = await host.instance();
      expect(instance['registration_mode'], 'open');
      expect(instance['registration_email_verification'] ?? false, isFalse);
      await expectLater(
        host.issueRegistrationEmailCode('host@example.test'),
        throwsA(
          isA<ProtocolException>().having((e) => e.code, 'code', 'FORBIDDEN'),
        ),
      );
      for (final (client, email) in [
        (host, 'host@example.test'),
        (viewer, 'viewer@example.test'),
      ]) {
        final created = await client.registerAccount(email, pass);
        final tokens = await client.login(email, pass);
        expect(tokens['account_id'], created['account_id']);
        final results = await Future.wait([client.refresh(), client.refresh()]);
        expect(results.first['refresh_token'], results.last['refresh_token']);
        expect(results.first['refresh_token'], isNot(tokens['refresh_token']));
      }
      final h = await DeviceIdentity.generate(),
          v = await DeviceIdentity.generate(),
          asleep = await DeviceIdentity.generate();
      await host.ensureDevice(h, name: 'iPhone', platform: 'ios');
      await host.registerDevice(
        asleep,
        name: 'Offline fixture',
        platform: 'android',
      );
      await viewer.ensureDevice(v, name: 'Android', platform: 'android');
      expect(
        (await host.ensureDevice(
          h,
          name: 'iPhone',
          platform: 'ios',
        ))['key_version'],
        1,
      );
      expect((await viewer.listDevices()).map((d) => d['device_id']), [v.id]);
      final hs = await host.openSignals(h), vs = await viewer.openSignals(v);
      addTearDown(hs.close);
      addTearDown(vs.close);
      final signalTypes = <String>{};
      final errors = <Object>[];
      void record(Json frame) {
        signalTypes.add(frame['type']);
      }

      final hsSub = hs.frames.listen(record, onError: errors.add);
      final vsSub = vs.frames.listen(record, onError: errors.add);
      addTearDown(hsSub.cancel);
      addTearDown(vsSub.cancel);
      Future<Json> next(SignalConnection socket, String type) => socket.frames
          .firstWhere((f) => f['type'] == type)
          .timeout(const Duration(seconds: 5));
      expect((await host.getDevice(h.id))['presence'], 'online');
      final online = await host.wakeDevice(h.id);
      expect((await host.getWake(online['wake_id']))['state'], 'online');
      hs.wakeTargets = [asleep.id];
      await hs.heartbeat();
      final dispatch = next(hs, 'wol.dispatch');
      final wake = await host.wakeDevice(asleep.id);
      expect((await dispatch)['payload']['wake_id'], wake['wake_id']);
      await hs.wakeResult(
        wake['wake_id'],
        sent: false,
        errorCode: 'CAPABILITY_UNAVAILABLE',
      );
      expect((await host.getWake(wake['wake_id']))['state'], 'failed');

      final config = await host.getConfig();
      expect(
        (await host.replaceConfig(config['revision'], {
          'target_fps': '60',
        }))['revision'],
        1,
      );
      await expectLater(
        host.replaceConfig(0, {'target_fps': '30'}),
        throwsA(
          isA<ProtocolException>().having((e) => e.code, 'code', 'CONFLICT'),
        ),
      );
      final code = (await host.issueAccessCode(h.id))['code'] as String;
      expect(code, matches(r'^[0-9]{8}$'));
      final grant = await viewer.redeemAccessCode(code, v.id);
      expect(grant['host_device_id'], h.id);
      await expectLater(
        viewer.redeemAccessCode(code, v.id),
        throwsA(isA<ProtocolException>()),
      );
      expect(
        (await viewer.listDevices()).map((d) => d['device_id']),
        contains(h.id),
      );
      final inviteAtHost = next(hs, 'session.invite');
      final invite = await vs.invite(h.id, grantId: grant['grant_id']);
      final sid = invite['sid'] as String;
      final incoming = await inviteAtHost;
      expect(incoming, invite);
      await expectLater(
        hs.accept(incoming, scopes: ['view', 'file.write']),
        throwsA(isA<ProtocolException>()),
      );
      final acceptAtViewer = next(vs, 'session.accept');
      final accepted = await hs.accept(incoming, scopes: ['view', 'input']);
      expect(await acceptAtViewer, accepted);
      final fixture = jsonDecode(
        File('../../protocol/v1/vectors.json').readAsStringSync(),
      );
      final offerData = Json.of(fixture['signaling'][2]['payload'])
        ..['accept_hash'] = await frameHash(accepted);
      final offerAtHost = next(hs, 'rtc.offer');
      final offer = await vs.sendSigned('rtc.offer', h.id, sid, offerData);
      expect(await offerAtHost, offer);
      final answerData = Json.of(fixture['signaling'][3]['payload'])
        ..['offer_hash'] = await frameHash(offer);
      final answerAtViewer = next(vs, 'rtc.answer');
      final answer = await hs.sendSigned('rtc.answer', v.id, sid, answerData);
      expect(await answerAtViewer, answer);
      final candidateAtHost = next(hs, 'ice.candidate');
      await vs.sendSigned('ice.candidate', h.id, sid, {
        'mid': 'v',
        'ufrag': 'testview',
        'candidate':
            'candidate:fixture 1 udp 2130706431 127.0.0.1 45900 typ host',
      });
      expect((await candidateAtHost)['from'], v.id);
      final endAtHost = next(hs, 'ice.end');
      await vs.sendSigned('ice.end', h.id, sid, {
        'mid': 'v',
        'ufrag': 'testview',
      });
      await endAtHost;
      final requestAtViewer = next(vs, 'rtc.restart_request');
      await hs.sendSigned('rtc.restart_request', v.id, sid, {
        'reason': 'interface_changed',
      });
      await requestAtViewer;
      // This fixture exercises control-plane path reporting; it does not carry media.
      expect((await viewer.reportPath(sid, v.id, 1, 'LAN'))['recorded'], true);
      expect((await viewer.metricsSummary())['p2p_sessions'], 1);
      final ticket = await vs.requestRelay(sid, reason: 'test_force');
      expect(ticket['payload']['urls'], ['turn:127.0.0.1:3478']);
      final closed = next(hs, 'session.close');
      await vs.closeSession(sid, h.id);
      await closed;
      await expectLater(
        vs.requestRelay(sid),
        throwsA(isA<ProtocolException>()),
      );

      final acl = await host.getAcl(h.id);
      await host.replaceAcl(h.id, acl['revision'], [
        {
          'viewer_device_id': v.id,
          'scopes': ['view'],
        },
      ]);
      // A visible device and an existing ACL cannot replace fresh cross-account consent.
      await expectLater(
        vs.invite(h.id, scopes: ['view']),
        throwsA(
          isA<ProtocolException>().having((e) => e.code, 'code', 'FORBIDDEN'),
        ),
      );
      final nextCode = await host.issueAccessCode(h.id, scopes: ['view']);
      final nextGrant = await viewer.redeemAccessCode(nextCode['code'], v.id);
      final newInvite = next(hs, 'session.invite');
      await vs.invite(h.id, scopes: ['view'], grantId: nextGrant['grant_id']);
      final rejected = next(vs, 'session.reject');
      await hs.reject(await newInvite);
      expect((await rejected)['payload']['reason'], 'declined');
      expect((await host.listAudit())['items'], isNotEmpty);

      final prev = viewer.trustedPeers[h.id]!;
      viewer.trustedPeers[h.id] = {...prev, 'key_version': 2};
      await expectLater(
        vs.invite(h.id, scopes: ['view']),
        throwsA(
          isA<ProtocolException>().having(
            (e) => e.code,
            'code',
            'UNAUTHENTICATED',
          ),
        ),
      );
      viewer.trustedPeers[h.id] = prev;
      final replacement = await DeviceIdentity.generate(
        id: asleep.id,
        keyVersion: 2,
      );
      expect(
        (await host.rotateKey(asleep, replacement))['public_key'],
        replacement.publicKey,
      );
      expect(await host.revokeKey(asleep.id), isEmpty);
      expect((await host.getDevice(asleep.id))['revoked'], true);
      // Presence arrives on another socket in the same account.
      final secondary = await DeviceIdentity.generate();
      await host.registerDevice(
        secondary,
        name: 'Presence fixture',
        platform: 'android',
      );
      final presence = next(hs, 'presence');
      final secondSocket = await host.openSignals(secondary);
      expect((await presence)['payload']['device_id'], secondary.id);
      await secondSocket.close();
      expect(
        (await viewer.changePassword(
          pass,
          'Changed-ephemeral-password',
        ))['changed'],
        true,
      );
      expect(viewer.tokens, isNull);
      expect(errors, isEmpty);
      signalTypes.addAll(['heartbeat', 'wol.result', 'relay.request']);
      expect(signalTypes, hasLength(17));
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'Android viewer and desktop host preserve explicit terminal and seamless grants over real Go HTTPS/WSS',
    () async {
      final (uri, trust) = await launchControl();
      final host = MobileClient(uri, tlsContext: trust);
      final viewer = MobileClient(uri, tlsContext: trust);
      addTearDown(host.close);
      addTearDown(viewer.close);
      final h = await DeviceIdentity.generate();
      final v = await DeviceIdentity.generate();
      for (final (client, identity, role, platform) in [
        (host, h, 'host', 'macos'),
        (viewer, v, 'viewer', 'android'),
      ]) {
        final email = '$role@scopes.example.test';
        const password = 'Ephemeral-scope-test-account';
        await client.registerAccount(email, password);
        await client.login(email, password);
        await client.registerDevice(identity, name: role, platform: platform);
      }
      expect(host.accountId, isNot(viewer.accountId));
      final viewerSignals = await viewer.openSignals(v);
      addTearDown(viewerSignals.close);

      // The mobile accept API rejects an expanded grant before writing to the
      // socket. Use an independently signed host peer to test Go's own denial.
      final ticket = await host.issueSocketTicket(h);
      final http = HttpClient(context: trust);
      addTearDown(() => http.close(force: true));
      final hostSocket = await WebSocket.connect(
        host.server.resolve('signal').replace(scheme: 'wss').toString(),
        protocols: ['rd.v1'],
        headers: {
          HttpHeaders.authorizationHeader: 'Bearer ${ticket['ticket']}',
        },
        customClient: http,
      );
      addTearDown(hostSocket.close);
      expect(hostSocket.protocol, 'rd.v1');
      final hostFrames = hostSocket
          .cast<String>()
          .map((raw) => jsonDecode(raw) as Json)
          .asBroadcastStream();
      Future<Json> matching(Stream<Json> source, bool Function(Json) match) =>
          source.firstWhere(match).timeout(const Duration(seconds: 5));

      const standard = ['view', 'audio', 'input'];
      const terminal = ['view', 'terminal'];
      const seamless = ['view', 'seamless'];
      const both = ['view', 'terminal', 'seamless'];
      for (final scopes in [standard, terminal, seamless, both]) {
        final issued = scopes == standard
            ? await host.issueAccessCode(h.id)
            : await host.issueAccessCode(h.id, scopes: scopes);
        expect(issued['code'], matches(r'^[0-9]{8}$'));
        final grant = await viewer.redeemAccessCode(issued['code'], v.id);
        expect(grant['host_device_id'], h.id);
        expect(grant['viewer_device_id'], v.id);
        expect(grant['scopes'], scopes);
        final grantId = grant['grant_id'] as String;
        final absent = [
          'terminal',
          'seamless',
        ].where((s) => !scopes.contains(s));
        for (final scope in absent) {
          await expectLater(
            viewerSignals.invite(
              h.id,
              scopes: ['view', scope],
              grantId: grantId,
            ),
            throwsA(
              isA<ProtocolException>()
                  .having((e) => e.code, 'code', 'FORBIDDEN')
                  .having((e) => e.requestId, 'Go WSS request ID', isNotNull),
            ),
          );
        }

        final [atHost, sent] = await Future.wait([
          matching(hostFrames, (f) => f['type'] == 'session.invite'),
          viewerSignals.invite(h.id, scopes: scopes, grantId: grantId),
        ]);
        expect(atHost, sent);
        expect(await verifySignedFrame(atHost, v.publicKey), isTrue);
        expect(atHost['payload']['scopes'], scopes);
        expect(atHost['payload']['grant_id'], grantId);
        final sid = atHost['sid'] as String;
        final inviteHash = await frameHash(atHost);
        Future<Json> accept(List<String> granted) async {
          final frame = await h.signFrame({
            'v': 1,
            'id': newId(),
            'type': 'session.accept',
            'from': h.id,
            'to': v.id,
            'sid': sid,
            'generation': 1,
            'key_version': h.keyVersion,
            'payload': {
              'mode': 'builtin.rtc',
              'invite_hash': inviteHash,
              'granted': granted,
              'expires_at': wireTime(
                DateTime.now().add(const Duration(minutes: 5)),
              ),
            },
          });
          final response = matching(
            hostFrames,
            (f) =>
                f['from'] == 'server' &&
                f['payload']['request_id'] == frame['id'],
          );
          hostSocket.add(jsonEncode(frame));
          return response;
        }

        for (final scope in absent) {
          final rejection = await accept([...scopes, scope]);
          expect(rejection['type'], 'error');
          expect(rejection['payload']['code'], 'FORBIDDEN');
        }

        // A host may also narrow a grant containing both new capabilities.
        final approved = scopes == both ? seamless : scopes;
        final [atViewer, ack] = await Future.wait([
          matching(
            viewerSignals.frames,
            (f) => f['sid'] == sid && f['type'] == 'session.accept',
          ),
          accept(approved),
        ]);
        expect(ack['type'], 'ack');
        expect(ack['payload']['request_id'], atViewer['id']);
        expect(await verifySignedFrame(atViewer, h.publicKey), isTrue);
        expect(atViewer['payload']['invite_hash'], inviteHash);
        expect(atViewer['payload']['granted'], approved);
        await Future.wait([
          matching(
            hostFrames,
            (f) => f['sid'] == sid && f['type'] == 'session.close',
          ),
          viewerSignals.closeSession(sid, h.id),
        ]);
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
