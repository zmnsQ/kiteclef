// Run this alternate Flutter entry point on a Windows machine with a GPU.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const channel = MethodChannel('dev.remotedesktop/windows-texture');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final texture = ValueNotifier<int?>(null);
  runApp(
    ValueListenableBuilder<int?>(
      valueListenable: texture,
      builder: (_, id, _) =>
          id == null ? const SizedBox.expand() : Texture(textureId: id),
    ),
  );
  try {
    await WidgetsBinding.instance.endOfFrame.timeout(
      const Duration(seconds: 15),
    );
    stdout.writeln('Flutter rendered its first frame.');
    final id = await channel
        .invokeMethod<int>('open')
        .timeout(const Duration(seconds: 8));
    if (id == null) throw StateError('Missing texture ID');
    texture.value = id;
    stdout.writeln('Registered Windows texture.');
    await WidgetsBinding.instance.endOfFrame.timeout(
      const Duration(seconds: 8),
    );
    final args = {'texture_id': id};
    final bytes = Uint8List.fromList(
      List.filled(64 * 64, [
        40,
        150,
        240,
        255,
      ]).expand((pixel) => pixel).toList(),
    );
    await channel.invokeMethod<void>('submitBgra', {
      ...args,
      'width': 64,
      'height': 64,
      'stride': 256,
      'bytes': bytes,
    });
    stdout.writeln('Submitted BGRA frame.');
    final timer = Stopwatch()..start();
    while (true) {
      final stats = await channel.invokeMapMethod<String, Object?>(
        'stats',
        args,
      );
      if ((stats?['acquisitions'] as int? ?? 0) > 0 &&
          stats?['submitted'] == 1) {
        break;
      }
      if (timer.elapsed > const Duration(seconds: 8)) {
        throw StateError('Rasterizer timeout: $stats');
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    try {
      await channel.invokeMethod<void>('submitBgra', {
        ...args,
        'width': 64,
        'height': 64,
        'stride': 1,
        'bytes': bytes,
      });
      throw StateError('Invalid stride accepted');
    } on PlatformException catch (e) {
      if (e.code != 'FRAME') rethrow;
    }
    await channel.invokeMethod<void>('dispose', args);
    stdout.writeln('Windows texture registered, acquired and disposed.');
    exit(0);
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    exit(1);
  }
}
