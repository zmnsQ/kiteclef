part of 'mobile_client.dart';

class SignalConnection {
  SignalConnection._(this._client, this.identity, this._socket) {
    _socket.listen(
      _receive,
      onError: (Object e) {
        _fail(e);
      },
      onDone: _ended,
    );
    _timer = Timer.periodic(const Duration(seconds: 15), (_) {
      _removeExpired();
      heartbeat().then<void>(
        (_) {},
        onError: (Object e) {
          if (!_closed) _fail(e);
        },
      );
    });
  }
  final MobileClient _client;
  final DeviceIdentity identity;
  final WebSocket _socket;
  final _events = StreamController<Json>.broadcast();
  final _sessions = <String, _Transcript>{};
  final _usedIds = <String, DateTime>{};
  final _pending = <String, Completer<Json>>{};
  final _expectedReplies = <String, String>{};
  final _requests = <String, Json>{};
  final _pins = <String, Json>{};
  Future<void> _inbound = Future.value(), _outbound = Future.value();
  int _queued = 0;
  bool _closed = false;
  late final Timer _timer;
  List<String> wakeTargets = const [];
  Stream<Json> get frames => _events.stream;
  bool get isOpen => !_closed;
  bool get accessRevoked => _socket.closeCode == WebSocketStatus.policyViolation;
  void _removeExpired() {
    final now = DateTime.now();
    _usedIds.removeWhere((_, end) => !end.isAfter(now));
    for (final sid in _sessions.keys.toList()) {
      if (!_sessions[sid]!.expires.isAfter(now)) {
        _sessions.remove(sid);
        _pins.remove(sid);
      }
    }
  }

  void _receive(dynamic data) {
    if (_closed) return;
    try {
      if (data is! String || data.length > 262144 || utf8.encode(data).length > 262144) {
        throw const FormatException('Invalid WebSocket frame');
      }
      final f = decodeWire(data);
      validateSignal(f);
      if (f['to'] != identity.id) throw const ProtocolException('FORBIDDEN');
      if (f['from'] == 'server') {
        final payload = f['payload'] as Json;
        final id = payload['request_id'];
        if (id != null) {
          final pending = _pending[id];
          if (pending == null) return;
          if (f['type'] == 'error') {
            pending.completeError(
              ProtocolException(
                payload['code'],
                requestId: id,
                retryAfterMs: payload['retry_after_ms'],
              ),
            );
          } else {
            if (f['type'] != _expectedReplies[id]) {
              throw const FormatException('Unexpected signal reply');
            }
            if (f['type'] == 'relay.ticket' &&
                (f['sid'] != _requests[id]!['sid'] ||
                    f['generation'] != _requests[id]!['generation'] ||
                    !DateTime.parse(payload['expires_at']).isAfter(DateTime.now()))) {
              throw const ProtocolException('STALE_GENERATION');
            }
            pending.complete(f);
          }
          _pending.remove(id);
        }
        _events.add(f);
      } else {
        if (++_queued > 128) throw const ProtocolException('RATE_LIMITED');
        _inbound = _inbound
            .then((_) async {
              if (_closed) return;
              try {
                await _receivePeer(f);
              } on ProtocolException catch (e) {
                if (!_closed) _events.addError(e);
              }
            })
            .catchError((Object e) {
              if (!_closed) _fail(e);
            })
            .whenComplete(() => _queued--);
      }
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _receivePeer(Json f) async {
    final sid = f['sid'] as String, sender = f['from'] as String;
    final key =
        _pins[sid] ?? (f['type'] == 'session.invite' ? await _client._pinPeer(sender) : null);
    if (_closed) return;
    if (key == null ||
        key['device_id'] != sender ||
        key['key_version'] != f['key_version'] ||
        !await verifySignedFrame(f, key['public_key'])) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
    if (_closed || _usedIds.containsKey(f['id'])) return;
    final next = await _advance(f);
    _usedIds[f['id']] = next.expires;
    _commit(sid, next, key);
    _events.add(f);
  }

  void _commit(String sid, _Transcript s, Json key) {
    if (s.closed) {
      _sessions.remove(sid);
      _pins.remove(sid);
    } else {
      _sessions[sid] = s;
      _pins[sid] = key;
    }
  }

  Future<_Transcript> _advance(Json f) async {
    final sid = f['sid'] as String;
    final s = _sessions[sid];
    if (f['type'] == 'session.invite') {
      if (s != null || _usedIds.containsKey(sid)) throw const ProtocolException('CONFLICT');
      final next = await _Transcript.invite(f);
      _usedIds[sid] = DateTime.now().add(const Duration(hours: 2));
      return next;
    }
    if (s == null) throw const ProtocolException('EXPIRED');
    return s.apply(f);
  }

  Future<Json> _request(Json frame, {String reply = 'ack'}) {
    if (_closed) throw const ProtocolException('UNAVAILABLE');
    validateSignal(frame);
    final data = jsonEncode(frame);
    if (utf8.encode(data).length > 262144) throw const FormatException('Frame too large');
    final id = frame['id'] as String;
    final pending = Completer<Json>();
    _pending[id] = pending;
    _expectedReplies[id] = reply;
    _requests[id] = frame;
    try {
      _socket.add(data);
    } catch (e) {
      pending.completeError(e);
    }
    return pending.future.timeout(const Duration(seconds: 12)).whenComplete(() {
      _pending.remove(id);
      _expectedReplies.remove(id);
      _requests.remove(id);
    });
  }

  Future<Json> _server(
    String type,
    Json payload, {
    String? sid,
    int? generation,
    String reply = 'ack',
  }) => _request({
    'v': 1,
    'id': newId(),
    'type': type,
    'from': identity.id,
    'to': 'server',
    'payload': payload,
    'sid': ?sid,
    'generation': ?generation,
  }, reply: reply);
  Future<Json> heartbeat() => _server('heartbeat', {'wake_targets': wakeTargets});
  Future<Json> wakeResult(String wakeId, {required bool sent, String? errorCode}) =>
      _server('wol.result', {
        'wake_id': wakeId,
        'state': sent ? 'sent' : 'failed',
        if (!sent && errorCode != null) 'error_code': errorCode,
      });
  Future<Json> requestRelay(String sid, {int generation = 1, String reason = 'direct_failed'}) =>
      _server(
        'relay.request',
        {'reason': reason},
        sid: sid,
        generation: generation,
        reply: 'relay.ticket',
      );

  /// Resolves with the signed frame once the control plane acknowledges it.
  Future<Json> sendSigned(
    String type,
    String peerId,
    String sid,
    Json payload, {
    int generation = 1,
  }) {
    final op = _outbound.then((_) => _send(type, peerId, sid, payload, generation));
    _outbound = op.then<void>((_) {}, onError: (Object _) {});
    return op;
  }

  Future<Json> _send(String type, String peerId, String sid, Json payload, int generation) async {
    if (_closed) throw const ProtocolException('UNAVAILABLE');
    if (peerId == identity.id || !validDeviceId(peerId)) throw const ProtocolException('FORBIDDEN');
    final pin = _pins[sid] ?? (type == 'session.invite' ? await _client._pinPeer(peerId) : null);
    if (pin == null || pin['device_id'] != peerId) throw const ProtocolException('FORBIDDEN');
    final frame = await identity.signFrame({
      'v': 1,
      'id': newId(),
      'from': identity.id,
      'to': peerId,
      'type': type,
      'sid': sid,
      'generation': generation,
      'key_version': identity.keyVersion,
      'payload': payload,
    });
    validateSignal(frame);
    final previous = _sessions[sid];
    final next = await _advance(frame);
    _commit(sid, next, pin);
    try {
      await _request(frame);
    } catch (e) {
      if (e is TimeoutException) {
        _fail(e);
      } else if (!_closed && (_sessions[sid] == next || next.closed)) {
        if (previous == null) {
          _sessions.remove(sid);
          _pins.remove(sid);
        } else {
          _commit(sid, previous, pin);
        }
      }
      rethrow;
    }
    return frame;
  }

  Future<Json> invite(
    String peerId, {
    List<String> scopes = const ['view', 'audio', 'input'],
    String? grantId,
    List<Json> formats = const [
      {
        'width': 1920,
        'height': 1080,
        'fps': 60,
        'chroma': '420',
        'codec': 'h264',
        'depth': 8,
        'hdr': false,
      },
    ],
  }) => sendSigned('session.invite', peerId, newId(), {
    'mode': 'builtin.rtc',
    'scopes': scopes,
    'formats': formats,
    'expires_at': wireTime(DateTime.now().add(const Duration(seconds: 55))),
    'grant_id': ?grantId,
  });
  Future<Json> accept(Json invite, {required List<String> scopes}) async =>
      sendSigned('session.accept', invite['from'], invite['sid'], {
        'mode': invite['payload']['mode'],
        'invite_hash': await frameHash(invite),
        'granted': scopes,
        'expires_at': wireTime(DateTime.now().add(const Duration(minutes: 59))),
      });
  Future<Json> reject(Json invite, {String reason = 'declined'}) async => sendSigned(
    'session.reject',
    invite['from'],
    invite['sid'],
    {'reason': reason, 'invite_hash': await frameHash(invite)},
  );
  Future<Json> closeSession(
    String sid,
    String peerId, {
    int generation = 1,
    String reason = 'user',
  }) => sendSigned('session.close', peerId, sid, {'reason': reason}, generation: generation);
  void _fail(Object error) {
    if (_closed) return;
    _events.addError(error);
    unawaited(close());
  }

  void _ended() {
    if (_closed) return;
    _closed = true;
    _timer.cancel();
    _client._connections.remove(this);
    for (final pending in _pending.values) {
      if (!pending.isCompleted) pending.completeError(const ProtocolException('UNAVAILABLE'));
    }
    _pending.clear();
    _sessions.clear();
    _pins.clear();
    _usedIds.clear();
    unawaited(_events.close());
  }

  Future<void> close() async {
    if (_closed) return;
    _ended();
    await _socket.close(WebSocketStatus.normalClosure);
  }
}

class _Transcript {
  const _Transcript({
    required this.viewer,
    required this.host,
    required this.mode,
    required this.scopes,
    required this.expires,
    required this.inviteHash,
    this.generation = 1,
    this.acceptHash,
    this.offerHash,
    this.answerHash,
    this.closed = false,
  });
  final String viewer, host, mode, inviteHash;
  final List<String> scopes;
  final DateTime expires;
  final int generation;
  final String? acceptHash, offerHash, answerHash;
  final bool closed;
  static DateTime _expires(Json body, Duration limit) {
    final end = DateTime.parse(body['expires_at']), now = DateTime.now();
    if (!end.isAfter(now) || end.isAfter(now.add(limit))) throw const ProtocolException('EXPIRED');
    return end;
  }

  static Future<_Transcript> invite(Json f) async {
    final p = f['payload'] as Json;
    return _Transcript(
      viewer: f['from'],
      host: f['to'],
      mode: p['mode'],
      scopes: List<String>.from(p['scopes']),
      expires: _expires(p, const Duration(minutes: 5)),
      inviteHash: await frameHash(f),
    );
  }

  Future<_Transcript> apply(Json f) async {
    final type = f['type'],
        from = f['from'],
        to = f['to'],
        gen = f['generation'] as int,
        p = f['payload'] as Json;
    if (!expires.isAfter(DateTime.now())) throw const ProtocolException('EXPIRED');
    final isViewer = from == viewer && to == host, isHost = from == host && to == viewer;
    if (!isViewer && !isHost) throw const ProtocolException('FORBIDDEN');
    final restart = type == 'rtc.offer' && isViewer && answerHash != null && gen == generation + 1;
    if (gen != generation && !restart) throw const ProtocolException('STALE_GENERATION');
    var end = expires,
        accepted = acceptHash,
        offered = offerHash,
        answered = answerHash,
        terminated = false;
    switch (type) {
      case 'session.accept':
      case 'session.reject':
        if (!isHost || accepted != null || p['invite_hash'] != inviteHash) {
          throw const ProtocolException('CONFLICT');
        }
        if (type == 'session.reject') {
          terminated = true;
          break;
        }
        if (p['mode'] != mode || !(p['granted'] as List).every(scopes.contains)) {
          throw const ProtocolException('FORBIDDEN');
        }
        end = _expires(p, const Duration(hours: 1));
        accepted = await frameHash(f);
      case 'session.close':
        terminated = true;
      case 'rtc.offer':
        if (!isViewer ||
            accepted == null ||
            accepted != p['accept_hash'] ||
            (offered != null && !restart)) {
          throw const ProtocolException('CONFLICT');
        }
        validateSdpFingerprint(p['sdp'], p['fingerprint_sha256']);
        offered = await frameHash(f);
        answered = null;
      case 'rtc.answer':
        if (!isHost || offered == null || offered != p['offer_hash'] || answered != null) {
          throw const ProtocolException('CONFLICT');
        }
        validateSdpFingerprint(p['sdp'], p['fingerprint_sha256']);
        answered = await frameHash(f);
      case 'rtc.restart_request':
        if (!isHost || answered == null) throw const ProtocolException('CONFLICT');
      case 'ice.candidate':
      case 'ice.end':
        if (accepted == null) throw const ProtocolException('FORBIDDEN');
      default:
        throw const ProtocolException('INVALID_MESSAGE');
    }
    return _Transcript(
      viewer: viewer,
      host: host,
      mode: mode,
      scopes: scopes,
      expires: end,
      inviteHash: inviteHash,
      acceptHash: accepted,
      offerHash: offered,
      answerHash: answered,
      closed: terminated,
      generation: gen,
    );
  }
}

/// Checks BUNDLE and each active media section before passing signed SDP to
/// the RTC engine. The engine must also verify the peer's DTLS certificate.
void validateSdpFingerprint(String sdp, String expected) {
  final bundle = <String>{}, mids = <String>{};
  String? sessionFingerprint, mediaFingerprint, mid;
  var inMedia = false, active = false;
  void endSection() {
    if (!inMedia || !active) return;
    if (mid == null ||
        !bundle.contains(mid) ||
        !mids.add(mid) ||
        (mediaFingerprint ?? sessionFingerprint) != expected) {
      throw const ProtocolException('UNAUTHENTICATED');
    }
  }

  for (final line in const LineSplitter().convert(sdp)) {
    if (line.startsWith('m=')) {
      endSection();
      final fields = line.substring(2).split(' ');
      if (fields.length < 4) throw const FormatException('Malformed SDP media');
      inMedia = true;
      active = fields[1] != '0';
      mid = null;
      mediaFingerprint = null;
      if (active &&
          !const {
            'UDP/TLS/RTP/SAVPF',
            'TCP/TLS/RTP/SAVPF',
            'UDP/DTLS/SCTP',
            'TCP/DTLS/SCTP',
            'DTLS/SCTP',
          }.contains(fields[2])) {
        throw const ProtocolException('UNAUTHENTICATED');
      }
    } else if (line.startsWith('a=group:BUNDLE ') && !inMedia) {
      bundle.addAll(line.substring(15).split(' '));
    } else if (line.startsWith('a=mid:')) {
      mid = line.substring(6);
    } else if (line.startsWith('a=fingerprint:')) {
      final fields = line.substring(14).split(' ');
      if (fields.length != 2 ||
          fields[0].toLowerCase() != 'sha-256' ||
          fields[1].toLowerCase().replaceAll(':', '') != expected) {
        throw const ProtocolException('UNAUTHENTICATED');
      }
      if (inMedia) {
        mediaFingerprint = expected;
      } else {
        sessionFingerprint = expected;
      }
    }
  }
  endSection();
  if (mids.isEmpty) throw const ProtocolException('UNAUTHENTICATED');
}
