import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/terminal/terminal_model.dart';
import 'package:remote_mobile/terminal/terminal_transport.dart';
import 'fixture.dart';

Future<void> flush() => Future<void>.delayed(Duration.zero);

void main() {
  late FixtureTransport port;
  late TerminalWorkspaceModel model;
  setUp(() async {
    port = FixtureTransport();
    model = TerminalWorkspaceModel(port);
    await flush();
  });
  tearDown(() {
    model.dispose();
    port.dispose();
  });

  test(
    'dismisses delayed clipboard reads after switching away and back',
    () async {
      await model.create();
      await model.create();
      final clipboard = Completer<String?>();
      final read = model.pasteFrom(() => clipboard.future);
      await model.select('tab-1');
      await model.select('tab-2');
      clipboard.complete('stale');
      await read;
      await flush();
      expect(port.writes, isEmpty);
    },
  );

  test(
    'discovery and restoration never spawn or write; each tab has its own byte cursor',
    () async {
      expect(port.calls, ['list']);
      await model.create();
      final one = model.selected!;
      final bytes = utf8.encode('筝序');
      port.bytes(one.info.id, 0, bytes.sublist(0, 1));
      await model.create();
      final two = model.selected!;
      port.text(two.info.id, 0, 'second');
      port.online(false);
      expect(model.writable, isFalse);
      port.online(true);
      await flush();
      expect(
        port.calls,
        containsAllInOrder(['attach tab-1 1', 'attach tab-2 6']),
      );
      port.bytes(one.info.id, 1, bytes.sublist(1));
      expect(one.screen.buffer.getText(), contains('筝序'));
      expect(two.screen.buffer.getText(), contains('second'));
      expect(port.writes, isEmpty);
      expect(port.calls.where((c) => c == 'open').length, 2);
    },
  );

  test(
    'VT parser spans frames and implements cursor movement, styling, truncation and alternate screen',
    () async {
      await model.create();
      final pane = model.selected!;
      final id = pane.info.id;
      port.text(id, 0, 'abc\r');
      port.text(id, 4, '\x1b[');
      port.text(id, 6, '31mX\x1b[0m');
      expect(pane.screen.buffer.lines[0].getText().trimRight(), 'Xbc');
      expect(
        pane.screen.buffer.lines[0].getForeground(0),
        isNot(pane.screen.buffer.lines[0].getForeground(1)),
      );
      port.text(id, pane.nextByte!, '\x1b[?1049hALT');
      expect(pane.screen.isUsingAltBuffer, isTrue);
      port.text(id, pane.nextByte!, '\x1b[?1049l');
      expect(pane.screen.buffer.lines[0].getText().trimRight(), 'Xbc');
      final old = pane.screen;
      port.bytes(id, 900, [65, 66, 67], truncated: true);
      expect(pane.screen, isNot(same(old)));
      expect(pane.missingHistory, isTrue);
      expect(pane.screen.buffer.lines[0].getText().trimRight(), 'ABC');
      port.bytes(id, 902, [67, 68]);
      expect(pane.screen.buffer.lines[0].getText().trimRight(), 'ABCD');
      port.text(id, pane.nextByte!, '\x1b[6n');
      await flush();
      expect(port.writes, isEmpty);
    },
  );

  test(
    'unacknowledged paste stops after tab change, disconnect or app background',
    () async {
      await model.create();
      await model.create();
      final bytes = 'a' * (terminalDataLimit + 10);
      for (final transition in ['tab', 'offline', 'background']) {
        port.pendingWrite = Completer<void>();
        model.paste(bytes);
        await flush();
        expect(port.writes.single.$2.length, terminalDataLimit);
        switch (transition) {
          case 'tab':
            await model.select('tab-1');
          case 'offline':
            port.online(false);
            port.online(true);
            await flush();
          case 'background':
            model.foreground(false);
            model.foreground(true);
            await flush();
        }
        port.pendingWrite!.complete();
        await flush();
        expect(port.writes.length, 1);
        port.writes.clear();
      }
    },
  );

  test(
    'large paste is serialized, bracketed paste obeys VT mode and failures never resend',
    () async {
      await model.create();
      final pane = model.selected!;
      port.text(pane.info.id, 0, '\x1b[?2004h');
      final input = '键' * 6000;
      model.paste(input);
      await flush();
      expect(
        utf8.decode(port.writes.expand((p) => p.$2).toList()),
        '\x1b[200~$input\x1b[201~',
      );
      expect(
        port.writes
            .map((w) => w.$2.length)
            .every((n) => n <= terminalDataLimit),
        isTrue,
      );
      port.writes.clear();
      port.rejectWrite = true;
      model.paste(input);
      await flush();
      expect(port.writes.length, 1);
      expect(model.problem, contains('未获确认'));
      port.online(false);
      port.online(true);
      await flush();
      expect(port.writes.length, 1);
    },
  );

  test(
    'detach preserves process; natural exit fetches status and blocks input',
    () async {
      await model.create();
      final id = model.selectedId!;
      expect(await model.leave([id], stop: false), isTrue);
      expect(port.tabs.containsKey(id), isTrue);
      expect(port.calls.last, 'detach $id');
      await model.select(id);
      port.update(id, state: 'exited', code: 7);
      port.output.add(TerminalOutput(id: id, ended: true));
      await flush();
      expect(model.selected!.info.exitCode, 7);
      expect(model.writable, isFalse);
      model.selected!.screen.textInput('ignored');
      await flush();
      expect(port.writes, isEmpty);
      await model.leave([id], stop: true);
      expect(port.tabs, isEmpty);
      expect(port.calls.last, 'close $id');
    },
  );
}
