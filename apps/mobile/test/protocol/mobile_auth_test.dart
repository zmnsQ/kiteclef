import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';

typedef Reply = (int, Json?);
const email = 'person@example.test', password = 'ephemeral-password';
final account = newId();
final session = {
  'access_token': 'a' * 43,
  'refresh_token': 'r' * 43,
  'token_type': 'Bearer',
  'expires_in': 900,
  'account_id': account,
};
final rotated = {
  ...session,
  'access_token': 'b' * 43,
  'refresh_token': 's' * 43,
};
Json error(String code) => {'code': code, 'request_id': newId()};
Matcher failed(int status) =>
    throwsA(isA<ProtocolException>().having((e) => e.status, 'status', status));

Future<MobileClient> fixture(
  FutureOr<Reply> Function(HttpRequest, Json) reply,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((r) async {
    final raw = await utf8.decoder.bind(r).join();
    final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Json;
    try {
      final (status, result) = await reply(r, body);
      r.response.statusCode = status;
      if (result != null) {
        r.response.headers.contentType = ContentType.json;
        r.response.write(jsonEncode(result));
      }
    } finally {
      await r.response.close();
    }
  });
  addTearDown(() => server.close(force: true));
  final c = MobileClient(Uri.parse('http://127.0.0.1:${server.port}'));
  addTearDown(c.close);
  return c;
}

void main() {
  const instance = {
    'version': 'v1',
    'registration_mode': 'open',
    'stun_urls': <String>[],
    'relay_regions': <Json>[],
  };

  test(
    'instance accepts legacy and additive metadata at the HTTP boundary',
    () async {
      final current = {
        ...instance,
        'max_invite_ttl_seconds': 300,
        'future_feature': {'enabled': true},
        'relay_regions': [
          {'id': 'r1', 'region': 'west', 'healthy': true, 'future_load': 0.7},
        ],
      };
      final responses = [instance, current].iterator;
      final c = await fixture((_, _) {
        responses.moveNext();
        return (200, responses.current);
      });
      expect(await c.instance(), instance);
      expect(await c.instance(), current);
    },
  );

  test(
    'instance still validates known fields, required properties and referenced types',
    () async {
      final invalid = [
        {...instance}..remove('registration_mode'),
        {...instance, 'registration_email_verification': 1},
        {...instance, 'max_invite_ttl_seconds': '300'},
        {...instance, 'max_invite_ttl_seconds': 301},
        {
          ...instance,
          'relay_regions': [
            {'id': 'r1', 'region': 'west', 'healthy': 1},
          ],
        },
      ];
      final c = await fixture(
        (_, _) => (200, {...invalid.removeAt(0), 'future': true}),
      );
      while (invalid.isNotEmpty) {
        await expectLater(c.instance(), throwsFormatException);
      }
    },
  );

  test('other success responses still reject unknown fields', () async {
    final c = await fixture((_, _) => (200, {...session, 'future': true}));
    await expectLater(c.login(email, password), throwsFormatException);
  });

  test(
    'strict legacy login retries unknown new fields only on INVALID_MESSAGE',
    () async {
      final bodies = <Json>[];
      final c = await fixture((req, body) {
        bodies.add(body);
        if (body.containsKey('device_name')) {
          return (400, error('INVALID_MESSAGE'));
        }
        return (200, session);
      });
      final trust = 't' * 43;
      final result = await c.login(
        email,
        password,
        deviceName: 'My phone',
        trustToken: trust,
      );
      expect(result['account_id'], account);
      expect(bodies, [
        {
          'email': email,
          'password': password,
          'device_name': 'My phone',
          'trust_token': trust,
        },
        {'email': email, 'password': password},
      ]);
    },
  );

  for (final status in [401, 403]) {
    test('login rejection $status sends the password exactly once', () async {
      var calls = 0;
      final c = await fixture((_, _) {
        calls++;
        return (status, error(status == 401 ? 'UNAUTHENTICATED' : 'FORBIDDEN'));
      });
      await expectLater(
        c.login(email, password, deviceName: 'Phone'),
        failed(status),
      );
      expect(calls, 1);
      expect(c.tokens, isNull);
    });
  }

  test(
    'login cooldown accepts both structured seconds and legacy milliseconds',
    () async {
      final replies = [
        {...error('RATE_LIMITED'), 'retry_after': 17},
        {...error('RATE_LIMITED'), 'retry_after_ms': 1550},
      ];
      int calls = 0;
      final c = await fixture((_, _) => (429, replies[calls++]));
      for (final expected in [17000, 1550]) {
        await expectLater(
          c.login(email, password, deviceName: 'My phone'),
          throwsA(
            isA<ProtocolException>().having(
              (e) => e.retryAfterMs,
              'milliseconds',
              expected,
            ),
          ),
        );
      }
      expect(calls, 2);
      expect(c.tokens, isNull);
    },
  );

  test(
    'verify preserves leading zero and separates trust from rotating credentials',
    () async {
      final challenge = newId(), trust = 't' * 43;
      final bodies = <Json>[];
      final c = await fixture((req, body) {
        bodies.add(body);
        if (req.uri.path.endsWith('/email-code')) {
          return (202, {'expires_in': 600, 'retry_after': 60});
        }
        return (200, {...session, 'trust_token': trust});
      });
      final changes = <Json?>[];
      c.onTokensChanged = changes.add;
      expect(
        await c.resendLoginCode(challenge),
        containsPair('retry_after', 60),
      );
      expect(c.tokens, isNull);
      final verified = await c.verifyLogin(
        challenge,
        '001234',
        rememberDevice: true,
        deviceName: 'Phone',
      );
      expect(verified['trust_token'], trust);
      expect(changes.single!.containsKey('trust_token'), false);
      expect(c.tokens!.containsKey('trust_token'), false);
      expect(bodies, [
        {'challenge_id': challenge},
        {
          'challenge_id': challenge,
          'email_code': '001234',
          'remember_device': true,
          'device_name': 'Phone',
        },
      ]);
    },
  );

  test(
    'offline restore preserves the saved refresh token for reconnect',
    () async {
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      final c = MobileClient(Uri.parse('http://127.0.0.1:$port'));
      addTearDown(c.close);
      c.restoreTokens({
        'account_id': account,
        'refresh_token': session['refresh_token'],
      });
      await expectLater(c.ensureFreshTokens(), throwsA(isA<SocketException>()));
      expect(c.tokens!['refresh_token'], session['refresh_token']);
      final recovered = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      addTearDown(() => recovered.close(force: true));
      recovered.listen((r) async {
        expect(r.uri.path, '/v1/auth/refresh');
        final received = jsonDecode(await utf8.decoder.bind(r).join());
        expect(received, {'refresh_token': session['refresh_token']});
        r.response.headers.contentType = ContentType.json;
        r.response.write(jsonEncode(rotated));
        await r.response.close();
      });
      await c.ensureFreshTokens();
      expect(c.tokens!['refresh_token'], rotated['refresh_token']);
    },
  );

  test(
    'protected response arriving after logout cannot restore account data',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final c = await fixture((r, _) async {
        if (r.uri.path.endsWith('/logout')) return (204, null);
        entered.complete();
        await release.future;
        return (200, {'devices': []});
      });
      c.restoreTokens({
        ...session,
        'expires_at_ms': DateTime.now()
            .add(const Duration(minutes: 4))
            .millisecondsSinceEpoch,
      });
      final listing = c.trustedDevices();
      await entered.future;
      await c.logout();
      final denied = expectLater(
        listing,
        throwsA(
          isA<ProtocolException>().having(
            (e) => e.code,
            'error',
            'UNAUTHENTICATED',
          ),
        ),
      );
      release.complete();
      await denied;
      expect(c.tokens, isNull);
    },
  );

  test(
    'refresh-only restoration keeps its secret on 503, retries once across callers',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      int calls = 0;
      final c = await fixture((r, body) async {
        if (r.uri.path.endsWith('/refresh')) {
          expect(body, {'refresh_token': session['refresh_token']});
          if (++calls == 1) return (503, error('UNAVAILABLE'));
          entered.complete();
          await release.future;
          return (200, rotated);
        }
        expect(
          r.headers.value(HttpHeaders.authorizationHeader),
          'Bearer ${rotated['access_token']}',
        );
        return (200, {'devices': []});
      });
      final changes = <Json?>[];
      c.onTokensChanged = changes.add;
      c.restoreTokens({'refresh_token': session['refresh_token']});
      await expectLater(c.ensureFreshTokens(), failed(503));
      expect(c.tokens!['refresh_token'], session['refresh_token']);
      final resumed = c.ensureFreshTokens();
      await entered.future;
      final shared = Future.wait<void>([
        resumed,
        c.ensureFreshTokens(),
        c.listDevices().then((_) {}),
      ]);
      release.complete();
      await shared;
      await c.ensureFreshTokens();
      expect(calls, 2);
      expect(changes.single!['refresh_token'], rotated['refresh_token']);
    },
  );

  test(
    'late concurrent 401 shares rotation and preserves each mutation idempotency key',
    () async {
      final firstRequests = Completer<void>(), firstRetried = Completer<void>();
      final keys = <String>[], retry = <String>[];
      int rotations = 0;
      final c = await fixture((r, body) async {
        if (r.uri.path.endsWith('/refresh')) {
          rotations++;
          expect(body['refresh_token'], session['refresh_token']);
          return (200, rotated);
        }
        final key = r.headers.value('Idempotency-Key')!;
        if (r.headers.value(HttpHeaders.authorizationHeader) ==
            'Bearer ${session['access_token']}') {
          keys.add(key);
          if (keys.length == 1) {
            await firstRequests.future;
          } else {
            firstRequests.complete();
            await firstRetried.future;
          }
          return (401, error('UNAUTHENTICATED'));
        }
        retry.add(key);
        if (!firstRetried.isCompleted) firstRetried.complete();
        return (
          202,
          {
            'wake_id': newId(),
            'target_device_id': account,
            'state': 'queued',
            'expires_at': wireTime(
              DateTime.now().add(const Duration(seconds: 30)),
            ),
          },
        );
      });
      c.restoreTokens({
        ...session,
        'expires_at_ms': DateTime.now()
            .add(const Duration(minutes: 4))
            .millisecondsSinceEpoch,
      });
      await Future.wait([c.wakeDevice(account), c.wakeDevice(account)]);
      expect(rotations, 1);
      expect(keys.toSet(), hasLength(2));
      expect(retry, unorderedEquals(keys));
    },
  );

  test(
    'refresh 401 clears once and every waiting operation receives revocation',
    () async {
      int requests = 0;
      final c = await fixture((_, _) {
        requests++;
        return (401, error('UNAUTHENTICATED'));
      });
      final changes = <Json?>[];
      c.onTokensChanged = changes.add;
      c.restoreTokens({
        'refresh_token': session['refresh_token'],
        'account_id': account,
      });
      await Future.wait([
        expectLater(c.listDevices(), failed(401)),
        expectLater(c.ensureFreshTokens(), failed(401)),
      ]);
      expect(requests, 1);
      expect(changes, [null]);
      expect(c.tokens, isNull);
    },
  );

  test(
    'second bearer-only denial drops the current session after one retry',
    () async {
      int attempts = 0, refreshes = 0;
      final c = await fixture((r, _) {
        if (r.uri.path.endsWith('/refresh')) {
          refreshes++;
          return (200, rotated);
        }
        attempts++;
        return (401, error('UNAUTHENTICATED'));
      });
      c.restoreTokens({
        ...session,
        'expires_at_ms': DateTime.now()
            .add(const Duration(minutes: 4))
            .millisecondsSinceEpoch,
      });
      final changes = <Json?>[];
      c.onTokensChanged = changes.add;
      await expectLater(c.trustedDevices(), failed(401));
      expect(refreshes, 1);
      expect(attempts, 2);
      expect(changes.map((snapshot) => snapshot?['access_token']), [
        rotated['access_token'],
        null,
      ]);
      expect(c.tokens, isNull);
    },
  );

  test(
    'protected operation still denied after a successful rotation propagates 401',
    () async {
      final paths = <String>[];
      final c = await fixture((r, _) {
        paths.add(r.uri.path);
        if (r.uri.path.endsWith('/refresh')) return (200, rotated);
        return (401, error('UNAUTHENTICATED'));
      });
      c.restoreTokens({
        ...session,
        'expires_at_ms': DateTime.now()
            .add(const Duration(minutes: 4))
            .millisecondsSinceEpoch,
      });
      await expectLater(
        c.changePassword('wrong password', 'next-password'),
        failed(401),
      );
      expect(paths, [
        '/v1/auth/password',
        '/v1/auth/refresh',
        '/v1/auth/password',
      ]);
      expect(c.tokens!['refresh_token'], rotated['refresh_token']);
    },
  );

  test(
    'logout joins in-flight rotation and revokes the new token before clearing',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final revoked = <Json>[];
      final c = await fixture((r, body) async {
        if (r.uri.path.endsWith('/refresh')) {
          entered.complete();
          await release.future;
          return (200, rotated);
        }
        revoked.add(body);
        return (204, null);
      });
      final snapshots = <Json?>[];
      c.onTokensChanged = snapshots.add;
      c.restoreTokens({'refresh_token': session['refresh_token']});
      final refreshing = c.ensureFreshTokens();
      await entered.future;
      final signingOut = c.logout(forgetDevice: true);
      final denied = expectLater(
        c.trustedDevices(),
        throwsA(isA<ProtocolException>()),
      );
      release.complete();
      await Future.wait([refreshing, signingOut, denied]);
      expect(revoked, [
        {'refresh_token': rotated['refresh_token'], 'forget_device': true},
      ]);
      expect(snapshots.map((s) => s?['refresh_token']), [
        rotated['refresh_token'],
        null,
      ]);
      expect(c.tokens, isNull);
    },
  );
}
