import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'contract.g.dart';
import 'identity.dart';
import 'wire.dart';

export 'identity.dart';
export 'channel.dart';
export 'wire.dart' show Json, ProtocolException, validDeviceId, wireTime, newId;
part 'signal_connection.dart';

class MobileClient {
  MobileClient(Uri server, {SecurityContext? tlsContext})
    : server = _normalize(server),
      _http = HttpClient(context: tlsContext)
        ..connectionTimeout = const Duration(seconds: 12);
  final Uri server;
  final HttpClient _http;
  final _connections = <SignalConnection>{};
  Json? _tokens;
  Future<Json>? _refreshing;
  bool _closed = false;

  /// Persist by server + signed-in account, alongside the device credential.
  void Function(Json? tokens)? onTokensChanged;
  Json? get tokens => _tokens == null ? null : Json.of(_tokens!);
  String? get accountId => _tokens?['account_id'] as String?;

  /// First-use keys are pinned from the authenticated instance directory.
  /// Restore these pins from account- and instance-scoped secure storage.
  final Map<String, Json> trustedPeers = {};
  final _confirming = <String, Future<Json>>{};
  void Function()? onPinsChanged;

  static Uri _normalize(Uri uri) {
    final local =
        uri.host == 'localhost' ||
        (InternetAddress.tryParse(uri.host)?.isLoopback ?? false);
    if ((uri.scheme != 'https' && !(uri.scheme == 'http' && local)) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException(
        'Use HTTPS, or HTTP on loopback for local development.',
      );
    }
    final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (parts.isNotEmpty && parts.last == 'v1') parts.removeLast();
    return uri.replace(pathSegments: [...parts, 'v1', '']);
  }

  void restoreTokens(Json saved) {
    final body = Json.of(saved)..remove('expires_at_ms');
    validateShape('Tokens', body);
    _tokens = {...body, 'expires_at_ms': saved['expires_at_ms'] as int? ?? 0};
  }

  Json _install(Json response) {
    _tokens = {
      ...response,
      'expires_at_ms':
          DateTime.now().millisecondsSinceEpoch +
          (response['expires_in'] as int) * 1000,
    };
    onTokensChanged?.call(tokens);
    return Json.of(_tokens!);
  }

  Future<Json> _call(
    String operation, {
    String? id,
    Json? body,
    Map<String, String>? query,
    String? idempotencyKey,
  }) async {
    if (_closed) throw const ProtocolException('UNAVAILABLE');
    final (verb, template, input, output, status, auth, idem) =
        restOperations[operation]!;
    if (input.isNotEmpty) validateShape(input, body);
    if (id != null && !validDeviceId(id)) {
      throw const FormatException('Invalid resource ID');
    }
    final path = id == null
        ? template
        : template.replaceFirst(RegExp(r'\{[^}]+\}'), id);
    final uri = server
        .resolve(path.substring(1))
        .replace(queryParameters: query);
    String? bearer;
    if (auth) {
      if (_tokens == null) throw const ProtocolException('UNAUTHENTICATED');
      if ((_tokens!['expires_at_ms'] as int) <=
          DateTime.now().millisecondsSinceEpoch + 15000) {
        await refresh();
      }
      bearer = _tokens!['access_token'] as String;
    }
    final request = await _http
        .openUrl(verb, uri)
        .timeout(const Duration(seconds: 12));
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (bearer != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
    }
    if (idem) request.headers.set('Idempotency-Key', idempotencyKey ?? newId());
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(body)));
    }
    try {
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        if (bytes.length + chunk.length > 4 * 1024 * 1024) {
          throw const FormatException('Response too large');
        }
        bytes.addAll(chunk);
      }
      final data = bytes.isEmpty
          ? <String, dynamic>{}
          : decodeWire(utf8.decode(bytes));
      if (response.statusCode != status) {
        if (data['code'] != null) validateShape('Error', data);
        throw ProtocolException(
          data['code'] as String? ?? 'UNAVAILABLE',
          status: response.statusCode,
          requestId: data['request_id'] as String?,
          retryAfterMs: data['retry_after_ms'] as int?,
        );
      }
      if (output.isNotEmpty) validateShape(output, data);
      return data;
    } on TimeoutException {
      request.abort();
      rethrow;
    }
  }

  Future<Json> instance() => _call('instance');
  Future<Json> registerAccount(
    String email,
    String password, {
    String? inviteCode,
  }) => _call(
    'registerAccount',
    body: {
      'email': email,
      'password': password,
      if (inviteCode?.isNotEmpty == true) 'invite_code': inviteCode,
    },
  );
  Future<Json> login(String email, String password) async {
    final result = await _call(
      'login',
      body: {'email': email, 'password': password},
    );
    if (accountId != null && accountId != result['account_id']) {
      throw StateError('Use a separate MobileClient for another account');
    }
    return _install(result);
  }

  Future<Json> refresh() =>
      _refreshing ??= _rotateTokens().whenComplete(() => _refreshing = null);
  Future<Json> _rotateTokens() async {
    final refreshToken = _tokens?['refresh_token'];
    if (refreshToken == null) throw const ProtocolException('UNAUTHENTICATED');
    try {
      return _install(
        await _call('refresh', body: {'refresh_token': refreshToken}),
      );
    } catch (_) {
      // A lost response may have consumed the refresh token. Never replay it.
      _tokens = null;
      onTokensChanged?.call(null);
      rethrow;
    }
  }

  Future<Json> changePassword(String oldPassword, String newPassword) async {
    final result = await _call(
      'changePassword',
      body: {'old_password': oldPassword, 'new_password': newPassword},
    );
    _tokens = null;
    onTokensChanged?.call(null);
    for (final socket in _connections.toList()) {
      await socket.close();
    }
    return result;
  }

  Future<Json> getDevice(String id) => _call('getDevice', id: id);
  Future<Json> devicesPage({String? cursor, int limit = 100}) =>
      _call('listDevices', query: {'cursor': ?cursor, 'limit': '$limit'});
  Future<List<Json>> listDevices() async {
    final devices = <Json>[];
    String? cursor;
    do {
      final page = await devicesPage(cursor: cursor);
      devices.addAll((page['devices'] as List).cast<Json>());
      final next = page['next_cursor'] as String?;
      if (next != null && cursor != null && next.compareTo(cursor) <= 0) {
        throw const FormatException('Invalid device cursor');
      }
      cursor = next;
    } while (cursor != null);
    return devices;
  }

  Future<Json> createChallenge(String id, String purpose) async {
    final challenge = await _call(
      'createChallenge',
      body: {'device_id': id, 'purpose': purpose},
    );
    if (challenge['device_id'] != id ||
        challenge['purpose'] != purpose ||
        challenge['account_id'] != accountId ||
        !DateTime.parse(challenge['expires_at']).isAfter(DateTime.now())) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    return challenge;
  }

  Future<Json> registerDevice(
    DeviceIdentity identity, {
    required String name,
    required String platform,
  }) async {
    final c = await createChallenge(identity.id, 'register');
    final proof = await identity.prove({
      'challenge': c,
      'public_key': identity.publicKey,
    });
    return _call(
      'registerDevice',
      body: {
        'device_id': identity.id,
        'display_name': name,
        'platform': platform,
        'public_key': identity.publicKey,
        'challenge_id': c['challenge_id'],
        'proof': proof,
      },
    );
  }

  void _checkOwn(Json device, DeviceIdentity identity) {
    if (device['device_id'] != identity.id ||
        device['account_id'] != accountId ||
        device['revoked'] != false ||
        device['public_key'] != identity.publicKey ||
        device['key_version'] != identity.keyVersion) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
  }

  Future<Json> ensureDevice(
    DeviceIdentity identity, {
    required String name,
    required String platform,
  }) async {
    Json device;
    try {
      device = await getDevice(identity.id);
    } on ProtocolException catch (e) {
      if (e.code != 'NOT_FOUND') rethrow;
      try {
        device = await registerDevice(identity, name: name, platform: platform);
      } on ProtocolException catch (collision) {
        if (collision.code != 'CONFLICT') rethrow;
        device = await getDevice(identity.id);
      }
    }
    _checkOwn(device, identity);
    return device;
  }

  /// Persist both keys before attempting rotation. After a lost HTTP response
  /// getDevice() identifies which key the control plane committed.
  Future<Json> rotateKey(
    DeviceIdentity oldKey,
    DeviceIdentity replacement,
  ) async {
    if (oldKey.id != replacement.id ||
        replacement.keyVersion != oldKey.keyVersion + 1) {
      throw const FormatException('Invalid replacement key');
    }
    final c = await createChallenge(oldKey.id, 'rotate');
    final b = {
      'challenge': c,
      'public_key': oldKey.publicKey,
      'new_public_key': replacement.publicKey,
    };
    return _call(
      'rotateKey',
      id: oldKey.id,
      body: {
        'challenge_id': c['challenge_id'],
        'new_public_key': replacement.publicKey,
        'old_proof': await oldKey.prove(b),
        'new_proof': await replacement.prove(b),
      },
    );
  }

  Future<Json> revokeKey(String id) => _call('revokeKey', id: id);
  Future<Json> issueSocketTicket(DeviceIdentity identity) async {
    final c = await createChallenge(identity.id, 'socket');
    return _call(
      'issueSocketTicket',
      id: identity.id,
      body: {
        'challenge_id': c['challenge_id'],
        'proof': await identity.prove({
          'challenge': c,
          'public_key': identity.publicKey,
        }),
      },
    );
  }

  Future<Json> getAcl(String id) => _call('getAcl', id: id);
  Future<Json> replaceAcl(String id, int revision, List<Json> entries) => _call(
    'replaceAcl',
    id: id,
    body: {'expected_revision': revision, 'entries': entries},
  );
  Future<Json> issueAccessCode(
    String id, {
    List<String> scopes = const ['view', 'audio', 'input'],
  }) => _call('issueAccessCode', id: id, body: {'scopes': scopes});
  Future<Json> redeemAccessCode(
    String code,
    String viewerDeviceId, {
    String? hostDeviceId,
  }) => _call(
    'redeemAccessCode',
    body: {
      'code': code,
      'viewer_device_id': viewerDeviceId,
      'host_device_id': ?hostDeviceId,
    },
  );
  Future<Json> wakeDevice(String id) => _call('wakeDevice', id: id);
  Future<Json> getWake(String id) => _call('getWake', id: id);
  Future<Json> getConfig() => _call('getConfig');
  Future<Json> replaceConfig(int revision, Json preferences) => _call(
    'replaceConfig',
    body: {'expected_revision': revision, 'preferences': preferences},
  );
  Future<Json> listAudit({int limit = 100, String? cursor}) =>
      _call('listAudit', query: {'limit': '$limit', 'cursor': ?cursor});
  Future<Json> metricsSummary() => _call('metricsSummary');
  Future<Json> reportPath(
    String sid,
    String deviceId,
    int generation,
    String path,
  ) => _call(
    'reportPath',
    id: sid,
    body: {'device_id': deviceId, 'generation': generation, 'path': path},
  );
  Future<Json> _pinPeer(String id) {
    return _confirming[id] ??= _lookupPin(id).whenComplete(() {
      _confirming.remove(id);
    });
  }

  Future<Json> _lookupPin(String id) async {
    final device = await getDevice(id);
    if (device['revoked'] != false || device['device_id'] != id) {
      throw const ProtocolException('FORBIDDEN');
    }
    final pin = {
      'device_id': id,
      'key_version': device['key_version'],
      'public_key': device['public_key'],
    };
    final old = trustedPeers[id];
    if (old != null) {
      if (canonicalJson(old) != canonicalJson(pin)) {
        throw const ProtocolException('UNAUTHENTICATED');
      }
    } else {
      trustedPeers[id] = Json.unmodifiable(pin);
      onPinsChanged?.call();
    }
    return Json.unmodifiable(pin);
  }

  Future<SignalConnection> openSignals(
    DeviceIdentity identity, {
    String? region,
  }) async {
    final ticket = await issueSocketTicket(identity);
    final url = server
        .resolve('signal')
        .replace(
          scheme: server.scheme == 'https' ? 'wss' : 'ws',
          queryParameters: region == null ? null : {'region': region},
        );
    final socket = await WebSocket.connect(
      url.toString(),
      protocols: ['rd.v1'],
      headers: {HttpHeaders.authorizationHeader: 'Bearer ${ticket['ticket']}'},
      customClient: _http,
    ).timeout(const Duration(seconds: 15));
    if (_closed || socket.protocol != 'rd.v1') {
      await socket.close();
      throw const ProtocolException('VERSION_UNSUPPORTED');
    }
    final connection = SignalConnection._(this, identity, socket);
    _connections.add(connection);
    return connection;
  }

  void close() {
    _closed = true;
    for (final connection in _connections.toList()) {
      unawaited(connection.close());
    }
    _http.close(force: true);
  }
}
