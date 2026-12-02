// This entry point runs inside an actual FlutterMacOS window. The rasterizer
// reads the same texture as the desktop UI. A private test directory lets the
// Python fixture sample its counters without making a second render surface.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/widgets.dart';
import 'package:remote_desktop/rpc/native_media.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final directory = Directory(Platform.environment['RD_NATIVE_TEST_DIR']!);
  final output = File('${directory.path}/texture.json');
  final temp = File('${output.path}.part');
  final media = await NativeMedia.open();
  if (media == null) throw StateError('缺少 macOS 硬解或纹理');
  // Preserve the user's audio volume. The native mixer still renders each PCM
  // buffer, whose dataPlayedBack callback counts completion at the output.
  await media.setMuted(true);
  runApp(
    ColoredBox(
      color: const Color(0xff101010),
      child: Texture(textureId: media.textureId),
    ),
  );
  Future<void> write(File file, Object value) =>
      file.writeAsString(jsonEncode(value), flush: true).then((_) {});
  final credentials = File('${directory.path}/endpoint.part');
  await write(credentials, media.environment);
  await credentials.rename('${directory.path}/endpoint.json');
  while (!await File('${directory.path}/stop').exists()) {
    if (await File('${directory.path}/unmute').exists()) {
      await media.setMuted(false);
    }
    await write(temp, {
      'build_mode': kReleaseMode ? 'release' : 'debug',
      ...await media.stats(),
    });
    await temp.rename(output.path);
    await Future<void>.delayed(const Duration(milliseconds: 120));
  }
  await media.dispose();
  exit(0);
}
