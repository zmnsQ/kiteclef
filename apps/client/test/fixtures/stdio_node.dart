import 'dart:convert';
import 'dart:io';

void main() async {
  stdout.encoding = utf8;
  stderr.encoding = utf8;
  Map<String, dynamic>? pending;
  void reply(Map<String, dynamic> m) => stdout.writeln(
    jsonEncode({'jsonrpc': '2.0', 'id': m['id'], 'result': m['params']}),
  );
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final m = jsonDecode(line) as Map<String, dynamic>;
    switch (m['method']) {
      case 'one':
        pending = m;
      case 'two':
        stderr.writeln('node diagnostics');
        reply(m);
        reply(pending!);
        stdout.writeln(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'presence',
            'params': {'name': '设备 ✓'},
          }),
        );
      case 'fail':
        stdout.writeln(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': m['id'],
            'error': {
              'message': 'denied',
              'data': {'code': 'FORBIDDEN'},
            },
          }),
        );
      case 'eof':
        return;
    }
  }
}
