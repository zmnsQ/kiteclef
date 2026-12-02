typedef DisplayMode = ({int width, int height, int fps});

const streamSizes = [(1920, 1080), (2560, 1440), (3840, 2160)];
const streamRates = [30, 60, 90, 120, 144, 240];
const legacyDisplayPresets = {
  (width: 1920, height: 1080, fps: 30): 'smooth',
  (width: 1920, height: 1080, fps: 60): 'hd',
  (width: 2560, height: 1440, fps: 60): 'qhd',
  (width: 3840, height: 2160, fps: 60): 'uhd',
};

bool isStreamMode(DisplayMode mode) =>
    streamSizes.contains((mode.width, mode.height)) &&
    streamRates.contains(mode.fps) &&
    (mode.width < 3840 || mode.fps <= 144);

List<DisplayMode> displayModes(dynamic values, {bool streaming = false}) {
  final modes = <DisplayMode>{};
  if (values is List) {
    for (final v in values.whereType<Map>()) {
      final w = v['width'], h = v['height'], f = v['fps'] ?? v['refresh_hz'];
      if (w is! int || h is! int || f is! int || w < 1 || h < 1 || f < 1) {
        continue;
      }
      final m = (width: w, height: h, fps: f);
      if (!streaming || isStreamMode(m)) modes.add(m);
    }
  }
  return modes.toList()..sort((a, b) {
    final width = a.width.compareTo(b.width);
    if (width != 0) return width;
    final height = a.height.compareTo(b.height);
    return height != 0 ? height : a.fps.compareTo(b.fps);
  });
}

String streamSizeName((int, int) dimensions) => switch (dimensions) {
  (1920, 1080) => '1080p · 1920 × 1080',
  (2560, 1440) => '2K · 2560 × 1440',
  (3840, 2160) => '4K · 3840 × 2160',
  _ => '${dimensions.$1} × ${dimensions.$2}',
};

DisplayMode? parseQualityPreference(Object? raw) {
  final legacy = legacyDisplayPresets.entries
      .where((e) => e.value == raw)
      .firstOrNull;
  if (legacy != null) return legacy.key;
  if (raw is! String || raw.length < 4) return null;
  final size = switch (raw.substring(0, 3)) {
    'fhd' => (1920, 1080),
    'qhd' => (2560, 1440),
    'uhd' => (3840, 2160),
    _ => (0, 0),
  };
  final mode = (
    width: size.$1,
    height: size.$2,
    fps: int.tryParse(raw.substring(3)) ?? 0,
  );
  return isStreamMode(mode) ? mode : null;
}

String qualityPreference(DisplayMode mode) =>
    legacyDisplayPresets[mode] ??
    '${mode.width == 3840
        ? 'uhd'
        : mode.width == 2560
        ? 'qhd'
        : 'fhd'}${mode.fps}';
