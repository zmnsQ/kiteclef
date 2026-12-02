import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/terminal/terminal_transport.dart';

void main() {
  test(
    'Dart requests match a Rust Connection and replay its ANSI output',
    () async {
      // Captured from crates/terminal::protocol::Connection with a PTY child
      // that prints one fixed ANSI line. Only its temporary binary path was
      // normalized. Each request is compared before delivering the Rust reply.
      final transcript =
          (jsonDecode(
                    File('test/terminal/rust_vectors.json').readAsStringSync(),
                  )
                  as List)
              .iterator;
      late final TerminalTransport client;
      client = TerminalTransport(
        authorized: () => true,
        sendWire: (wire) async {
          expect(transcript.moveNext(), isTrue);
          final row = transcript.current as Map;
          expect(jsonDecode(wire), equals(row['request']));
          client.receive(jsonEncode(row['response']));
        },
      )..setConnected(true);
      addTearDown(client.dispose);
      final tab = await client.open(title: 'Build', cwd: '/');
      await client.attach(tab.id, sinceSeq: 0);
      expect(transcript.moveNext(), isTrue);
      final output = client.events.first;
      client.receive(jsonEncode(transcript.current['event']));
      expect(
        utf8.decode((await output).bytes),
        contains('\x1b[32mKiteclef\x1b[0m'),
      );
      expect((await client.rename(tab.id, 'Build logs')).title, 'Build logs');
      expect((await client.resize(tab.id, 72, 30)).rows, 30);
      await client.write(tab.id, Uint8List.fromList([120]));
      await client.detach(tab.id);
      expect((await client.list()).single.attached, isFalse);
      expect((await client.status(tab.id)).state, 'running');
      await client.closeTab(tab.id);
      expect(transcript.moveNext(), isFalse);
    },
  );
}
