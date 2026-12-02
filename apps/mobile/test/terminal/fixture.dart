import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:remote_mobile/terminal/terminal_transport.dart';

class FixtureTransport extends FakeTerminalPort {
  FixtureTransport({this.available = true});
  @override
  bool available;
  final output = StreamController<TerminalOutput>.broadcast(sync: true);
  final link = StreamController<bool>.broadcast(sync: true);
  final tabs = <String, TerminalTab>{};
  final attached = <String>{};
  final calls = <String>[];
  final writes = <(String, Uint8List)>[];
  Completer<void>? pendingWrite;
  bool rejectWrite = false;
  int numbers = 0;

  @override
  Stream<bool> get availability => link.stream;
  @override
  Stream<TerminalOutput> get events => output.stream;

  void online(bool value) {
    available = value;
    if (!value) attached.clear();
    link.add(value);
  }

  TerminalTab add([String? name]) {
    final number = ++numbers;
    final id = 'tab-$number';
    return tabs[id] = TerminalTab(
      id: id,
      number: number,
      title: name ?? '终端 $number',
      shell: '/bin/zsh',
      cwd: '/Users/demo',
      cols: 80,
      rows: 24,
      attached: false,
      uptimeMs: 65000,
      state: 'running',
      firstSeq: 0,
      nextSeq: 0,
    );
  }

  TerminalTab update(
    String id, {
    String? title,
    String? state,
    int? code,
    int? cols,
    int? rows,
  }) {
    final old = tabs[id]!;
    return tabs[id] = TerminalTab(
      id: old.id,
      number: old.number,
      title: title ?? old.title,
      shell: old.shell,
      cwd: old.cwd,
      cols: cols ?? old.cols,
      rows: rows ?? old.rows,
      attached: attached.contains(id),
      uptimeMs: old.uptimeMs,
      state: state ?? old.state,
      exitCode: code ?? old.exitCode,
      firstSeq: 0,
      nextSeq: 0,
    );
  }

  void bytes(String id, int seq, List<int> value, {bool truncated = false}) {
    output.add(
      TerminalOutput(
        id: id,
        seq: seq,
        bytes: Uint8List.fromList(value),
        truncated: truncated,
      ),
    );
  }

  void text(String id, int seq, String value) =>
      bytes(id, seq, utf8.encode(value));

  @override
  Future<List<TerminalTab>> list() async {
    calls.add('list');
    return tabs.values.toList();
  }

  @override
  Future<TerminalTab> open({
    String? title,
    String? cwd,
    int cols = 80,
    int rows = 24,
  }) async {
    calls.add('open');
    return add(title);
  }

  @override
  Future<TerminalTab> attach(String termId, {int? sinceSeq}) async {
    calls.add('attach $termId $sinceSeq');
    attached.add(termId);
    return update(termId);
  }

  @override
  Future<void> write(String termId, Uint8List data) async {
    if (!available || !attached.contains(termId)) throw StateError('offline');
    writes.add((termId, data));
    if (rejectWrite) throw StateError('ack failed');
    await pendingWrite?.future;
  }

  @override
  Future<TerminalTab> resize(String termId, int cols, int rows) async {
    calls.add('resize $termId $cols $rows');
    return update(termId, cols: cols, rows: rows);
  }

  @override
  Future<TerminalTab> rename(String termId, String title) async {
    calls.add('rename $termId $title');
    return update(termId, title: title);
  }

  @override
  Future<TerminalTab> status(String termId) async {
    calls.add('status $termId');
    return tabs[termId]!;
  }

  @override
  Future<void> detach(String termId) async {
    calls.add('detach $termId');
    attached.remove(termId);
  }

  @override
  Future<void> closeTab(String termId) async {
    calls.add('close $termId');
    tabs.remove(termId);
    attached.remove(termId);
  }

  @override
  void dispose() {
    unawaited(output.close());
    unawaited(link.close());
  }
}

/// The remaining methods are for the owner of the RTC channel.
abstract class FakeTerminalPort implements TerminalTransport {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
