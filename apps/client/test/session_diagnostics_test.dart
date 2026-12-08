import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import '../lib/state/session_diagnostics.dart';

void main() {
  test('keeps recent records, filters raw errors and validates metrics', () {
    final log = SessionDiagnostics(capacity: 2);
    log.add(SessionTrace.connecting);
    log.add(SessionTrace.closed, reason: 'ice_failed', rtt: 12.2);
    log.add(SessionTrace.connectFailed,
        reason: 'secret text at 192.168.1.22', rtt: double.infinity);

    final json = jsonDecode(log.export()) as Map<String, dynamic>;
    final events = json['events'] as List;
    expect(events, hasLength(2));
    expect(events[0]['reason'], 'ice_failed');
    expect(events[0]['rtt_ms'], 12);
    expect(events[1]['reason'], 'other');
    expect(events[1].containsKey('rtt_ms'), isFalse);
    expect(log.export(), isNot(contains('192.168.1.22')));
  });
}
