import 'dart:math' as math;
import 'dart:ui';

enum TouchMode { direct, pointer, fps }

typedef InputEvent = void Function(String type, Map<String, dynamic> payload);

/// Touch points use logical screen pixels. Absolute input uses normalized video
/// coordinates; relative input uses cumulative physical-frame-pixel motion.
class TouchSurface {
  TouchSurface(this.send);
  final InputEvent send;
  TouchMode mode = TouchMode.direct;
  final _fingers = <int, Offset>{};
  Size size = Size.zero, video = const Size(1920, 1080);
  double zoom = 1;
  Offset pan = Offset.zero, cursor = const Offset(.5, .5);
  Offset _motionTotal = Offset.zero, _start = Offset.zero;
  bool _drag = false, _multi = false, _leftDown = false;
  String? _twoMode;
  Stopwatch? _twoTap;
  final _origins = <int, Offset>{};
  final _twoMoved = <int>{};
  int _twoSamples = 0;
  double _initialSpan = 0, _startZoom = 1;
  Offset _initialCenter = Offset.zero, _lastCenter = Offset.zero;
  Offset _startPan = Offset.zero, _wheelRemainder = Offset.zero;

  Rect get rect {
    if (size.isEmpty || video.isEmpty) return Rect.zero;
    final scale =
        math.min(size.width / video.width, size.height / video.height) * zoom;
    return Rect.fromCenter(
      center: size.center(Offset.zero) + pan,
      width: video.width * scale,
      height: video.height * scale,
    );
  }

  void down(int id, Offset point) {
    if (_fingers.isEmpty && !rect.contains(point)) return;
    _fingers[id] = point;
    _origins[id] = point;
    if (_multi) _twoTap = null;
    if (_fingers.length == 1) {
      _start = point;
      return;
    }
    if (_fingers.length == 2 && !_multi) {
      _multi = true;
      _twoTap = _drag ? null : (Stopwatch()..start());
      _release();
      final a = _fingers.values.first, b = _fingers.values.last;
      _initialSpan = (a - b).distance;
      _initialCenter = _lastCenter = (a + b) / 2;
      _startZoom = zoom;
      _startPan = pan;
      _twoMode = null;
      _twoMoved.clear();
      _twoSamples = 0;
      _wheelRemainder = Offset.zero;
    }
  }

  void move(int id, Offset point) {
    final previous = _fingers[id];
    if (previous == null) return;
    _fingers[id] = point;
    if ((point - _origins[id]!).distance > 6) _twoTap = null;
    if (_multi) {
      if (_fingers.length == 2) {
        _twoMoved.add(id);
        _twoSamples++;
        // Pointer events arrive separately. Wait for a pair before deciding
        // whether two fingers moving in parallel are a scroll or a pinch.
        if (_twoMoved.length == 2 || _twoSamples >= 3) _twoFingers();
      }
      return;
    }
    if (!_drag && (point - _start).distance <= 5) return;
    final delta = point - (_drag ? previous : _start);
    if (mode == TouchMode.direct) {
      if (!_drag) {
        _absolute(_start);
        _button(true);
      }
      _absolute(point);
    } else {
      final bounds = rect;
      if (bounds.isEmpty) return;
      final px = Offset(
        delta.dx * video.width / bounds.width,
        delta.dy * video.height / bounds.height,
      );
      _motionTotal += px;
      send('input.motion', {
        'x_total': _motionTotal.dx.round(),
        'y_total': _motionTotal.dy.round(),
      });
      if (mode == TouchMode.pointer) {
        cursor = Offset(
          (cursor.dx + px.dx / video.width).clamp(0, 1),
          (cursor.dy + px.dy / video.height).clamp(0, 1),
        );
      }
    }
    _drag = true;
  }

  void _twoFingers() {
    final a = _fingers.values.first, b = _fingers.values.last;
    final center = (a + b) / 2, span = (a - b).distance;
    final spread = (span - _initialSpan).abs();
    final shift = (center - _initialCenter).distance;
    if (_twoMode == null && (spread >= 14 || shift >= 12)) {
      _twoMode = spread > shift * 1.4 ? 'zoom' : 'scroll';
      if (_twoMode == 'scroll' && mode == TouchMode.direct) {
        _absolute(_initialCenter);
      }
    }
    if (_twoMode == 'zoom' && _initialSpan > 1) {
      zoom = (_startZoom * span / _initialSpan).clamp(1, 4);
      final origin = size.center(Offset.zero);
      final candidate =
          center -
          origin -
          (_initialCenter - origin - _startPan) * (zoom / _startZoom);
      final bound = rect.size;
      final maxX = math.max(0.0, (bound.width - size.width) / 2);
      final maxY = math.max(0.0, (bound.height - size.height) / 2);
      pan = Offset(
        candidate.dx.clamp(-maxX, maxX),
        candidate.dy.clamp(-maxY, maxY),
      );
    }
    if (_twoMode == 'scroll') {
      _wheelRemainder += (_lastCenter - center) / 24;
      final dx = _wheelRemainder.dx.truncate().clamp(-120, 120);
      final dy = _wheelRemainder.dy.truncate().clamp(-120, 120);
      if (dx != 0 || dy != 0) {
        send('input.wheel', {'dx': dx, 'dy': dy});
        _wheelRemainder -= Offset(dx.toDouble(), dy.toDouble());
      }
    }
    if (_twoMode != null) _lastCenter = center;
  }

  void _absolute(Offset point) {
    final bounds = rect;
    if (bounds.isEmpty) return;
    final x = ((point.dx - bounds.left) / bounds.width).clamp(0.0, 1.0);
    final y = ((point.dy - bounds.top) / bounds.height).clamp(0.0, 1.0);
    send('input.absolute', {'x': x, 'y': y});
    cursor = Offset(x, y);
  }

  void _button(bool down) {
    _leftDown = down;
    send('input.button', {'button': 'left', 'down': down});
  }

  void _release() {
    if (_leftDown) _button(false);
  }

  void up(int id, Offset point, {bool cancelled = false}) {
    if (!_fingers.containsKey(id)) return;
    if (cancelled || (point - _origins[id]!).distance > 6) _twoTap = null;
    if (!_multi && !cancelled && !_drag && rect.contains(point)) {
      if (mode == TouchMode.direct) _absolute(point);
      _button(true);
    }
    _release();
    _origins.remove(id);
    _fingers.remove(id);
    if (_fingers.isEmpty) {
      final tap = _twoTap;
      if (_multi &&
          _twoMode == null &&
          tap != null &&
          tap.elapsed < const Duration(milliseconds: 400)) {
        if (mode == TouchMode.direct) _absolute(_initialCenter);
        send('input.button', {'button': 'right', 'down': true});
        send('input.button', {'button': 'right', 'down': false});
      }
      _twoTap = null;
      _drag = _multi = false;
      _twoMode = null;
    }
  }

  void reset() {
    _release();
    _fingers.clear();
    _origins.clear();
    _twoTap = null;
    _drag = _multi = false;
    _twoMode = null;
  }

  void discardContacts() {
    // The previous grant ended; release events must not reach a different peer.
    _leftDown = false;
    reset();
  }

  void newSession() {
    discardContacts();
    _motionTotal = Offset.zero;
    cursor = const Offset(.5, .5);
    zoom = 1;
    pan = Offset.zero;
  }
}
