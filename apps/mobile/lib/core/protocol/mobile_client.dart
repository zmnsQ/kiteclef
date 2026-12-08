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
  MobileClient(
    Uri server, {
    SecurityContext? tlsContext,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       server = _normalize(server),
       _http = HttpClient(context: tlsContext)
         ..connectionTimeout = const Duration(seconds: 12);
  final DateTime Function() _now;
  final Uri server;
  final HttpClient _http;
  final _connections = <SignalConnection>{};
  Json? _tokens;
  Future<Json>? _refreshing;
  Future<void>? _loggingOut;
  int _sessionVersion = 0;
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
    if (_tokens != null || _closed) {
      throw StateError('Client is already in use');
    }
    final body = Json.of(saved)
      ..remove('expires_at_ms')
      ..remove('trust_token');
    if (body['access_token'] == null) {
      validateShape('Token', body['refresh_token']);
      if (body['account_id'] != null) validateShape('Uuid', body['account_id']);
      _tokens = {
        'refresh_token': body['refresh_token'],
        'account_id': ?body['account_id'],
        'expires_at_ms': 0,
      };
    } else {
      validateShape('Tokens', body);
      _tokens = {...body, 'expires_at_ms': saved['expires_at_ms'] as int? ?? 0};
    }
    _sessionVersion++;
  }

  Json _install(Json response) {
    if (accountId != null && accountId != response['account_id']) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    final stored = Json.of(response)..remove('trust_token');
    _tokens = {
      ...stored,
      'expires_at_ms':
          _now().millisecondsSinceEpoch +
          (response['expires_in'] as int) * 1000,
    };
    onTokensChanged?.call(tokens);
    return {..._tokens!, 'trust_token': ?response['trust_token']};
  }

  void _clearSession() {
    _sessionVersion++;
    if (_tokens == null) return;
    _tokens = null;
    trustedPeers.clear();
    for (final socket in _connections.toList()) {
      unawaited(socket.close().then<void>((_) {}, onError: (Object _) {}));
    }
    onTokensChanged?.call(null);
  }

  bool _isCurrentSession(int version) =>
      !_closed && _loggingOut == null && _sessionVersion == version;

  Future<void> ensureFreshTokens() async {
    if (_closed || _loggingOut != null || _tokens == null) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    final pending = _refreshing;
    if (pending != null) {
      await pending;
    } else if (_tokens!['access_token'] == null ||
        (_tokens!['expires_at_ms'] as int) <=
            _now().millisecondsSinceEpoch + 15000) {
      await refresh();
    }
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
    final key = idem ? idempotencyKey ?? newId() : null;
    final version = _sessionVersion;
    if (auth) await ensureFreshTokens();
    if (auth && !_isCurrentSession(version)) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    final bearer = auth ? (_tokens?['access_token'] as String?) : null;
    if (auth && bearer == null) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    Future<Json> send(String? access) async {
      final result = await _exchange(
        verb,
        uri,
        body,
        access,
        key,
        operation,
        status,
        output,
      );
      if (auth && !_isCurrentSession(version)) {
        throw const ProtocolException('UNAUTHENTICATED');
      }
      return result;
    }

    try {
      return await send(bearer);
    } on ProtocolException catch (e) {
      if (!auth || e.status != 401 || !_isCurrentSession(version)) {
        rethrow;
      }
      // Late replies from requests using the previous access token share the
      // rotation that already succeeded. Preserve the same idempotency key.
      if (_tokens?['access_token'] == bearer) await refresh();
      final fresh = _tokens?['access_token'] as String?;
      if (fresh == null || !_isCurrentSession(version)) {
        rethrow;
      }
      try {
        return await send(fresh);
      } on ProtocolException catch (retry) {
        // These four operations also authenticate a password or a device-key
        // proof, so their 401 alone cannot establish account-session revocation.
        const withIndependentProof = {
          'changePassword',
          'registerDevice',
          'rotateKey',
          'issueSocketTicket',
        };
        if (retry.status == 401 &&
            !withIndependentProof.contains(operation) &&
            _isCurrentSession(version) &&
            _tokens?['access_token'] == fresh) {
          _clearSession();
        }
        rethrow;
      }
    }
  }

  Future<Json> _exchange(
    String verb,
    Uri uri,
    Json? body,
    String? bearer,
    String? key,
    String operation,
    int status,
    String output,
  ) async {
    final request = await _http
        .openUrl(verb, uri)
        .timeout(const Duration(seconds: 12));
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (bearer != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
    }
    if (key != null) request.headers.set('Idempotency-Key', key);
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
      final code = response.statusCode;
      final alternate = restAlternativeResponses[operation]?[code];
      final success =
          code == status || (code >= 200 && code < 300 && alternate != null);
      Json data;
      try {
        data = bytes.isEmpty ? {} : decodeWire(utf8.decode(bytes));
      } on FormatException {
        if (success) rethrow;
        data = {};
      }
      if (!success) {
        if (data.isNotEmpty) {
          final loginRateLimit =
              code == 429 &&
              (operation == 'login' || operation == 'resendLoginCode') &&
              data.containsKey('retry_after');
          validateShape(loginRateLimit ? 'LoginCodeRateLimit' : 'Error', data);
        }
        throw ProtocolException(
          data['code'] as String? ??
              (code == 401 ? 'UNAUTHENTICATED' : 'UNAVAILABLE'),
          status: code,
          requestId: data['request_id'] as String?,
          retryAfterMs: (data['retry_after'] as int?) != null
              ? (data['retry_after'] as int) * 1000
              : data['retry_after_ms'] as int?,
        );
      }
      final shape = alternate ?? output;
      // Earlier control instances acknowledged registration with only the new ID.
      if (operation == 'registerAccount' &&
          data.length == 1 &&
          data.containsKey('account_id')) {
        validateShape('Uuid', data['account_id']);
      } else if (operation == 'instance' && shape == 'Instance') {
        validateInstanceResponse(data);
      } else if (shape.isNotEmpty) {
        validateShape(shape, data);
      }
      return data;
    } on TimeoutException {
      request.abort();
      rethrow;
    }
  }

  Future<Json> instance() => _call('instance');
  Future<Json> issueRegistrationEmailCode(String email, {String? inviteCode}) =>
      _call(
        'issueRegistrationEmailCode',
        body: {
          'email': email,
          if (inviteCode?.isNotEmpty == true) 'invite_code': inviteCode,
        },
      );

  Future<Json> registerAccount(
    String email,
    String password, {
    String? inviteCode,
    String? emailCode,
  }) async {
    final version = _sessionVersion;
    if (_loggingOut != null) throw const ProtocolException('UNAUTHENTICATED');
    final created = await _call(
      'registerAccount',
      body: {
        'email': email,
        'password': password,
        'email_code': ?emailCode,
        if (inviteCode?.isNotEmpty == true) 'invite_code': inviteCode,
      },
    );
    if (!created.containsKey('access_token')) return created;
    return _acceptLogin(created, version);
  }

  Json _acceptLogin(Json result, int version) {
    if (!_isCurrentSession(version)) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    if (result['mfa_required'] == true) return result;
    final installed = _install(result);
    _sessionVersion++;
    return installed;
  }

  Future<Json> login(
    String email,
    String password, {
    String? trustToken,
    String? deviceName,
  }) async {
    final version = _sessionVersion;
    if (_loggingOut != null) throw const ProtocolException('UNAUTHENTICATED');
    final credentials = {'email': email, 'password': password};
    final body = {
      ...credentials,
      'trust_token': ?trustToken,
      'device_name': ?deviceName,
    };
    Json result;
    try {
      result = await _call('login', body: body);
    } on ProtocolException catch (e) {
      // Older instances reject unknown credential fields before checking the
      // password. A challenge or authentication denial must never be retried.
      if (body.length == credentials.length ||
          e.code != 'INVALID_MESSAGE' ||
          (e.status != 400 && e.status != 422)) {
        rethrow;
      }
      result = await _call('login', body: credentials);
    }
    return _acceptLogin(result, version);
  }

  Future<Json> resendLoginCode(String challengeId) =>
      _call('resendLoginCode', body: {'challenge_id': challengeId});

  Future<Json> verifyLogin(
    String challengeId,
    String code, {
    required bool rememberDevice,
    String? deviceName,
  }) async {
    final version = _sessionVersion;
    if (_loggingOut != null) throw const ProtocolException('UNAUTHENTICATED');
    final response = await _call(
      'verifyLoginCode',
      body: {
        'challenge_id': challengeId,
        'email_code': code,
        'remember_device': rememberDevice,
        'device_name': ?deviceName,
      },
    );
    return _acceptLogin(response, version);
  }

  Future<List<Json>> trustedDevices() async =>
      List<Json>.from((await _call('listTrustedDevices'))['devices'] as List);
  Future<void> removeTrustedDevice(String id) async {
    await _call('removeTrustedDevice', id: id);
  }

  Future<Json> refresh() {
    if (_closed || _loggingOut != null || _tokens == null) {
      return Future.error(const ProtocolException('UNAUTHENTICATED'));
    }
    return _refreshing ??= _rotateTokens().whenComplete(
      () => _refreshing = null,
    );
  }

  Future<Json> _rotateTokens() async {
    final version = _sessionVersion;
    try {
      final result = await _call(
        'refresh',
        body: {'refresh_token': _tokens!['refresh_token']},
      );
      if (_closed || _sessionVersion != version) {
        throw const ProtocolException('UNAUTHENTICATED');
      }
      if (accountId != null && accountId != result['account_id']) {
        _clearSession();
        throw const ProtocolException('UNAUTHENTICATED');
      }
      return _install(result);
    } on ProtocolException catch (error) {
      // Transport failures and temporary service errors leave the saved
      // credential available for a later foreground retry.
      if (!_closed && version == _sessionVersion && error.status == 401) {
        _clearSession();
      }
      rethrow;
    }
  }

  Future<void> logout({bool forgetDevice = false}) => _loggingOut ??= _logout(
    forgetDevice,
  ).whenComplete(() => _loggingOut = null);

  Future<void> _logout(bool forgetDevice) async {
    try {
      // Revoke the newest family credential if a rotation was already underway.
      final rotation = _refreshing;
      if (rotation != null) {
        try {
          await rotation;
        } catch (_) {
          if (_tokens == null) return;
        }
      }
      final token = _tokens?['refresh_token'];
      if (token != null) {
        await _call(
          'logout',
          body: {'refresh_token': token, 'forget_device': forgetDevice},
        );
      }
    } finally {
      _clearSession();
    }
  }

  Future<Json> changePassword(String oldPassword, String newPassword) async {
    final result = await _call(
      'changePassword',
      body: {'old_password': oldPassword, 'new_password': newPassword},
    );
    _clearSession();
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
  Future<Json> issueSocketTicket(
    DeviceIdentity identity, {
    String? legacyAndroidName,
  }) async {
    Future<Json> issue(String? upgrade) async {
      final c = await createChallenge(identity.id, 'socket');
      final metadata = <String, dynamic>{
        if (upgrade != null) 'legacy_android_name': upgrade,
      };
      return _call(
        'issueSocketTicket',
        id: identity.id,
        body: {
          'challenge_id': c['challenge_id'],
          ...metadata,
          'proof': await identity.prove({
            'challenge': c,
            'public_key': identity.publicKey,
            ...metadata,
          }),
        },
      );
    }

    try {
      return await issue(legacyAndroidName);
    } on ProtocolException catch (e) {
      // Older servers reject the optional field before checking the proof.
      // Retry the original ticket request, with a fresh challenge, only then.
      if (legacyAndroidName == null || e.code != 'INVALID_MESSAGE') rethrow;
      return issue(null);
    }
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
    String? legacyAndroidName,
  }) async {
    final version = _sessionVersion;
    final ticket = await issueSocketTicket(
      identity,
      legacyAndroidName: legacyAndroidName,
    );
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
    if (!_isCurrentSession(version)) {
      await socket.close();
      throw const ProtocolException('UNAUTHENTICATED');
    }
    if (socket.protocol != 'rd.v1') {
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
