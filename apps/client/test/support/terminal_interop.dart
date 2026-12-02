import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'feature_calls.dart';

typedef TerminalEvent = Future<Map<String, dynamic>> Function(
  String name, [
  bool Function(Map<String, dynamic>)? predicate,
]);

/// Exercises the real host PTY backend on two real, approved RTC peers.
Future<void> exerciseTerminal(
  FeatureRpc host,
  FeatureRpc viewer,
  TerminalEvent viewerEvent,
) async {
  final a = await viewer('terminal.open', {
    'title': '实机终端',
    'cols': 90,
    'rows': 29,
  });
  final id = a['term']['term_id'] as String;
  final second = await viewer('terminal.open', {'title': '空白'});
  final other = second['term']['term_id'] as String;
  try {
    expect(a['term']['shell'], isNot('demo'));
    expect((a['term']['shell'] as String).isNotEmpty, isTrue);
    final listed = (await viewer('terminal.list'))['tabs'] as List;
    expect(listed.map((t) => t['term_id']), containsAllInOrder([id, other]));
    expect((await host('terminal.overview'))['mode'], 'pty');
    await expectLater(host('terminal.open'), throwsA(anything));
    await expectLater(viewer('terminal.open', {'cwd': '/'}), throwsA(anything));
    await expectLater(
      viewer('terminal.open', {'command': 'anything'}),
      throwsA(anything),
    );
    final statusBefore = await viewer('terminal.status', {'term_id': id});
    final aheadSeq = (statusBefore['term']['next_seq'] as int) + 4096;
    await expectLater(
      viewer('terminal.attach', {'term_id': id, 'since_seq': aheadSeq}),
      throwsA(anything),
    );
    const marker = 'KITECLEF_REAL_PTY_42';
    final cmd = 'printf "KITECLEF_REAL_PTY_%s\\n" "\$((21*2))"\r';
    final input = {'term_id': id, 'data': base64Encode(utf8.encode(cmd))};
    await expectLater(viewer('terminal.data', input), throwsA(anything));
    await viewer('terminal.attach', {'term_id': id, 'since_seq': 0});
    await viewer('terminal.data', input);

    Future<int> waitForMarker({int startSeq = 0}) async {
      final bytes = <int>[];
      var expectedSeq = startSeq;
      for (var i = 0; i < 64; i++) {
        final chunk = await viewerEvent(
          'terminal.output',
          // A detached terminal may still have queued live events. Replay must
          // resume from the requested byte, even when those events arrive first.
          (e) => e['term_id'] == id && e['seq'] == expectedSeq,
        );
        expect(chunk['truncated'], false);
        final decoded = base64Decode(chunk['data'] as String);
        expectedSeq = (chunk['seq'] as int) + decoded.length;
        bytes.addAll(decoded);
        if (utf8.decode(bytes, allowMalformed: true).contains(marker)) {
          return expectedSeq;
        }
      }
      fail('real PTY output never emitted $marker');
    }

    final afterCmdSeq = await waitForMarker(startSeq: 0);
    await viewer('terminal.detach', {'term_id': id});
    final detached = await viewer('terminal.status', {'term_id': id});
    expect(detached['term']['attached'], false);
    expect(detached['term']['next_seq'], greaterThanOrEqualTo(afterCmdSeq));
    expect((await host('terminal.overview'))['attached'], 0);
    await expectLater(viewer('terminal.data', input), throwsA(anything));
    await viewer('terminal.attach', {'term_id': id, 'since_seq': 0});
    await waitForMarker(startSeq: 0);
    final renamed = await viewer('terminal.rename', {
      'term_id': id,
      'title': '工作终端',
    });
    expect(renamed['term']['title'], '工作终端');
    final resized = await viewer('terminal.resize', {
      'term_id': id,
      'cols': 120,
      'rows': 38,
    });
    expect(resized['term']['cols'], 120);
    expect(resized['term']['rows'], 38);
    final untouched = await viewer('terminal.status', {'term_id': other});
    expect(untouched['term']['attached'], false);
  } finally {
    await viewer('terminal.close', {'term_id': id});
    await viewer('terminal.close', {'term_id': other});
  }
  await viewerEvent('terminal.end', (e) => e['term_id'] == id);
  await expectLater(
    viewer('terminal.status', {'term_id': id}),
    throwsA(anything),
  );
}

Future<String> seedTerminal(FeatureRpc viewer) async {
  final term = (await viewer('terminal.open', {'title': '待恢复的持久终端'}))['term'];
  final id = term['term_id'] as String;
  await viewer('terminal.attach', {'term_id': id});
  await viewer('terminal.detach', {'term_id': id});
  return id;
}

/// Caller opens a separate signed session with a freshly approved terminal scope.
Future<void> checkTerminalResume(
  FeatureRpc viewer,
  String priorId, {
  required bool retained,
}) async {
  final list = (await viewer('terminal.list'))['tabs'] as List;
  expect(list.any((t) => t['term_id'] == priorId), retained);
  if (retained) {
    final restored = await viewer('terminal.attach', {
      'term_id': priorId,
      'since_seq': 0,
    });
    expect(restored['term']['title'], '待恢复的持久终端');
    await viewer('terminal.close', {'term_id': priorId});
  } else {
    await expectLater(
      viewer('terminal.attach', {'term_id': priorId}),
      throwsA(anything),
    );
  }
}
