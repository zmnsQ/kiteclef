import 'dart:collection';
import 'dart:convert';

enum SessionTrace {
  connecting, connectAccepted, connectFailed, ready, closed,
  signalingLost, nodeExited, inputDegraded, pathSample, nativeOpen,
  nativeOpened, nativeOpenFailed, nativeCloseRequested, nativeFallback,
  seamlessRpc,
}

/// Local, bounded diagnostics; never accept raw payloads or error messages.
class SessionDiagnostics {
  SessionDiagnostics({this.capacity = 256}) : assert(capacity > 0);

  static final local = SessionDiagnostics();
  final int capacity;
  final _entries = Queue<Map<String, Object>>();
  final _clock = Stopwatch()..start();

  static const _reasons = {
    'user', 'peer closed or declined', 'expired', 'unsupported',
    'ice_failed', 'media_capture_failed', 'format_mismatch', 'transport',
    'signaling closed',
    'occupied', 'host_input_permission', 'capability_mismatch',
    'timeout', 'no_view', 'missing_plugin', 'platform_error', 'CLOSED',
    'FORBIDDEN', 'OFFLINE', 'CONFLICT', 'INVALID_MESSAGE', 'UNSUPPORTED',
    'CANCELLED', 'IDENTITY_MISMATCH', 'UNAUTHENTICATED', 'TIMEOUT',
  };

  int get length => _entries.length;
  int elapsedMs() => _clock.elapsedMilliseconds;

  void add(
    SessionTrace event, {
    int? attempt,
    bool? host,
    bool? fusion,
    bool? input,
    bool? wasReady,
    int? elapsed,
    Object? rtt,
    Object? reason,
  }) {
    _entries.addLast({
      't_ms': elapsedMs(),
      'event': event.name,
      if (attempt != null) 'attempt': attempt,
      if (host != null) 'host': host,
      if (fusion != null) 'fusion': fusion,
      if (input != null) 'input': input,
      if (wasReady != null) 'was_ready': wasReady,
      if (elapsed != null && elapsed >= 0) 'elapsed_ms': elapsed,
      if (rtt is num && rtt.isFinite && rtt >= 0 && rtt <= 60000)
        'rtt_ms': rtt.round(),
      if (reason != null)
        'reason': reason is String && _reasons.contains(reason)
            ? reason : 'other',
    });
    while (_entries.length > capacity) {
      _entries.removeFirst();
    }
  }

  String export() => const JsonEncoder.withIndent('  ').convert({
    'format': 'kiteclef-session-trace-v1',
    'events': _entries.toList(growable: false),
  });
}
