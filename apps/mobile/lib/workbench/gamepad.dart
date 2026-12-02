import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:material_ui/material_ui.dart';

/// Wire format shared with crates/gamepad. Slot zero is the virtual controller.
class VirtualPad {
  int generation = 0, sequence = 0;
  int? feedbackSeq;
  bool connected = false;
  final held = <String>{};
  Offset left = Offset.zero, right = Offset.zero;
  static const bits = {
    'A': 0x1000,
    'B': 0x2000,
    'X': 0x4000,
    'Y': 0x8000,
    'L1': 0x100,
    'R1': 0x200,
  };
  static const directions = {'↑': 1, '↓': 2, '←': 4, '→': 8};
  static const keyboard = {
    'A': 44,
    'B': 41,
    'X': 8,
    'Y': 21,
    'L1': 20,
    'L2': 225,
    'R1': 9,
    'R2': 224,
    '↑': 82,
    '↓': 81,
    '←': 80,
    '→': 79,
  };

  Uint8List connect() {
    clear();
    connected = true;
    generation = (generation + 1) & 0xffffffff;
    sequence = 0;
    feedbackSeq = null;
    return _header(0x10, 10).buffer.asUint8List();
  }

  ByteData _header(int tag, int length) {
    final data = ByteData(length)
      ..setUint8(0, tag)
      ..setUint8(1, 0)
      ..setUint32(2, generation)
      ..setUint32(6, sequence);
    sequence = (sequence + 1) & 0xffffffff;
    return data;
  }

  Uint8List state() {
    final data = _header(0x11, 23);
    int buttons = 0, dpad = 0;
    for (final key in held) {
      buttons |= bits[key] ?? 0;
      dpad |= directions[key] ?? 0;
    }
    data.setUint16(10, buttons);
    final values = [left.dx, -left.dy, right.dx, -right.dy];
    for (var i = 0; i < 4; i++) {
      data.setInt16(12 + 2 * i, (values[i].clamp(-1, 1) * 32767).round());
    }
    data
      ..setUint8(20, held.contains('L2') ? 255 : 0)
      ..setUint8(21, held.contains('R2') ? 255 : 0)
      ..setUint8(22, dpad);
    return data.buffer.asUint8List();
  }

  Uint8List disconnect() {
    connected = false;
    clear();
    return _header(0x12, 10).buffer.asUint8List();
  }

  void clear() {
    held.clear();
    left = right = Offset.zero;
  }

  double rumble(Uint8List bytes) {
    if (!connected || bytes.length != 16 || bytes[0] != 0x13 || bytes[1] != 0) {
      return 0;
    }
    final data = ByteData.sublistView(bytes);
    final seq = data.getUint32(6);
    if (data.getUint32(2) != generation ||
        (feedbackSeq != null &&
            ((seq - feedbackSeq!) & 0xffffffff).toSigned(32) <= 0)) {
      return 0;
    }
    feedbackSeq = seq;
    if (data.getUint16(14) == 0) return 0;
    return math.max(data.getUint16(10), data.getUint16(12)) / 65535;
  }

  Set<int> get mappedKeys => {
    for (final k in held)
      if (keyboard[k] != null) keyboard[k]!,
    if (left.dx < -.3) 4,
    if (left.dx > .3) 7,
    if (left.dy < -.3) 26,
    if (left.dy > .3) 22,
    if (right.dx < -.3) 80,
    if (right.dx > .3) 79,
    if (right.dy < -.3) 82,
    if (right.dy > .3) 81,
  };
}

class GamepadOverlay extends StatelessWidget {
  const GamepadOverlay({
    super.key,
    required this.pad,
    required this.onButton,
    required this.onStick,
  });
  final VirtualPad pad;
  final void Function(String, bool) onButton;
  final void Function(bool, Offset) onStick;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final w = box.maxWidth, h = box.maxHeight;
      final unit = math.min(1.0, math.min(w / 680, h / 250));
      final button = 42 * unit, stick = 87 * unit;
      Widget at(
        double x,
        double y,
        double width,
        double height,
        Widget child,
      ) => Positioned(
        left: (w - width) * x,
        top: (h - height) * y,
        width: width,
        height: height,
        child: child,
      );
      Widget key(String name, double x, double y, {bool shoulder = false}) =>
          at(
            x,
            y,
            shoulder ? 56 * unit : button,
            shoulder ? 32 * unit : button,
            PadButton(
              key: ValueKey('pad-$name'),
              name: name,
              pressed: pad.held.contains(name),
              onChange: (down) => onButton(name, down),
              shoulder: shoulder,
            ),
          );
      return Stack(
        children: [
          key('L2', .015, .02, shoulder: true),
          key('L1', .11, .02, shoulder: true),
          key('R1', .89, .02, shoulder: true),
          key('R2', .985, .02, shoulder: true),
          at(
            .05,
            .72,
            stick,
            stick,
            _Stick(
              key: const Key('stick-left'),
              position: pad.left,
              onChange: (v) => onStick(true, v),
            ),
          ),
          at(
            .74,
            .91,
            stick,
            stick,
            _Stick(
              key: const Key('stick-right'),
              position: pad.right,
              onChange: (v) => onStick(false, v),
            ),
          ),
          for (final (name, dx, dy) in [
            ('↑', 0, -1),
            ('↓', 0, 1),
            ('←', -1, 0),
            ('→', 1, 0),
          ])
            key(name, .265 + dx * button / w, .50 + dy * button / h),
          for (final (name, dx, dy) in [
            ('Y', 0, -1),
            ('A', 0, 1),
            ('X', -1, 0),
            ('B', 1, 0),
          ])
            key(name, .91 + dx * button / w, .49 + dy * button / h),
        ],
      );
    },
  );
}

class PadButton extends StatefulWidget {
  const PadButton({
    super.key,
    required this.name,
    required this.pressed,
    required this.onChange,
    this.shoulder = false,
    this.shape = 'round',
    this.opacity = .76,
  });
  final String name, shape;
  final bool pressed, shoulder;
  final double opacity;
  final ValueChanged<bool> onChange;
  @override
  State<PadButton> createState() => _PadButtonState();
}

class _PadButtonState extends State<PadButton> {
  final fingers = <int>{};
  void down(PointerDownEvent e) {
    if (fingers.add(e.pointer) && fingers.length == 1) widget.onChange(true);
  }

  void up(PointerEvent e) {
    if (fingers.remove(e.pointer) && fingers.isEmpty) widget.onChange(false);
  }

  Widget _legend() {
    final arrow = switch (widget.name) {
      '↑' => Icons.keyboard_arrow_up_rounded,
      '↓' => Icons.keyboard_arrow_down_rounded,
      '←' => Icons.keyboard_arrow_left_rounded,
      '→' => Icons.keyboard_arrow_right_rounded,
      _ => null,
    };
    final ink = widget.pressed
        ? const Color(0xff392021)
        : switch (widget.name) {
            'A' => const Color(0xffc5f8ce),
            'B' => const Color(0xffffcab9),
            'X' => const Color(0xffc4e5fb),
            'Y' => const Color(0xfff6e4ae),
            _ => Colors.white,
          };
    return arrow != null
        ? Icon(arrow, color: ink, size: 22)
        : Text(
            widget.name,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: ink,
              fontWeight: FontWeight.w700,
              fontSize: widget.shoulder ? 12 : 15,
            ),
          );
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: widget.name,
    button: true,
    onTap: () {
      widget.onChange(true);
      widget.onChange(false);
    },
    child: Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: down,
      onPointerUp: up,
      onPointerCancel: up,
      child: AnimatedScale(
        scale: widget.pressed ? 0.91 : 1,
        duration: const Duration(milliseconds: 90),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(
            widget.shoulder || widget.shape == 'key' ? 12 : 80,
          ),
          child: BackdropFilter.grouped(
            filter: ui.ImageFilter.blur(sigmaX: 6, sigmaY: 6),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 110),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(
                  widget.shoulder || widget.shape == 'key' ? 12 : 80,
                ),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: widget.pressed
                      ? [
                          const Color(
                            0xffffe6dd,
                          ).withValues(alpha: widget.opacity),
                          const Color(
                            0xffd99887,
                          ).withValues(alpha: widget.opacity),
                        ]
                      : [
                          const Color(
                            0xffa5a3ad,
                          ).withValues(alpha: widget.opacity * .66),
                          const Color(
                            0xff303037,
                          ).withValues(alpha: widget.opacity),
                        ],
                ),
                border: Border.all(
                  color: widget.pressed
                      ? Colors.white
                      : const Color(0x99d4cdd1),
                ),
              ),
              child: Center(
                child: widget.shape == 'stick'
                    ? FractionallySizedBox(
                        widthFactor: .72,
                        heightFactor: .72,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white38),
                            color: Colors.white10,
                          ),
                          child: Center(child: _legend()),
                        ),
                      )
                    : _legend(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _Stick extends StatefulWidget {
  const _Stick({super.key, required this.position, required this.onChange});
  final Offset position;
  final ValueChanged<Offset> onChange;
  @override
  State<_Stick> createState() => _StickState();
}

class _StickState extends State<_Stick> {
  int? finger;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final radius = box.maxWidth / 2;
      void update(PointerEvent event) {
        var p = (event.localPosition - Offset(radius, radius)) / (radius * .72);
        if (p.distance > 1) p = p / p.distance;
        widget.onChange(p);
      }

      void end(PointerEvent e) {
        if (finger == e.pointer) {
          finger = null;
          widget.onChange(Offset.zero);
        }
      }

      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (finger == null) {
            finger = e.pointer;
            update(e);
          }
        },
        onPointerMove: (e) {
          if (finger == e.pointer) update(e);
        },
        onPointerUp: end,
        onPointerCancel: end,
        child: ClipOval(
          child: BackdropFilter.grouped(
            filter: ui.ImageFilter.blur(sigmaX: 7, sigmaY: 7),
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const RadialGradient(
                  colors: [
                    Color(0x447d7b88),
                    Color(0x5551515e),
                    Color(0x8865606c),
                  ],
                  stops: [0, .84, 1],
                ),
                border: Border.all(color: const Color(0x88e8e2e4)),
              ),
              child: Center(
                child: Transform.translate(
                  offset: widget.position * radius * .53,
                  child: Container(
                    width: radius * .88,
                    height: radius * .88,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xe7d4c7c9), Color(0xcc705c61)],
                      ),
                      border: Border.all(color: const Color(0xbbfff1ed)),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(
                            0xffffb5a0,
                          ).withValues(alpha: widget.position.distance * .34),
                          blurRadius: 11,
                        ),
                      ],
                    ),
                    child: const Center(
                      child: Icon(
                        Icons.drag_indicator_rounded,
                        size: 14,
                        color: Colors.white70,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
