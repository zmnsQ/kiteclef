import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/terminal/terminal_transport.dart';

const tabId = '92b8c96a-c074-4da0-bb81-a44d16bbd8ea';
const otherId = '04a3e02b-e23d-49ea-a823-9a3484f5af9d';
typedef Json = Map<String, dynamic>;
final info = <String, dynamic>{
  'term_id': tabId,
  'number': 1,
  'title': '测试',
  'shell': '/bin/zsh',
  'cwd': '/tmp',
  'cols': 80,
  'rows': 24,
  'attached': true,
  'uptime_ms': 223,
  'state': {'state': 'running'},
  'first_seq': 0,
  'next_seq': 12,
};

class Peer {
  Peer({this.timeout = const Duration(seconds: 2)});
  final Duration timeout;
  final frames = <Json>[];
  bool authorized = true, foreground = true;
  int failures = 0;
  late final client = TerminalTransport(
    authorized: () => authorized,
    inForeground: () => foreground,
    onProtocolFailure: () => failures++,
    responseTimeout: timeout,
    sendWire: (wire) async {
      frames.add(jsonDecode(wire) as Json);
    },
  );
  void send(Json f) => client.receive(jsonEncode({'v': terminalChannel, ...f}));
  void reply(String op, Json fields) =>
      send({'op': op, 'id': frames.last['id'], ...fields});
  Future<void> attach({int? cursor}) async {
    final attaching = client.attach(tabId, sinceSeq: cursor);
    reply('term.info', {'term': info});
    await attaching;
  }
}

Matcher code(String value) =>
    throwsA(isA<TerminalException>().having((e) => e.code, 'code', value));

void main() {
  test(
    'consent, foreground, explicit attachment and independent user input',
    () async {
      final p = Peer(), c = p.client;
      addTearDown(c.dispose);
      await expectLater(c.list(), code('permission_denied'));
      p.authorized = false;
      c.setConnected(true);
      await expectLater(c.open(), code('permission_denied'));
      p.authorized = true;
      c.setConnected(true);
      expect(c.available, isTrue);
      expect(p.frames, isEmpty);
      p.foreground = false;
      await expectLater(c.open(), code('permission_denied'));
      p.foreground = true;
      final opening = c.open(title: '测试');
      expect(p.frames.single, {
        'v': terminalChannel,
        'id': 1,
        'op': 'term.open',
        'title': '测试',
        'cols': 80,
        'rows': 24,
      });
      p.reply('term.info', {'term': info});
      expect((await opening).shell, '/bin/zsh');
      await expectLater(
        c.write(tabId, Uint8List.fromList([0x61])),
        code('not_attached'),
      );
      await p.attach(cursor: 8);
      expect(p.frames.last['since_seq'], 8);
      await expectLater(
        c.write(tabId, Uint8List(terminalDataLimit + 1)),
        throwsFormatException,
      );
      final bytes = Uint8List.fromList([0x1b, 0x5b, 0x41, 0x03, 0xff]);
      final writing = c.write(tabId, bytes);
      expect(p.frames.last, {
        'v': terminalChannel,
        'id': 3,
        'op': 'term.data',
        'term_id': tabId,
        'data': 'G1tBA/8=',
      });
      await expectLater(c.write(tabId, bytes), code('busy'));
      p.reply('term.ack', {'term_id': tabId});
      await writing;
      p.foreground = false;
      await expectLater(c.write(tabId, bytes), code('permission_denied'));
      final detaching = c.detach(tabId);
      expect(p.frames.last['op'], 'term.detach');
      p.reply('term.ack', {'term_id': tabId});
      await detaching;
      expect(p.frames.length, 4);
    },
  );
  test(
    'metadata, resize, rename and close preserve Rust response semantics',
    () async {
      final p = Peer(), c = p.client;
      addTearDown(c.dispose);
      c.setConnected(true);
      final list = c.list();
      p.reply('term.list', {
        'tabs': [
          info,
          {
            ...info,
            'term_id': otherId,
            'state': {'state': 'exited', 'code': -2},
          },
        ],
      });
      expect((await list).last.exitCode, -2);
      final status = c.status(tabId);
      p.reply('term.info', {
        'term': {
          ...info,
          'state': {'state': 'failed', 'message': 'closed'},
        },
      });
      expect((await status).failure, 'closed');
      final resize = c.resize(tabId, 120, 40);
      expect(p.frames.last['cols'], 120);
      p.reply('term.info', {
        'term': {...info, 'cols': 120, 'rows': 40},
      });
      expect((await resize).cols, 120);
      await expectLater(c.rename(tabId, '\n'), throwsFormatException);
      await expectLater(c.resize(tabId, 0, 40), throwsFormatException);
      final rename = c.rename(tabId, '新名称');
      p.reply('term.info', {
        'term': {...info, 'title': '新名称'},
      });
      expect((await rename).title, '新名称');
      final close = c.closeTab(tabId);
      p.reply('term.ack', {'term_id': tabId});
      await close;
    },
  );
  test(
    'output cursor uses bytes, explicit gaps, end; unsolicited tabs have no subscriber',
    () async {
      final p = Peer(), c = p.client;
      addTearDown(c.dispose);
      c.setConnected(true);
      await p.attach(cursor: 2);
      final output = <TerminalOutput>[];
      final sub = c.events.listen(output.add);
      addTearDown(sub.cancel);
      void data(String id, int seq, String raw, bool truncated) => p.send({
        'op': 'term.data',
        'term_id': id,
        'seq': seq,
        'data': raw,
        'truncated': truncated,
      });
      data(otherId, 0, 'Qg==', false);
      data(tabId, 2, '5Lit', false);
      data(tabId, 9, 'Cg==', true);
      p.send({'op': 'term.end', 'term_id': tabId});
      await Future<void>.delayed(Duration.zero);
      expect(output.map((e) => e.seq), [2, 9, null]);
      expect(utf8.decode(output.first.bytes), '中');
      expect(output[1].truncated, isTrue);
      expect(output.last.ended, isTrue);
      await expectLater(
        c.write(tabId, Uint8List.fromList([65])),
        code('not_attached'),
      );
    },
  );
  test(
    'server busy/timeout never resends input; orphan ACK cannot attach a reconnected tab',
    () async {
      final p = Peer(timeout: const Duration(milliseconds: 25)), c = p.client;
      addTearDown(c.dispose);
      c.setConnected(true);
      await p.attach();
      final bytes = Uint8List.fromList([65]);
      final busy = c.write(tabId, bytes);
      p.reply('term.error', {'code': 'busy', 'message': 'busy'});
      await expectLater(busy, code('busy'));
      final dropped = c.write(tabId, bytes);
      c.setConnected(false);
      await expectLater(dropped, code('closed'));
      c.setConnected(true);
      p.reply('term.ack', {'term_id': tabId});
      await expectLater(c.write(tabId, bytes), code('not_attached'));
      expect(p.frames.where((f) => f['op'] == 'term.data'), hasLength(2));
      await expectLater(c.list(), code('timeout'));
      expect(c.available, isFalse);
      expect(p.failures, 1);
      expect(p.frames.length, 4);
    },
  );
  test(
    'wrong-tab ACK and malformed output invalidate only the terminal transport',
    () async {
      for (final bad in ['ack', 'gap', 'duplicate', 'base64']) {
        final p = Peer(), c = p.client;
        addTearDown(c.dispose);
        c.setConnected(true);
        await p.attach(cursor: 3);
        if (bad == 'ack') {
          final w = c.write(tabId, Uint8List.fromList([65]));
          p.reply('term.ack', {'term_id': otherId});
          await expectLater(w, throwsFormatException);
        } else if (bad == 'duplicate') {
          c.receive('{"v":"rd.term.v1","op":"term.end","op":"term.data"}');
        } else {
          p.send({
            'op': 'term.data',
            'term_id': tabId,
            'seq': bad == 'gap' ? 4 : 3,
            'data': bad == 'base64' ? 'YQ' : 'YQ==',
            'truncated': false,
          });
        }
        expect(c.available, isFalse, reason: bad);
        expect(p.failures, 1);
      }
    },
  );
}
