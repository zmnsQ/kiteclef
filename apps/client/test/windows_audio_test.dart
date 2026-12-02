import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/windows_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.remotedesktop/audio');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'failed native unmute keeps PCM gated until a successful retry',
    () async {
      int attempts = 0, frames = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'mute' && attempts++ == 0) {
          throw PlatformException(code: 'AUDIO_OUTPUT');
        }
        if (call.method == 'pcm') frames++;
        return null;
      });
      final out = WindowsAudioOutput('retry');
      await out.start(muted: true);
      await expectLater(out.setMuted(false), throwsA(isA<PlatformException>()));
      out.add(Uint8List(1920));
      await out.setMuted(false);
      out.add(Uint8List(1920));
      await out.stop();
      expect(attempts, 2);
      expect(frames, 1);
    },
  );

  test(
    'routes scoped Viewer PCM and immediately gates mute and stop',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'stats' ? {'engine_consumed_frames': 960} : null;
      });
      final out = WindowsAudioOutput('session');
      final block = Uint8List(1920);
      out.add(block);
      await out.start(muted: true);
      out.add(block);
      await out.setMuted(false);
      out.add(Uint8List(1));
      out.add(Uint8List(11522));
      out.add(block);
      await out.setMuted(true);
      out.add(block);
      final stats = await out.stats();
      await out.stop();
      out.add(block);
      await out.stop();
      expect(await out.stats(), isEmpty);
      expect(stats['engine_consumed_frames'], 960);
      expect(calls.map((c) => c.method), [
        'start',
        'mute',
        'pcm',
        'mute',
        'stats',
        'stop',
      ]);
      expect(calls.map((c) => c.arguments['stream_id']).toSet(), hasLength(1));
      expect(calls[2].arguments['data'], block);
    },
  );

  test(
    'bounds stalled platform traffic and scopes remounts separately',
    () async {
      final pending = Completer<void>();
      final starts = <String>[];
      int pcm = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'start') {
          starts.add(call.arguments['stream_id'] as String);
        }
        if (call.method == 'pcm') {
          pcm++;
          await pending.future;
        }
        if (call.method == 'stats') return <String, dynamic>{};
        return null;
      });
      final old = WindowsAudioOutput('same');
      await old.start(muted: false);
      for (int n = 0; n < 8; n++) {
        old.add(Uint8List(1920));
      }
      expect((await old.stats())['transport_dropped_frames'], 5 * 960);
      final next = WindowsAudioOutput('same');
      await next.start(muted: false);
      await old.stop();
      next.add(Uint8List(1920));
      pending.complete();
      await Future<void>.delayed(Duration.zero);
      expect(starts.toSet(), hasLength(2));
      expect(pcm, 4);
      await next.stop();
    },
  );
}
