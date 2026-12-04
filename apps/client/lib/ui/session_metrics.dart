/// The six desktop HUD readings. Node stats supply transport and encoder
/// timings; a connected native decoder is authoritative for its own output.
class SessionMetrics {
  SessionMetrics.from(
    Map<String, dynamic> stats,
    Map<String, dynamic> path, {
    Map<String, dynamic>? native,
  }) {
    final video = stats['video'];
    final wire = stats['hud'];
    dynamic field(String name) => wire is Map ? wire[name] : stats[name];
    dynamic videoField(String name) => wire is Map
        ? wire[name]
        : field(name) ?? (video is Map ? video[name] : null);
    final measuredPath = field('path');
    final badge = wire is Map || measuredPath is String
        ? measuredPath
        : path['badge'];
    route = switch (badge?.toString().toUpperCase()) {
      'LAN' => 'LAN',
      'IPV6' || 'P2P' => 'P2P',
      'RELAY' || 'TURN' => 'Relay',
      _ => '—',
    };
    encode = _duration(videoField('encode_ms'));
    capture = _duration(videoField('capture_delivery_ms'));
    network = _duration(
      wire is Map ? wire['network_ms'] : field('network_ms') ?? path['rtt_ms'],
    );
    decode = _duration(
      native != null ? native['decode_ms'] : videoField('decode_ms'),
    );
    final rate = _sample(native != null ? native['fps'] : videoField('fps'));
    fps = rate == null ? '—' : '${rate.toStringAsFixed(1)} FPS';
    final w = _sample(native != null ? native['width'] : videoField('width'));
    final h = _sample(native != null ? native['height'] : videoField('height'));
    resolution = w != null && h != null && w > 0 && h > 0
        ? '${w.toInt()} × ${h.toInt()}'
        : '—';
  }

  late final String route, capture, encode, network, decode, fps, resolution;

  static num? _sample(dynamic value) =>
      value is num && value.isFinite && value >= 0 ? value : null;

  static String _duration(dynamic value) {
    final sample = _sample(value);
    return sample == null ? '—' : '${sample.toStringAsFixed(1)} ms';
  }
}
