import 'package:flutter/services.dart';

class NativePeripheral {
  const NativePeripheral({
    required this.id,
    required this.name,
    required this.kind,
  });
  final String id;
  final String name;
  final String kind;
}

/// Native APIs operate on this installation. Transport and peer consent belong
/// to the session layer. A missing bridge never substitutes plaintext storage.
abstract final class NativeBridge {
  static const channel = MethodChannel('rd.mobile/native');
  static const _gamepads = EventChannel('rd.mobile/gamepads');

  static Future<String?> readSecret(String key) =>
      channel.invokeMethod<String>('readSecret', {'key': key});
  static Future<void> writeSecret(String key, String value) =>
      channel.invokeMethod<void>('writeSecret', {'key': key, 'value': value});
  static Future<void> deleteSecret(String key) =>
      channel.invokeMethod<void>('deleteSecret', {'key': key});

  static Future<String> documentsPath() async =>
      (await channel.invokeMethod<String>('documentsPath'))!;
  static Future<String?> pickFile() => channel.invokeMethod<String>('pickFile');
  static Future<bool> exportFile(String path) async =>
      await channel.invokeMethod<bool>('exportFile', {'path': path}) ?? false;
  static Future<bool> requestMicrophone() async =>
      await channel.invokeMethod<bool>('requestMicrophone') ?? false;

  static Future<List<NativePeripheral>> peripherals() async {
    try {
      final rows = await channel.invokeListMethod<Object?>('peripherals');
      return [
        for (final row in rows?.whereType<Map>() ?? <Map>[])
          NativePeripheral(
            id: row['id'] as String,
            name: row['name'] as String,
            kind: row['kind'] as String,
          ),
      ];
    } on MissingPluginException {
      return const [];
    }
  }

  static final Stream<Map<String, dynamic>> gamepadEvents = _gamepads
      .receiveBroadcastStream()
      .map((e) => Map<String, dynamic>.from(e as Map));

  /// Returns false when this specific controller has no usable haptics.
  static Future<bool> rumbleGamepad(
    String id, {
    required double low,
    required double high,
    required int durationMs,
  }) async {
    if (!low.isFinite ||
        !high.isFinite ||
        low < 0 ||
        high < 0 ||
        low > 1 ||
        high > 1 ||
        durationMs < 0 ||
        durationMs > 5000) {
      throw ArgumentError('Invalid controller haptics');
    }
    return await channel.invokeMethod<bool>('rumbleGamepad', {
          'id': id,
          'low': low,
          'high': high,
          'durationMs': durationMs,
        }) ??
        false;
  }

  /// Subscribe before starting. System consent is requested on each new session.
  static final Stream<Uint8List> screenFrames = const EventChannel(
    'rd.mobile/screen',
  ).receiveBroadcastStream().cast<Uint8List>();
  static Future<void> startScreenShare() =>
      channel.invokeMethod<void>('startScreenShare');
  static Future<Uint8List> projectionJpeg(Uint8List frame) async =>
      (await channel.invokeMethod<Uint8List>('projectionJpeg', frame))!;
  static Future<void> stopScreenShare() =>
      channel.invokeMethod<void>('stopScreenShare');

  /// A texture can receive one complete Annex B access unit per call. No
  /// frame is synthesized if the decoder or a display surface is unavailable.
  static Future<int> openVideo({
    required int width,
    required int height,
  }) async {
    if (width < 1 || height < 1 || width > 4096 || height > 4096) {
      throw RangeError('Video dimensions must be in 1…4096');
    }
    return (await channel.invokeMethod<int>('openVideo', {
      'width': width,
      'height': height,
    }))!;
  }

  static Future<bool> pushH264(int textureId, Uint8List unit, int ptsUs) async {
    if (unit.isEmpty || unit.length > 4 * 1024 * 1024) {
      throw ArgumentError('Invalid access unit size');
    }
    return await channel.invokeMethod<bool>('pushH264', {
          'textureId': textureId,
          'bytes': unit,
          'ptsUs': ptsUs,
        }) ??
        false;
  }

  /// 48 kHz signed 16-bit interleaved PCM. Returns false on backpressure.
  static Future<bool> playPcm(Uint8List bytes, {int channels = 2}) async {
    if ((channels != 1 && channels != 2) ||
        bytes.isEmpty ||
        bytes.length > 38400 ||
        bytes.length % (2 * channels) != 0) {
      throw ArgumentError('Invalid PCM frame');
    }
    return await channel.invokeMethod<bool>('playPcm', {
          'bytes': bytes,
          'channels': channels,
        }) ??
        false;
  }

  static Future<void> stopAudio() => channel.invokeMethod<void>('stopAudio');
  static Future<void> closeVideo(int textureId) =>
      channel.invokeMethod<void>('closeVideo', {'textureId': textureId});
}
