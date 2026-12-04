import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/ui/session_metrics.dart';

void main() {
  test('a missing negotiated reading stays unknown despite older samples', () {
    final m = SessionMetrics.from(
      {
        'hud': {'path': 'p2p', 'network_ms': 0.0},
        'video': {'fps': 120, 'width': 3840, 'height': 2160},
      },
      {'badge': 'LAN', 'rtt_ms': 17},
    );
    expect(
      [m.route, m.encode, m.network, m.decode, m.fps, m.resolution],
      ['P2P', '—', '0.0 ms', '—', '—', '—'],
    );
    final old = SessionMetrics.from({}, {'badge': 'IPv6', 'rtt_ms': 7.9});
    expect(old.route, 'P2P');
    expect(old.network, '7.9 ms');
    expect(old.encode, '—');
    expect(old.capture, '—');
    final capture = SessionMetrics.from({
      'hud': {'capture_delivery_ms': 3.5, 'encode_ms': 2.9},
    }, {});
    expect(capture.capture, '3.5 ms');
    expect(capture.encode, '2.9 ms');
    expect(old.decode, '—');
    final invalid = SessionMetrics.from({
      'decode_ms': -2,
      'fps': double.nan,
    }, {});
    expect(invalid.decode, '—');
    expect(invalid.fps, '—');
    expect(invalid.route, '—');
  });
}
