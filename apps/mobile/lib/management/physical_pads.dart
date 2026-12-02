import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/widgets.dart';
import '../core/native/native_bridge.dart';
import '../core/protocol/mobile_client.dart';
import '../session/rtc_session.dart';

typedef RumbleDevice =
    Future<bool> Function(
      String id, {
      required double low,
      required double high,
      required int durationMs,
    });

/// Slots 1–3 are reserved for opt-in physical devices. Slot 0 is owned by the
/// on-screen controller. One ordering queue preserves connect/state/disconnect
/// order even when a device unplugs during a platform-channel write.
class PhysicalPads with WidgetsBindingObserver {
  PhysicalPads(
    this.changed, {
    Stream<Json> Function()? inputs,
    RumbleDevice? rumble,
  }) : _inputs = inputs ?? (() => NativeBridge.gamepadEvents),
       _rumble = rumble ?? NativeBridge.rumbleGamepad {
    WidgetsBinding.instance.addObserver(this);
    final phase = WidgetsBinding.instance.lifecycleState;
    _foreground = phase == null || phase == AppLifecycleState.resumed;
  }
  final VoidCallback changed;
  final Stream<Json> Function() _inputs;
  final RumbleDevice _rumble;
  RtcSession? _room;
  bool _foreground = true, _disposed = false, _sending = false;
  final _active = <String, _Pad>{};
  final _generations = [0, 0, 0, 0];
  StreamSubscription<Json>? _input;
  StreamSubscription<Uint8List>? _feedback;
  Timer? _timer;
  Future<void> _out = Future.value();
  String? error;
  bool _allowed(RtcSession s) =>
      s.ready &&
      !s.ended &&
      !s.host &&
      s.gamepadAvailable &&
      s.grants.contains('input');
  bool get canForward =>
      !_disposed && _foreground && _room != null && _allowed(_room!);
  int? slotOf(String id) => _active[id]?.slot;
  void attach(RtcSession? room) {
    if (identical(room, _room)) return;
    clear();
    _room?.removeListener(_check);
    _room = room;
    if (room == null) return;
    room.addListener(_check);
  }

  void _check() {
    if (!canForward && _active.isNotEmpty) clear();
  }

  void _notify() {
    if (!_disposed) changed();
  }

  Future<void> _ordered(Future<void> Function() op) {
    final result = _out.then((_) => op());
    _out = result.catchError((Object _) {});
    return result;
  }

  Future<void> enable(String id) async {
    final s = _room;
    if (s == null || !canForward) throw StateError('需要已授权输入的手柄通道');
    if (_active.containsKey(id)) return;
    final occupied = _active.values.map((p) => p.slot).toSet();
    final slot = [1, 2, 3].where((i) => !occupied.contains(i)).firstOrNull;
    if (slot == null) throw StateError('最多同时共享三个外接手柄');
    final pad = _Pad(
      id,
      slot,
      _generations[slot] = (_generations[slot] + 1) & 0xffffffff,
    );
    _active[id] = pad;
    error = null;
    try {
      await _ordered(() async {
        if (identical(_room, s) && canForward && _active[id] == pad) {
          await s.sendGamepad(pad.header(0x10, 10).buffer.asUint8List());
          pad.connected = true;
        }
      });
      if (_active[id] != pad || !canForward) return;
      _input ??= _inputs().listen(
        _sample,
        onError: (Object _) {
          error = '手柄输入已中断';
          clear();
        },
      );
      _feedback ??= s.gamepadFeedback.listen(
        _feedbackEvent,
        onError: (Object _) {
          error = '手柄反馈已中断';
          clear();
        },
      );
      _timer ??= Timer.periodic(
        const Duration(milliseconds: 16),
        (_) => _tick(s),
      );
      _notify();
      await _tick(s);
    } catch (_) {
      await disable(id);
      rethrow;
    }
  }

  void _sample(Json sample) {
    final id = sample['id'], p = _active[id];
    if (p == null || !canForward) return;
    if (sample['disconnected'] == true) {
      unawaited(disable(p.id));
      return;
    }
    if (sample['buttons'] != p.latest['buttons']) {
      if (p.buttonChanges.length >= 32) {
        error = '手柄通道拥塞，共享已停止';
        unawaited(disable(p.id));
        return;
      }
      p.buttonChanges.add(sample);
    }
    p.latest = sample;
    p.dirty = true;
  }

  Future<void> _tick(RtcSession s) async {
    if (_sending || !identical(s, _room) || !canForward) return;
    _sending = true;
    try {
      await _ordered(() async {
        for (final p in _active.values.toList()) {
          if (!identical(_room, s) ||
              !canForward ||
              !p.connected ||
              _active[p.id] != p) {
            continue;
          }
          if (!p.dirty && p.heartbeat.elapsedMilliseconds < 240) continue;
          p.dirty = false;
          p.heartbeat
            ..reset()
            ..start();
          final samples = [...p.buttonChanges];
          p.buttonChanges.clear();
          if (samples.isEmpty || !identical(samples.last, p.latest)) {
            samples.add(p.latest);
          }
          for (final sample in samples) {
            if (!canForward || _room != s || _active[p.id] != p) break;
            await s.sendGamepad(p.state(sample));
          }
        }
      });
    } catch (_) {
      error = '手柄转发已中断';
      clear();
    } finally {
      _sending = false;
    }
  }

  void _feedbackEvent(Uint8List packet) {
    if (!canForward ||
        packet.length != 16 ||
        packet[0] != 0x13 ||
        packet[1] < 1 ||
        packet[1] > 3) {
      return;
    }
    final data = ByteData.sublistView(packet),
        p = _active.values.where((v) => v.slot == packet[1]).firstOrNull;
    if (p == null || !p.connected || data.getUint32(2) != p.generation) return;
    final seq = data.getUint32(6), previous = p.lastFeedback;
    if (previous != null && ((seq - previous) & 0xffffffff).toSigned(32) <= 0) {
      return;
    }
    p.lastFeedback = seq;
    final generation = p.generation;
    // Serialize each motor so a late callback cannot overwrite a newer stop.
    p.motor = p.motor.catchError((Object _) {}).then((_) async {
      if (!canForward || _active[p.id]?.generation != generation) return;
      await _rumble(
        p.id,
        low: data.getUint16(10) / 65535,
        high: data.getUint16(12) / 65535,
        durationMs: data.getUint16(14).clamp(0, 5000),
      );
    });
    unawaited(p.motor.catchError((Object _) {}));
  }

  Future<void> disable(String id) async {
    final s = _room, p = _active.remove(id);
    if (p == null) return;
    if (_active.isEmpty) {
      _timer?.cancel();
      _timer = null;
      unawaited(_input?.cancel());
      _input = null;
      unawaited(_feedback?.cancel());
      _feedback = null;
    }
    _notify();
    final stopMotors = p.motor.catchError((Object _) {}).then((_) async {
      try {
        if (!_active.containsKey(id)) {
          await _rumble(id, low: 0, high: 0, durationMs: 0);
        }
      } catch (_) {}
    });
    try {
      await _ordered(() async {
        if (s != null && _allowed(s) && p.connected) {
          await s.sendGamepad(p.header(0x12, 10).buffer.asUint8List());
        }
      });
    } catch (_) {
      error = '手柄连接已中断';
    } finally {
      await stopMotors;
    }
  }

  void clear() {
    for (final id in _active.keys.toList()) {
      unawaited(disable(id));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) clear();
    _notify();
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    attach(null);
  }
}

class _Pad {
  _Pad(this.id, this.slot, this.generation);
  final String id;
  final int slot, generation;
  int sequence = 0;
  final heartbeat = Stopwatch();
  bool dirty = true, connected = false;
  Json latest = {};
  final buttonChanges = <Json>[];
  int? lastFeedback;
  Future<void> motor = Future.value();
  ByteData header(int tag, int length) {
    final d = ByteData(length)
      ..setUint8(0, tag)
      ..setUint8(1, slot)
      ..setUint32(2, generation)
      ..setUint32(6, sequence);
    sequence = (sequence + 1) & 0xffffffff;
    return d;
  }

  Uint8List state(Json sample) {
    final frame = header(0x11, 23), raw = sample['buttons'] as int? ?? 0;
    const masks = [
      0x1000,
      0x2000,
      0x4000,
      0x8000,
      0x100,
      0x200,
      0x20,
      0x10,
      0x40,
      0x80,
    ];
    int buttons = 0;
    for (int i = 0; i < masks.length; i++) {
      if (raw & (1 << i) != 0) buttons |= masks[i];
    }
    frame.setUint16(10, buttons);
    for (final (i, axis) in ['lx', 'ly', 'rx', 'ry'].indexed) {
      var value = (sample[axis] as num?)?.toDouble() ?? 0;
      if (!value.isFinite) value = 0;
      if (axis.endsWith('y')) value = -value;
      frame.setInt16(12 + 2 * i, (value.clamp(-1, 1) * 32767).round());
    }
    for (final (i, axis) in ['lt', 'rt'].indexed) {
      final value = (sample[axis] as num?)?.toDouble() ?? 0;
      frame.setUint8(
        20 + i,
        value.isFinite ? (value.clamp(0, 1) * 255).round() : 0,
      );
    }
    int dpad = (raw >> 10) & 15;
    if ((dpad & 3) == 3) dpad &= ~3;
    if ((dpad & 12) == 12) dpad &= ~12;
    frame.setUint8(22, dpad);
    return frame.buffer.asUint8List();
  }
}
