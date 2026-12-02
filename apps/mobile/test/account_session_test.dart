import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/shell/account.dart';

const userId = '970db89c-12a2-4a47-8848-726330756f81';
const challengeId = '170db89c-12a2-4a47-8848-726330756f81';

class _Signals extends Fake implements SignalConnection {
  final events = StreamController<Json>.broadcast();
  bool reachable = true;

  @override
  Future<Json> heartbeat() async {
    if (!reachable) throw const SocketException('disconnected');
    return {};
  }

  @override
  Stream<Json> get frames => events.stream;
  @override
  Future<void> close() => events.close();
}

class _Client extends MobileClient {
  _Client(super.server, {super.now});
  @override
  Future<Json> ensureDevice(
    DeviceIdentity identity, {
    required String name,
    required String platform,
  }) async => {};
  @override
  Future<SignalConnection> openSignals(
    DeviceIdentity identity, {
    String? region,
  }) async => _Signals();
}

class _Account extends Account {
  _Account(this.vault, {DateTime Function()? now})
    : super(clientFactory: (uri) => _Client(uri, now: now));
  final Map<String, String> vault;

  @override
  Future<void> remember(String key, String? value) async {
    if (value == null) {
      vault.remove(key);
    } else {
      vault[key] = value;
    }
  }

  @override
  Future<Json?> read(String key) async =>
      vault[key] == null ? null : jsonDecode(vault[key]!) as Json;

  Future<void> signIn(
    String endpoint, {
    String user = 'me@example.test',
    bool register = false,
  }) => login(
    endpoint: endpoint,
    user: user,
    deviceName: '测试手机',
    password: 'fixture-password',
    register: register,
  );
}

class _Control {
  late HttpServer server;
  int rotations = 0;
  bool offline = false, revoked = false, mfa = false;
  String? acceptedTrust;
  final calls = <(String, Json)>[];
  String get url => 'http://127.0.0.1:${server.port}/v1';
  Json tokens() => {
    'account_id': userId,
    'token_type': 'Bearer',
    'expires_in': 900,
    'access_token': 'A' * 40 + rotations.toString().padLeft(3, '0'),
    'refresh_token': 'R' * 40 + rotations.toString().padLeft(3, '0'),
  };

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final data = body.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(body) as Json;
      final path = req.uri.path;
      calls.add((path, data));
      int status = 200;
      Json? reply;
      switch (path) {
        case '/v1/auth/login':
          if (mfa &&
              (acceptedTrust == null || data['trust_token'] != acceptedTrust)) {
            status = 202;
            reply = {
              'mfa_required': true,
              'masked_email': 'm***@example.test',
              'challenge_id': challengeId,
              'expires_in': 600,
              'retry_after': 60,
            };
          } else {
            reply = tokens();
          }
        case '/v1/auth/register':
          status = 201;
          reply = tokens();
        case '/v1/auth/login/verify':
          if (data['remember_device'] == true) acceptedTrust = 'T' * 43;
          reply = {...tokens(), 'trust_token': ?acceptedTrust};
        case '/v1/auth/refresh':
          if (offline) {
            status = 503;
            reply = {'code': 'UNAVAILABLE', 'request_id': challengeId};
          } else if (revoked) {
            status = 401;
            reply = {'code': 'UNAUTHENTICATED', 'request_id': challengeId};
          } else {
            rotations++;
            reply = tokens();
          }
        case '/v1/devices':
          if (revoked) {
            status = 401;
            reply = {'code': 'UNAUTHENTICATED', 'request_id': challengeId};
          } else {
            reply = {'devices': []};
          }
        case '/v1/auth/logout':
          if (data['forget_device'] == true) acceptedTrust = null;
          status = 204;
        default:
          status = 404;
      }
      req.response.statusCode = status;
      if (reply != null) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(reply));
      }
      await req.response.close();
    });
  }
}

void main() {
  late _Control host;
  final vault = <String, String>{};

  setUp(() async {
    vault.clear();
    host = _Control();
    await host.start();
  });
  tearDown(() => host.server.close(force: true));

  test(
    'cold refresh-only record rotates and preserves device identity; foreground coalesces requests',
    () async {
      final first = _Account(vault);
      await first.signIn(host.url);
      expect(first.online, isTrue);
      final key = first.scoped('tokens'), device = first.identity!.id;
      final old = (await first.read(key))!;
      final persisted = Map.of(vault)
        ..[key] = jsonEncode({'refresh_token': old['refresh_token']});
      await first.logout();

      var now = DateTime.utc(2026, 12, 2);
      final reopened = _Account(persisted, now: () => now);
      await reopened.restore();
      expect(reopened.identity?.id, device);
      expect(reopened.online, isTrue);
      expect(host.rotations, 1);
      expect(
        (await reopened.read(key))!['refresh_token'],
        host.tokens()['refresh_token'],
      );
      await Future.wait([reopened.resume(), reopened.resume()]);
      expect(host.rotations, 1);
      final stale = reopened.socket! as _Signals;
      stale.reachable = false;
      await reopened.resume();
      expect(reopened.socket, isNot(same(stale)));
      expect(reopened.online, true);
      now = now.add(const Duration(seconds: 890));
      await Future.wait([reopened.resume(), reopened.resume()]);
      expect(host.rotations, 2);
      expect(
        (await reopened.read(key))!['refresh_token'],
        host.tokens()['refresh_token'],
      );
      // A live access token may be rejected before its recorded expiry.
      host.revoked = true;
      await Future.wait([reopened.resume(), reopened.resume()]);
      expect(reopened.api, isNull);
      expect(reopened.identity, isNull);
      expect(reopened.vault.containsKey(key), isFalse);
      expect(reopened.notice, contains('重新登录'));
    },
  );

  test(
    'offline cold start retains refresh; foreground reconnects after network returns',
    () async {
      final first = _Account(vault);
      await first.signIn(host.url);
      final key = first.scoped('tokens'), device = first.identity!.id;
      final persisted = Map.of(vault)
        ..[key] = jsonEncode({'refresh_token': host.tokens()['refresh_token']});
      await first.logout();
      host.offline = true;
      final reopened = _Account(persisted);
      await reopened.restore();
      expect(reopened.identity?.id, device);
      expect(reopened.online, isFalse);
      expect(persisted.containsKey(key), isTrue);
      host.offline = false;
      await Future.wait([reopened.resume(), reopened.resume()]);
      expect(reopened.online, isTrue);
      expect(host.rotations, 1);
      await reopened.logout();
    },
  );

  test(
    'server and email isolate trust; ordinary logout retains it and forget removes it',
    () async {
      host.mfa = true;
      final account = _Account(vault);
      await account.signIn(host.url);
      expect(account.identity, isNull);
      expect(vault, isEmpty);
      await account.verifyLoginCode('012345', rememberDevice: true);
      expect(account.identity, isNotNull);
      expect(
        host.calls
            .singleWhere((r) => r.$1.endsWith('/verify'))
            .$2['email_code'],
        '012345',
      );
      expect(
        (await account.read(
          account.scoped('tokens'),
        ))!.containsKey('trust_token'),
        isFalse,
      );
      await account.logout();
      expect(host.calls.last.$2['forget_device'], false);
      await account.signIn(host.url, user: 'other@example.test');
      expect(account.loginChallenge, isNotNull);
      expect(host.calls.last.$2.containsKey('trust_token'), isFalse);
      account.cancelLoginChallenge();
      final other = _Control()..mfa = true;
      await other.start();
      addTearDown(() => other.server.close(force: true));
      await account.signIn(other.url);
      expect(other.calls.last.$2.containsKey('trust_token'), isFalse);
      account.cancelLoginChallenge();
      final restored = _Account(vault);
      await restored.signIn('${host.url}/', user: 'ME@example.test');
      expect(restored.loginChallenge, isNull);
      expect(restored.online, isTrue);
      expect(
        host.calls.lastWhere((r) => r.$1.endsWith('/login')).$2['trust_token'],
        host.acceptedTrust,
      );
      await restored.logout(forgetDevice: true);
      expect(host.calls.last.$2['forget_device'], true);
      expect(vault.keys.where((k) => k.startsWith('mobile.trust.')), isEmpty);
    },
  );

  test(
    'registration credentials enter devices without a second password login',
    () async {
      host.mfa = true;
      final account = _Account(vault);
      await account.signIn(host.url, register: true);
      expect(account.online, isTrue);
      expect(host.calls.where((r) => r.$1.endsWith('/auth/login')), isEmpty);
      expect(
        (await account.read(
          account.scoped('tokens'),
        ))!.containsKey('refresh_token'),
        isTrue,
      );
      await account.logout();
    },
  );
}
