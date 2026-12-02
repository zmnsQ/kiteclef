import 'dart:async';

import 'package:flutter/services.dart';

/// Plays ready Viewer media.pcm packets (48 kHz mono signed PCM) on WASAPI.
/// A new mount of the same session gets a distinct stream identity.
class WindowsAudioOutput {
  WindowsAudioOutput(String sessionId) : _id = '$sessionId/${_nextId++}';

  static const _channel = MethodChannel('dev.remotedesktop/audio');
  static int _nextId = 0;
  final String _id;
  bool _active = false, _muted = true, _closed = false;
  int _inFlight = 0, _transportDroppedFrames = 0;
  String? _transportError;

  Future<void> start({required bool muted}) async {
    if (_closed || _active) return;
    _active = true;
    _muted = muted;
    try {
      await _channel.invokeMethod<void>('start', {
        'stream_id': _id,
        'muted': muted,
      });
    } catch (_) {
      _active = false;
      rethrow;
    }
  }

  void add(Uint8List bytes) {
    if (!_active ||
        _closed ||
        _muted ||
        bytes.isEmpty ||
        bytes.length.isOdd ||
        bytes.length > 11520) {
      return;
    }
    // A slow platform thread must not create a second, unbounded audio queue.
    if (_inFlight >= 3) {
      _transportDroppedFrames += bytes.length ~/ 2;
      return;
    }
    _inFlight++;
    unawaited(_send(bytes));
  }

  Future<void> _send(Uint8List bytes) async {
    try {
      await _channel.invokeMethod<void>('pcm', {
        'stream_id': _id,
        'data': bytes,
      });
    } on PlatformException catch (e) {
      _transportError = e.code;
    } on MissingPluginException {
      _transportError = 'MISSING_PLUGIN';
    } finally {
      _inFlight--;
    }
  }

  Future<void> setMuted(bool value) async {
    if (!_active || _closed || _muted == value) return;
    _muted = value;
    try {
      await _channel.invokeMethod<void>('mute', {
        'stream_id': _id,
        'muted': value,
      });
    } catch (_) {
      // A lost native reply must leave Dart silent until a successful unmute.
      _muted = true;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> stats() async {
    if (!_active || _closed) return {};
    final native = await _channel.invokeMapMethod<String, dynamic>('stats', {
      'stream_id': _id,
    });
    return {
      ...?native,
      'transport_dropped_frames': _transportDroppedFrames,
      if (_transportError != null) 'transport_error': _transportError,
    };
  }

  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    if (!_active) return;
    _active = false;
    await _channel.invokeMethod<void>('stop', {'stream_id': _id});
  }
}
