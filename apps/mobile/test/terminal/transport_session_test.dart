import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/session/rtc_session.dart';
import 'package:remote_mobile/terminal/terminal_transport.dart';
import '../session/rtc_session_test.dart'
    show approval, baseOffer, invitation, signed, until;

class _Directory extends Fake implements MobileClient {
  @override
  Future<Json> instance() async => {'stun_urls': []};
  @override
  Map<String, Json> get trustedPeers => {
    invitation['to'] as String: {'public_key': 'fixture', 'key_version': 1},
  };
  @override
  Future<Json> getDevice(String id) async => {
    ...trustedPeers[id]!,
    'revoked': false,
  };
}

class _Socket extends Fake implements SignalConnection {
  @override
  Future<Json> requestRelay(
    String sid, {
    int generation = 1,
    String reason = 'direct_failed',
  }) async => throw const ProtocolException('RELAY_UNAVAILABLE');
  @override
  Future<Json> sendSigned(
    String type,
    String peerId,
    String sid,
    Json payload, {
    int generation = 1,
  }) async => {
    'type': type,
    'sid': sid,
    'payload': payload,
    'generation': generation,
  };
  @override
  Future<Json> closeSession(
    String sid,
    String peerId, {
    int generation = 1,
    String reason = 'user',
  }) async => {};
}

/// Replace WebView's platform boundary, preserving production signal binding,
/// ready/hash validation, channel selection, and terminal request correlation.
class _Room extends RtcSession {
  _Room(List<String> scopes)
    : super(
        client: _Directory(),
        socket: _Socket(),
        host: false,
        peerName: 'fixture',
        invite: {
          ...invitation,
          'payload': {...invitation['payload'] as Json, 'scopes': scopes},
        },
      );
  final calls = <String>[];
  final sentControl = <Json>[], terminalWires = <String>[];
  int seq = 0;
  bool localSupport = false;
  @override
  Future<void> loadBrowser() async {}
  @override
  Future<dynamic> command(String method, [Json args = const {}]) async {
    calls.add(method);
    switch (method) {
      case 'init':
        localSupport = args['terminal'] == true;
      case 'local':
        return baseOffer;
      case 'send':
        expect(args['label'], ctrl);
        sentControl.add(args['frame']);
      case 'terminalSend':
        terminalWires.add(args['wire']);
    }
    return null;
  }

  void event(String type, [Json fields = const {}]) =>
      browserEvent({'type': type, ...fields});
  void message(String type, Json payload, {String label = ctrl}) =>
      event('message', {
        'label': label,
        'frame': {
          'v': 1,
          'type': type,
          'payload': payload,
          'id': newId(),
          'seq': ++seq,
          'generation': 1,
          'sid': sid,
        },
      });
  void dcep({bool open = true, bool ordered = true, bool reliable = true}) =>
      event('extension', {
        'label': terminalChannel,
        'open': open,
        'ordered': ordered,
        'reliable': reliable,
      });
  Future<Json> exchange(List<String> approved) async {
    await start();
    signal(approval(approved));
    signal(signed[3]);
    event('channels');
    await until(() => sentControl.any((f) => f['type'] == 'session.ready'));
    return sentControl.first['payload'] as Json;
  }

  void hostReady(String hash, {bool advertises = true, String label = ctrl}) {
    message('session.ready', {
      'answer_hash': hash,
      if (advertises) 'extensions': [terminalChannel],
    }, label: label);
  }

  Future<void> select() async {
    message('media.select', {'format': invitation['payload']['formats'][0]});
    await until(() => ready);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _Room r;
  void create(List<String> scopes) {
    r = _Room(scopes);
    addTearDown(() => r.finish('done', notifyPeer: false));
  }

  const full = ['view', 'terminal'], input = ['view', 'input'];
  test(
    'mutual ready on bound DTLS opens reliable DCEP after base media; only explicit calls send Rust wire',
    () async {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      create(full);
      final local = await r.exchange(full);
      expect(r.localSupport, isTrue);
      expect(local['extensions'], [terminalChannel, 'media.telemetry']);
      expect(r.calls, contains('verify'));
      r.dcep();
      expect(r.terminalAvailable, isFalse);
      r.hostReady(local['answer_hash']);
      await r.select();
      await until(() => r.calls.contains('terminalOpen'));
      expect(r.terminalAvailable, isFalse);
      expect(r.terminalWires, isEmpty);
      r.dcep(ordered: false);
      r.dcep(reliable: false);
      await Future<void>.delayed(const Duration(milliseconds: 12));
      expect(r.terminalAvailable, isFalse);
      r.dcep();
      await until(() => r.terminalAvailable);
      final listing = r.terminal.list();
      await until(() => r.terminalWires.isNotEmpty);
      final req = jsonDecode(r.terminalWires.single);
      expect(req, {'v': terminalChannel, 'op': 'term.list', 'id': 1});
      r.event('terminal', {
        'wire': jsonEncode({
          'v': terminalChannel,
          'op': 'term.list',
          'id': 1,
          'tabs': [],
        }),
      });
      expect(await listing, isEmpty);
      final waiting = r.terminal.list();
      final check = expectLater(waiting, throwsA(isA<TerminalException>()));
      r.dcep(open: false);
      await check;
      r.dcep();
      await Future<void>.delayed(const Duration(milliseconds: 12));
      expect(r.terminalAvailable, isFalse);
      expect(r.ready, isTrue);
      expect(r.calls.where((m) => m == 'terminalOpen'), hasLength(1));
    },
  );
  test(
    'no advertisement, no terminal accept, or no terminal invite keeps desktop usable with zero terminal traffic',
    () async {
      for (final (request, grant, advertises) in [
        (full, full, false),
        (full, input, true),
        (input, full, true),
        (input, input, true),
      ]) {
        create(request);
        final local = await r.exchange(grant);
        expect(
          (local['extensions'] as List).contains(terminalChannel),
          request.contains('terminal') && grant.contains('terminal'),
        );
        r.hostReady(local['answer_hash'], advertises: advertises);
        await r.select();
        r.dcep();
        await Future<void>.delayed(const Duration(milliseconds: 12));
        expect(r.ready, isTrue);
        expect(r.terminalAvailable, isFalse);
        expect(r.calls, isNot(contains('terminalOpen')));
        await expectLater(r.terminal.list(), throwsA(isA<TerminalException>()));
        expect(r.terminalWires, isEmpty);
        await r.finish('done', notifyPeer: false);
      }
    },
  );
  test(
    'wrong answer hash fails session; ready on the file channel cannot establish terminal authorization',
    () async {
      create(full);
      final local = await r.exchange(full);
      r.hostReady(local['answer_hash'], label: files);
      r.dcep();
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(r.terminalAvailable, isFalse);
      expect(r.calls, isNot(contains('terminalOpen')));
      r.hostReady('0' * 64);
      await until(() => r.ended);
      expect(r.status, contains('摘要'));
      expect(r.terminalAvailable, isFalse);
      expect(r.terminalWires, isEmpty);
    },
  );
}
