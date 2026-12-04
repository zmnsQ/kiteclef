import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/ui/session.dart';

import 'pairing_test.dart' show PairDesk, peerId;

void main() {
  const channel = MethodChannel('dev.remotedesktop/session-window');

  Future<PairDesk> launch(
    WidgetTester t,
    Future<Object?> Function(MethodCall) handler,
  ) async {
    t.view.physicalSize = const Size(1280, 820);
    t.view.devicePixelRatio = 1;
    final d = PairDesk();
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, handler);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
      d.dispose();
    });
    await t.pumpWidget(DeskApp(controller: d, separateWindow: true));
    return d;
  }

  void connect(PairDesk d, String sid) {
    d
      ..peer = peerId
      ..sid = sid
      ..sessionRole = 'viewer'
      ..ready = true
      ..scopes = {'view'}
      ..changed();
  }

  testWidgets(
    'opens without a rendered workspace frame, serializes replacements and ignores late replies',
    (t) async {
      final first = Completer<Object?>();
      final calls = <String>[];
      final d = await launch(t, (call) async {
        final sid = call.arguments['sid'];
        calls.add('${call.method} $sid');
        if (call.method == 'open') return sid == 'a' ? first.future : 12;
        return null;
      });
      connect(d, 'a');
      // idle flushes asynchronous work without rendering a Flutter frame.
      await t.idle();
      expect(calls, ['open a']);
      connect(d, 'b');
      d.changed();
      await t.idle();
      expect(calls, ['open a']);
      first.complete(11);
      await t.idle();
      expect(calls, ['open a', 'close a', 'open b']);
      d
        ..sid = null
        ..ready = false
        ..changed();
      await t.idle();
      expect(calls.last, 'close b');
      d
        ..sid = 'incoming'
        ..sessionRole = 'host'
        ..changed();
      await t.idle();
      d
        ..sid = 'tool'
        ..sessionRole = 'viewer'
        ..sessionCapability = 'files'
        ..changed();
      await t.idle();
      expect(calls, ['open a', 'close a', 'open b', 'close b']);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('transient platform failure retries exactly once automatically', (
    t,
  ) async {
    var attempts = 0;
    final d = await launch(t, (call) async {
      if (call.method == 'open') {
        attempts++;
        throw PlatformException(code: 'WINDOW_UNAVAILABLE');
      }
      return null;
    });
    connect(d, 'transient');
    await t.idle();
    expect(attempts, 1);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(attempts, 2);
    expect(find.byType(SessionPage), findsOneWidget);
    await t.pump(const Duration(seconds: 10));
    expect(attempts, 2);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'unregistered native ID falls back and Show Window retries the same live session',
    (t) async {
      var opens = 0;
      final d = await launch(t, (call) async {
        if (call.method == 'open') {
          opens++;
          if (opens == 2) throw PlatformException(code: 'WINDOW_UNAVAILABLE');
          return 57; // Flutter never registered this view.
        }
        return null;
      });
      connect(d, 'live');
      await t.idle();
      await t.pump(const Duration(seconds: 3));
      await t.pump();
      final canvas = find.byType(SessionPage);
      expect(canvas, findsOneWidget);
      expect(t.widget<SessionPage>(canvas).detached, isFalse);
      t.widget<SessionPage>(canvas).onWorkspace!();
      await t.pump();
      await t.tap(find.text('显示远控窗口').first);
      await t.pump();
      await t.pump();
      expect(opens, 2);
      expect(canvas, findsOneWidget);
      expect(d.sid, 'live');
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'initial measured size accompanies open and fit only follows a new aspect ratio',
    (t) async {
      final calls = <MethodCall>[];
      final d = await launch(t, (call) async {
        calls.add(call);
        return call.method == 'open' ? 42 : null;
      });
      void size(int width, int height) {
        d.stats = {
          'hud': {'width': width, 'height': height},
        };
        d.changed();
      }

      size(1920, 1080);
      connect(d, 'wide');
      await t.idle();
      final args = calls.single.arguments as Map;
      expect(
        [args['sid'], args['width'], args['height']],
        ['wide', 1920, 1080],
      );
      size(3840, 2160);
      await t.idle();
      size(1600, 1200);
      await t.idle();
      size(1600, 1200);
      await t.idle();
      expect(calls.map((c) => c.method), ['open', 'fit']);
      expect(calls.last.arguments, {
        'sid': 'wide',
        'width': 1600,
        'height': 1200,
      });
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
