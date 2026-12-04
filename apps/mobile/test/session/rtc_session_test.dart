import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/session/rtc_session.dart';

final vectors =
    jsonDecode(File('../../protocol/v1/vectors.json').readAsStringSync())
        as Json;
final signed = (vectors['signaling'] as List).cast<Json>();
final invitation = signed.first;
final baseOffer = signed[2]['payload']['sdp'] as String;
final baseAnswer = signed[3]['payload']['sdp'] as String;
const scopes = ['view', 'input', 'clipboard.read', 'file.read', 'file.write'];
const flags = {'input': true, 'clipboard': true, 'file': true};

class _Client implements MobileClient {
  @override
  Future<Json> instance() async => {
    'stun_urls': ['stun:localhost:3478'],
  };
  @override
  Future<Json> getDevice(String id) async => {
    'public_key': 'fixture',
    'key_version': 1,
    'revoked': false,
  };
  @override
  Map<String, Json> get trustedPeers => {
    for (final id in [invitation['from'], invitation['to']])
      id: {'public_key': 'fixture', 'key_version': 1},
  };
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Socket implements SignalConnection {
  _Socket(this.host);
  final bool host;
  final sent = <Json>[];
  bool relayAvailable = true;
  final tickets = <int>[];
  final closeReasons = <String>[];
  @override
  Future<Json> requestRelay(
    String sid, {
    int generation = 1,
    String reason = 'direct_failed',
  }) async {
    tickets.add(generation);
    if (!relayAvailable) throw const ProtocolException('RELAY_UNAVAILABLE');
    return {
      'payload': {
        'urls': ['turn:localhost:3478'],
        'username': 'user',
        'credential': 'secret',
      },
    };
  }

  @override
  Future<Json> accept(Json invite, {required List<String> scopes}) async =>
      approval(scopes);
  @override
  Future<Json> sendSigned(
    String type,
    String peerId,
    String sid,
    Json payload, {
    int generation = 1,
  }) async {
    final frame = {
      'v': 1,
      'id': newId(),
      'type': type,
      'sid': sid,
      'from': host ? invitation['to'] : invitation['from'],
      'to': peerId,
      'generation': generation,
      'key_version': 1,
      'payload': payload,
    };
    sent.add(frame);
    return frame;
  }

  @override
  Future<Json> closeSession(
    String sid,
    String peerId, {
    int generation = 1,
    String reason = 'user',
  }) async {
    closeReasons.add(reason);
    return {};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Json approval(List<String> scopes) => {
  ...signed[1],
  'payload': {
    ...signed[1]['payload'] as Json,
    'granted': scopes,
    'expires_at': wireTime(DateTime.now().add(const Duration(minutes: 5))),
  },
};

/// Exercise the production Dart signaling and channel handlers. Replace only
/// the OS browser command transport; the Chromium smoke covers that transport.
class _Room extends RtcSession {
  _Room(bool host, this.signalSocket)
    : super(
        client: _Client(),
        socket: signalSocket,
        host: host,
        invite: invitation,
        peerName: 'fixture',
      );
  final _Socket signalSocket;
  final writes = <Json>[];
  Json? ice;
  String? verifiedFingerprint;
  int seq = 0;
  @override
  Duration firstFrameTimeout = const Duration(seconds: 25);
  @override
  Future<void> loadBrowser() async {}
  @override
  Future<dynamic> command(String method, [Json args = const {}]) async {
    switch (method) {
      case 'init':
        ice = args;
        break;
      case 'local':
        return args['host'] == true ? baseAnswer : baseOffer;
      case 'verify':
        verifiedFingerprint = args['fingerprint'];
        break;
      case 'send':
        if (args['frame'] is Json) writes.add(args['frame']);
        break;
      case 'play':
        return {'microphone': false};
    }
    return null;
  }

  void event(String type, [Json fields = const {}]) =>
      browserEvent({'type': type, ...fields});
  void incoming(String type, Json p, {int? epoch}) {
    event('message', {
      'label': type.startsWith('file.') ? files : ctrl,
      'frame': {
        'v': 1,
        'id': newId(),
        'sid': sid,
        'generation': generation,
        'seq': ++seq,
        'type': type,
        'permission_epoch': ?epoch,
        'payload': p,
      },
    });
  }

  Future<void> answer({bool restart = false}) async {
    signal(approval(scopes));
    await until(() => signalSocket.sent.any((f) => f['type'] == 'rtc.offer'));
    final sdp = restart
        ? baseAnswer.replaceFirst('m=', 'a=x-rd-ice-restart:1\r\nm=')
        : baseAnswer;
    signal({
      ...signed[3],
      'payload': {...signed[3]['payload'] as Json, 'sdp': sdp},
    });
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }

  Future<void> connect({required bool live, bool telemetry = false}) async {
    await start(accepted: host ? scopes : null);
    if (host) {
      signal(signed[2]);
      await until(
        () => signalSocket.sent.any((f) => f['type'] == 'rtc.answer'),
      );
    } else {
      await answer();
    }
    event('channels');
    await until(() => writes.any((f) => f['type'] == 'session.ready'));
    final hash = writes.firstWhere(
      (f) => f['type'] == 'session.ready',
    )['payload']['answer_hash'];
    incoming('session.ready', {
      'answer_hash': hash,
      'live_permissions': live,
      if (telemetry) 'extensions': ['media.telemetry'],
    });
    if (host) {
      await until(() => writes.any((f) => f['type'] == 'media.select'));
      incoming('media.confirm', {
        'select_id': writes.firstWhere(
          (f) => f['type'] == 'media.select',
        )['id'],
      });
    } else {
      incoming('media.select', {'format': invitation['payload']['formats'][0]});
    }
    await until(() => ready);
  }
}

Future<void> until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for the RTC handler');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const native = MethodChannel('rd.mobile/native'),
      screen = MethodChannel('rd.mobile/screen');
  setUp(() {
    for (final ch in [native, screen]) {
      messenger.setMockMethodCallHandler(ch, (_) async => null);
    }
  });
  tearDown(() {
    for (final ch in [native, screen]) {
      messenger.setMockMethodCallHandler(ch, null);
    }
  });
  _Room room(bool host) {
    final r = _Room(host, _Socket(host));
    addTearDown(() => r.finish('done', notifyPeer: false));
    return r;
  }

  test(
    'media ready keeps control live, waits for a decoded or presented frame',
    () async {
      for (final presented in [false, true]) {
        final r = room(false);
        await r.connect(live: true);
        expect(r.ready, isTrue);
        expect(r.status, '等待对端首帧');
        final timer = r.deadline;
        r.incoming('media.select', {
          'format': invitation['payload']['formats'][0],
        });
        r.event('stats', {
          'generation': r.generation,
          'videoDecoded': false,
          'fps': 60,
          'network_ms': 3,
        });
        r.event('videoPresented', {'generation': r.generation + 1});
        await until(
          () => r.writes.where((f) => f['type'] == 'media.confirm').length == 2,
        );
        expect(r.firstVideoFrame, isFalse);
        expect(r.deadline, same(timer));
        if (presented) {
          r.event('videoPresented', {'generation': r.generation});
        } else {
          r.event('stats', {'generation': r.generation, 'videoDecoded': true});
        }
        await until(() => r.firstVideoFrame);
        expect(r.status, '已连接');
        expect(r.deadline.isActive, isFalse);
        r.incoming('media.select', {
          'format': invitation['payload']['formats'][0],
        });
        await until(
          () => r.writes.where((f) => f['type'] == 'media.confirm').length == 3,
        );
        expect(r.status, '已连接');
        expect(r.deadline.isActive, isFalse);
      }
    },
  );
  test(
    'no decoded video ends the viewer with a retry and signed transport reason',
    () async {
      final r = room(false)
        ..firstFrameTimeout = const Duration(milliseconds: 400);
      await r.connect(live: true);
      r.event('stats', {
        'generation': 1,
        'fps': 60,
        'width': 1920,
        'height': 1080,
        'videoDecoded': false,
      });
      await until(() => r.ended);
      expect(r.firstVideoTimedOut, isTrue);
      expect(r.firstVideoFrame, isFalse);
      expect(r.ready, isFalse);
      expect(r.status, contains('重新连接'));
      expect(r.signalSocket.closeReasons, ['transport']);
    },
  );

  test('offline presence only releases the matching unaccepted room', () async {
    for (final isHost in [false, true]) {
      final waiting = room(isHost);
      await waiting.peerOffline(newId());
      expect(waiting.ended, isFalse);
      await waiting.peerOffline(waiting.peer);
      expect(waiting.ended, isTrue);
      final connected = room(isHost);
      await connected.connect(live: false);
      await connected.peerOffline(connected.peer);
      expect(connected.ready, isTrue);
      expect(connected.ended, isFalse);
    }
  });

  test(
    'telemetry requires negotiated view, control channel and current session',
    () async {
      for (final support in [false, true]) {
        final viewer = room(false);
        await viewer.connect(live: true, telemetry: support);
        final frame = {
          'v': 1,
          'type': 'media.telemetry',
          'sid': viewer.sid,
          'ts': 1,
          'payload': {
            'encode_ms': 4.5,
            'fps': 100.0,
            'width': 1920,
            'height': 1080,
          },
        };
        viewer.event('message', {
          'label': ctrl,
          'frame': {...frame, 'sid': newId()},
        });
        viewer.event('message', {'label': motion, 'frame': frame});
        viewer.event('stats', {
          'generation': 1,
          'decode_ms': 1.25,
          'fps': 30.0,
          'width': 640,
          'height': 360,
        });
        await until(() => viewer.metrics['fps'] == 30);
        expect(viewer.metrics['encode_ms'], isNull);
        viewer.event('message', {'label': ctrl, 'frame': frame});
        viewer.event('stats', {
          'generation': 1,
          'decode_ms': 1.5,
          'fps': 29.5,
          'width': 640,
          'height': 360,
        });
        await until(() => viewer.metrics['decode_ms'] == 1.5);
        expect(viewer.metrics['encode_ms'], support ? 4.5 : null);
        expect(viewer.metrics['width'], 640);
        expect(viewer.metrics['fps'], 29.5);
        viewer.event('message', {
          'label': ctrl,
          'frame': {
            ...frame,
            'payload': {'encode_ms': null},
          },
        });
        await until(() => viewer.metrics['encode_ms'] == null);
        expect(viewer.ready, isTrue);
      }
    },
  );

  test(
    'host sends at most one measured telemetry frame per second after mutual ready',
    () async {
      for (final support in [false, true]) {
        final host = room(true);
        await host.connect(live: true, telemetry: support);
        final sample = {
          'encode_ms': 2.25,
          'fps': 10.0,
          'width': 320,
          'height': 180,
        };
        for (final rate in [5.0, 6.0]) {
          host.event('stats', {'generation': 1, 'sender': sample, 'fps': rate});
        }
        await until(() => host.metrics['fps'] == 6);
        final frames = host.writes
            .where((f) => f['type'] == 'media.telemetry')
            .toList();
        expect(frames, hasLength(support ? 1 : 0));
        if (support) {
          expect(frames.single['payload'], sample);
          expect(frames.single['sid'], host.sid);
          expect(frames.single['ts'], isA<int>());
        }
      }
    },
  );

  test(
    'legacy negotiation combines STUN/TURN at generation one and never sends a restart',
    () async {
      final r = room(false);
      await r.start();
      await r.answer();
      expect(r.signalSocket.tickets, [1]);
      expect(r.ice!['iceServers'], hasLength(2));
      r.event('iceFailed');
      await until(() => r.ended);
      expect(r.signalSocket.sent.map((f) => f['generation']), everyElement(1));
    },
  );
  test(
    'only a signed session-level capability enables a mobile restart, after failed ICE',
    () async {
      final r = room(false);
      r.signalSocket.relayAvailable = false;
      await r.start();
      await r.answer(restart: true);
      expect(r.ice!['iceServers'], [
        {
          'urls': ['stun:localhost:3478'],
        },
      ]);
      expect(r.signalSocket.sent, hasLength(1));
      r.event('iceFailed');
      await until(() => r.signalSocket.sent.length == 2);
      expect(r.signalSocket.sent.last['generation'], 2);
      expect(
        supportsIceRestart('${baseAnswer}a=x-rd-ice-restart:1\r\n'),
        false,
      );
    },
  );
  test(
    'file revoke drains before ack, retires chunk IDs; partial-direction grants survive reopen',
    () async {
      final r = room(false);
      await r.connect(live: true);
      expect(r.verifiedFingerprint, fingerprint(baseAnswer));
      final received = <Json>[], chunks = <Uint8List>[];
      final frames = r.data.stream.listen(received.add),
          bytes = r.binary.stream.listen(chunks.add);
      addTearDown(frames.cancel);
      addTearDown(bytes.cancel);
      final id = newId(),
          meta = {'file_id': id, 'name': 'a', 'size': 1, 'sha256': '0' * 64};
      r.incoming('file.offer', meta, epoch: 0);
      await until(() => received.isNotEmpty);
      await r.send('file.accept', {'file_id': id, 'next_offset': 0});
      final raw = FileChunk(r.sid, 1, id, 0, Uint8List.fromList([42])).encode();
      r.event('chunk', {'data': base64Encode(raw)});
      await until(() => chunks.length == 1);
      final drain = Completer<void>();
      r.onFileRevoked = () => drain.future;
      r.incoming('session.permissions', {
        'input': false,
        'clipboard': false,
        'file': false,
      });
      await until(() => r.permissionEpoch('file') == 1);
      expect(r.grants, {'view'});
      expect(
        r.writes.where((f) => f['type'] == 'session.permissions.ack'),
        isEmpty,
      );
      drain.complete();
      await until(
        () => r.writes.any((f) => f['type'] == 'session.permissions.ack'),
      );
      expect(r.writes.last['payload']['file_epoch'], 1);
      r.incoming('session.permissions', flags);
      await until(() => r.writes.last['payload']['file_epoch'] == 2);
      expect(r.grants, scopes.toSet());
      expect(r.grants, isNot(contains('clipboard.write')));
      r.incoming('file.offer', meta, epoch: 2);
      r.incoming('file.offer', {...meta, 'file_id': newId()}, epoch: 0);
      r.event('chunk', {'data': base64Encode(raw)});
      r.incoming('clipboard.text', {'text': 'stale'}, epoch: 0);
      r.incoming('clipboard.text', {'text': 'fresh'}, epoch: 2);
      await until(() => r.clipboard == 'fresh');
      expect(chunks, hasLength(1));
      expect(received.where((f) => f['type'] == 'file.offer'), hasLength(1));
      await r.send('input.key', {'usage': 4, 'down': true});
      expect(r.writes.last['permission_epoch'], 2);
      expect(r.ready, true);
    },
  );
  test(
    'host will not offer a new file across channels until the viewer acknowledges current epoch',
    () async {
      final r = room(true);
      await r.connect(live: true);
      await r.setHostPermissions(file: false);
      await r.setHostPermissions(file: true);
      final id = newId(),
          meta = {'file_id': id, 'name': 'a', 'size': 0, 'sha256': '0' * 64};
      final offer = r.send('file.offer', meta);
      r.incoming('session.permissions.ack', {'file_epoch': 1});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(r.writes.where((f) => f['type'] == 'file.offer'), isEmpty);
      r.incoming('session.permissions.ack', {'file_epoch': 2});
      await offer;
      expect(r.writes.last['permission_epoch'], 2);
      expect(r.writes.last['payload']['file_id'], id);
    },
  );
  test(
    'legacy ready retains original scopes; host authorization changes require a new session',
    () async {
      final r = room(true);
      await r.connect(live: false);
      expect(r.livePermissions, false);
      await r.setHostPermissions(clipboard: false);
      expect(r.ended, true);
    },
  );
  test(
    'fully matched actual mobile capture rate wins; older peers receive lowest offered profile',
    () {
      expect(viewerFormats.length, lessThanOrEqualTo(16));
      expect(
        viewerFormats.where((f) => f['width'] == 1920).map((f) => f['fps']),
        containsAll([60, 90, 120, 144]),
      );
      expect(mobileCaptureFormat(viewerFormats)['fps'], 8);
      final legacy = viewerFormats.where((v) => v['width'] != 1280).toList();
      expect(mobileCaptureFormat(legacy), containsPair('width', 320));
      expect(mobileCaptureFormat(legacy), containsPair('fps', 30));
    },
  );
}
