import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/workbench/gamepad.dart';
import 'package:remote_mobile/workbench/layout.dart';
import 'package:remote_mobile/workbench/touch.dart';

void main() {
  late List<(String, Map<String, dynamic>)> events;
  late TouchSurface touch;
  setUp(() {
    events = [];
    touch = TouchSurface((t, p) => events.add((t, p)))
      ..size = const Size(400, 300)
      ..video = const Size(800, 400);
  });
  test(
    'direct tap ignores letterbox and sends normalized point before click',
    () {
      touch.down(1, const Offset(190, 8));
      touch.up(1, const Offset(190, 8));
      expect(events, isEmpty);
      touch.down(1, const Offset(200, 150));
      touch.up(1, const Offset(200, 150));
      expect(events.map((e) => e.$1), [
        'input.absolute',
        'input.button',
        'input.button',
      ]);
      expect(events.first.$2, {'x': .5, 'y': .5});
      expect(events.last.$2, {'button': 'left', 'down': false});
    },
  );
  test('drag releases on second finger, cancel and focus loss', () {
    touch.down(1, const Offset(80, 70));
    touch.move(1, const Offset(120, 90));
    touch.down(2, const Offset(240, 110));
    touch.up(1, const Offset(120, 90), cancelled: true);
    touch.reset();
    expect(
      events.where((e) => e.$1 == 'input.button').map((e) => e.$2['down']),
      [true, false],
    );
  });
  test(
    'relative and FPS total motion survives finger lift and rebases on session change',
    () {
      touch.mode = TouchMode.pointer;
      touch.down(1, const Offset(120, 120));
      touch.move(1, const Offset(135, 114));
      touch.up(1, const Offset(135, 114));
      expect(events.last.$2, {'x_total': 30, 'y_total': -12});
      touch.mode = TouchMode.fps;
      touch.down(1, const Offset(150, 120));
      touch.move(1, const Offset(165, 126));
      expect(events.last.$2, {'x_total': 60, 'y_total': 0});
      touch.newSession();
      touch.down(3, const Offset(150, 120));
      touch.move(3, const Offset(165, 126));
      expect(events.last.$2, {'x_total': 30, 'y_total': 12});
    },
  );
  test(
    'pinch zoom consumes both touches and maps the enlarged image correctly',
    () {
      touch.down(1, const Offset(160, 150));
      touch.down(2, const Offset(240, 150));
      touch.move(1, const Offset(120, 150));
      touch.move(2, const Offset(280, 150));
      touch.up(2, const Offset(280, 150));
      touch.up(1, const Offset(120, 150));
      expect(touch.zoom, 2);
      expect(events, isEmpty);
      touch.down(4, const Offset(100, 150));
      touch.up(4, const Offset(100, 150));
      expect(events.first.$2['x'], .375);
    },
  );
  test(
    'parallel two finger movement scrolls with bounded deltas and never clicks',
    () {
      touch.down(1, const Offset(100, 120));
      touch.down(2, const Offset(230, 120));
      touch.move(1, const Offset(100, 145));
      touch.move(2, const Offset(230, 145));
      touch.move(1, const Offset(100, 180));
      touch.move(2, const Offset(230, 180));
      touch.up(2, const Offset(230, 180));
      touch.up(1, const Offset(100, 180));
      expect(events, isNotEmpty);
      expect(events.first.$1, 'input.absolute');
      expect(events.first.$2, {'x': .4125, 'y': .35});
      final wheel = events.skip(1);
      expect(wheel.every((e) => e.$1 == 'input.wheel'), isTrue);
      expect(wheel.map((e) => e.$2['dy'] as int).reduce((a, b) => a + b), -2);
      expect(touch.zoom, 1);
    },
  );
  test(
    'two finger tap opens the context menu exactly once, except after cancellation',
    () {
      for (final cancel in [true, false]) {
        events.clear();
        touch.down(1, const Offset(100, 150));
        touch.down(2, const Offset(140, 150));
        touch.up(1, const Offset(100, 150), cancelled: cancel);
        touch.up(2, const Offset(140, 150));
        expect(
          events.map((e) => e.$1),
          cancel ? [] : ['input.absolute', 'input.button', 'input.button'],
        );
        if (!cancel) expect(events.last.$2, {'button': 'right', 'down': false});
      }
    },
  );
  test('horizontal two finger scroll does not become a transient pinch', () {
    touch.down(1, const Offset(100, 150));
    touch.down(2, const Offset(240, 150));
    touch.move(1, const Offset(130, 150));
    touch.move(2, const Offset(270, 150));
    expect(touch.zoom, 1);
    expect(events.last.$1, 'input.wheel');
    expect(events.last.$2, {'dx': -1, 'dy': 0});
  });
  test(
    'changing sessions mid-drag never sends old button release to new peer',
    () {
      touch.down(1, const Offset(80, 70));
      touch.move(1, const Offset(120, 90));
      events.clear();
      touch.newSession();
      expect(events, isEmpty);
      touch.up(1, const Offset(120, 90));
      expect(events, isEmpty);
    },
  );
  test(
    'gamepad binary state interoperates with rd.gamepad.v1 button and axis layout',
    () {
      final pad = VirtualPad();
      expect(pad.connect(), [0x10, 0, 0, 0, 0, 1, 0, 0, 0, 0]);
      pad.held.addAll(['A', 'L1', 'R2', '↑']);
      pad.left = const Offset(-1, -1);
      final report = ByteData.sublistView(pad.state());
      expect(report.lengthInBytes, 23);
      expect(report.getUint16(10), 0x1100);
      expect(report.getInt16(12), -32767);
      expect(report.getInt16(14), 32767);
      expect(report.getUint8(21), 255);
      expect(report.getUint8(22), 1);
      final rumble = ByteData(16)
        ..setUint8(0, 0x13)
        ..setUint32(2, 1)
        ..setUint32(6, 5)
        ..setUint16(10, 65535)
        ..setUint16(14, 200);
      expect(pad.rumble(rumble.buffer.asUint8List()), 1);
      expect(pad.rumble(rumble.buffer.asUint8List()), 0);
      expect(pad.disconnect()[0], 0x12);
      expect(pad.held, isEmpty);
      expect(pad.connect()[5], 2);
      expect(pad.rumble(rumble.buffer.asUint8List()), 0);
    },
  );
  test(
    'portable layouts preserve presentation and cloud keys match closed v1 schema',
    () {
      final book = LayoutBook.initial;
      final key = book.active!.keys.first.copy(
        size: 77,
        shape: 'stick',
        opacity: .38,
        usage: 41,
      );
      final styled = book.replace(book.active!.withKeys([key]));
      final cloud = LayoutBook.parse(styled.json());
      expect(cloud.active!.keys.first.size, closeTo(77, 1e-8));
      expect(cloud.active!.keys.first.opacity, .38);
      expect(cloud.active!.keys.first.shape, 'stick');
      final base = {'id': 'old', 'label': 'A', 'usage': 4, 'x': .5, 'y': .4};
      final defaults = OverlayKey.parse(base);
      expect(
        (defaults.size, defaults.opacity, defaults.shape),
        (52, .82, 'key'),
      );
      final oldLocal = OverlayKey.parse({...base, 'size': 94, 'opacity': .2});
      expect(oldLocal.size, OverlayKey.maxSize);
      expect(oldLocal.opacity, .25);
      expect(oldLocal.shape, 'round');
      expect(
        () => OverlayKey.parse({...base, 'scale': 1.66}),
        throwsFormatException,
      );
      expect(
        () => OverlayKey.parse({...base, 'shape': 'invalid'}),
        throwsFormatException,
      );
      expect(
        key.json().keys,
        unorderedEquals([
          'id',
          'label',
          'usage',
          'x',
          'y',
          'scale',
          'opacity',
          'shape',
        ]),
      );
      expect(
        () => OverlayKey.parse({...key.json(), 'x': double.nan}),
        throwsFormatException,
      );
      expect(
        () => LayoutBook.parse({
          ...book.json(),
          'layouts': [book.active!.json(), book.active!.json()],
        }),
        throwsFormatException,
      );
      expect(
        () => LayoutBook.parse({...book.json(), 'selected': 'missing'}),
        throwsFormatException,
      );
    },
  );
}
