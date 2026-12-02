import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../rpc/node_rpc_client.dart';

/// Device nicknames are private to this installation, server, and account.
class DeviceNames {
  DeviceNames(NodeConfig config)
    : directory = Directory(
        '${config.identityDirectory}/device-names/${_digest([config.server.trim(), config.email.trim().toLowerCase()])}',
      );
  final Directory directory;
  static String _digest(List<String> parts) =>
      sha256.convert(utf8.encode(jsonEncode(parts))).toString();
  File _file(String id) => File('${directory.path}/${_digest([id])}.json');

  Map<String, String> read(Iterable<String> ids) {
    final names = <String, String>{};
    try {
      if (!directory.existsSync()) return names;
    } on FileSystemException {
      return names;
    }
    for (final id in ids) {
      try {
        final file = _file(id);
        if (file.existsSync()) {
          final name = jsonDecode(file.readAsStringSync());
          if (name is String && name.trim().isNotEmpty && name.length <= 64) {
            names[id] = name;
          }
        }
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
    return names;
  }

  Future<void> set(String id, String name) async {
    final file = _file(id);
    await directory.create(recursive: true);
    final staged = await Directory('${directory.path}/.rename-').createTemp();
    try {
      final draft = File('${staged.path}/name.json');
      await draft.writeAsString(jsonEncode(name), flush: true);
      await draft.rename(file.path);
    } finally {
      await staged.delete(recursive: true);
    }
  }
}
