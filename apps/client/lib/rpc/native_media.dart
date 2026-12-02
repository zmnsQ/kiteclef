import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One private media listener and engine texture per Viewer process.
class NativeMedia {
  NativeMedia._(this.textureId, this.environment, this._channel);

  static const _macOS = MethodChannel('dev.remotedesktop/native-media');
  static const _windows = MethodChannel('dev.remotedesktop/windows-texture');
  final MethodChannel _channel;
  final int textureId;
  final Map<String, String> environment;
  Future<void>? _disposal;

  static Future<NativeMedia?> open() async {
    final channel = switch (defaultTargetPlatform) {
      TargetPlatform.windows => _windows,
      TargetPlatform.macOS => _macOS,
      _ => null,
    };
    if (channel == null) return null;
    try {
      final reply = await channel.invokeMapMethod<String, dynamic>(
        'open',
        channel == _windows ? {'mode': 'encoded'} : null,
      );
      if (reply == null) return null;
      return NativeMedia._(
        reply['texture_id'] as int,
        Map<String, String>.from(reply['environment'] as Map),
        channel,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<Map<String, dynamic>> stats() async => _disposal != null
      ? {}
      : await _channel.invokeMapMethod<String, dynamic>('stats', {
              'texture_id': textureId,
            }) ??
            {};

  Future<void> setMuted(bool muted) async {
    if (_disposal == null && _channel == _macOS) {
      await _channel.invokeMethod<void>('mute', {
        'texture_id': textureId,
        'muted': muted,
      });
    }
  }

  Future<void> dispose() => _disposal ??= _channel.invokeMethod<void>(
    'dispose',
    {'texture_id': textureId},
  );
}
