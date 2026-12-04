import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/session/projection_fallback.dart';

class _Fixture {
  int offers = 0;
  final frames = <(int, int)>[];
  final failures = <String>[];
  late final stream = ProjectionFallback(
    start: () async {
      offers++;
    },
    send: (seq, bytes) async {
      frames.add((seq, bytes.first));
    },
    fail: failures.add,
  );
  void frame(int n) => stream.capture(Uint8List.fromList([n]));
}

void main() {
  testWidgets('healthy H264 never offers or sends JPEG', (t) async {
    final f = _Fixture()..frame(7);
    f.stream.channel(true);
    f.stream.activate(negotiated: true);
    await t.pump(const Duration(seconds: 2));
    f.stream.sample(sent: true);
    await t.pump(const Duration(seconds: 15));
    f.frame(8);
    expect(f.offers, 0);
    expect(f.frames, isEmpty);
    expect(f.failures, isEmpty);
    f.stream.close();
  });
  testWidgets('requires mutual capability, consent frame and open channel', (
    t,
  ) async {
    for (final absent in ['negotiation', 'capture', 'channel', 'stats']) {
      final f = _Fixture();
      f.stream.activate(negotiated: absent != 'negotiation');
      if (absent != 'capture') f.frame(1);
      f.stream.channel(absent != 'channel');
      if (absent != 'stats') {
        f.stream.sample(sent: false);
        f.stream.sample(sent: false);
      }
      await t.pump(const Duration(seconds: 11));
      expect(f.offers, 0);
      expect(f.frames, isEmpty);
      expect(f.failures, hasLength(1));
    }
  });
  testWidgets('one outstanding frame, 4 fps pacing and latest image only', (
    t,
  ) async {
    final f = _Fixture()..frame(1);
    f.stream.channel(true);
    await t.pump(const Duration(seconds: 6));
    expect(f.offers, 0);
    f.stream.activate(negotiated: true);
    f.stream.sample(sent: false);
    f.stream.sample(sent: false);
    await t.pump(const Duration(seconds: 5));
    expect(f.offers, 1);
    expect(f.frames, isEmpty);
    f.stream.reply('ok');
    await t.pump();
    expect(f.frames, [(1, 1)]);
    f.frame(2);
    f.frame(3);
    f.stream.reply('ack:1');
    await t.pump(const Duration(milliseconds: 249));
    expect(f.frames, [(1, 1)]);
    await t.pump(const Duration(milliseconds: 1));
    expect(f.frames, [(1, 1), (2, 3)]);
    f.frame(4);
    f.frame(5);
    await t.pump(const Duration(seconds: 1));
    expect(f.frames, hasLength(2));
    f.stream.reply('ack:2');
    await t.pump();
    expect(f.frames.last, (3, 5));
    f.stream.reply('ack:1');
    expect(f.failures, hasLength(1));
    f.frame(6);
    await t.pump(const Duration(seconds: 12));
    expect(f.frames, hasLength(3));
  });
  testWidgets(
    'receiver RTP preference, OS stop and missing ACK release timers',
    (t) async {
      for (final reply in ['rtp-active', 'stop', 'timeout']) {
        final f = _Fixture()..frame(1);
        f.stream.activate(negotiated: true);
        f.stream.channel(true);
        f.stream.sample(sent: false);
        f.stream.sample(sent: false);
        await t.pump(const Duration(seconds: 5));
        f.stream.reply(reply == 'rtp-active' ? reply : 'ok');
        if (reply == 'stop') f.stream.close();
        f.frame(2);
        await t.pump(const Duration(seconds: 11));
        expect(f.failures, hasLength(reply == 'timeout' ? 1 : 0));
        expect(f.frames, hasLength(reply == 'rtp-active' ? 0 : 1));
        f.stream.close();
      }
    },
  );
}
