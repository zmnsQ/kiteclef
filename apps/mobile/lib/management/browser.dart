import 'dart:convert';
import 'dart:io';
import '../core/protocol/mobile_client.dart';

const importedFolder = '本机导入';
const receivedFolder = '接收文件';

/// Read-only projection of the account's approved file library. Peer-supplied
/// paths select virtual folders. They are never passed to dart:io.
class SharedLibrary {
  SharedLibrary(this.root);
  final Directory root;
  static const kinds = {
    'directory',
    'file',
    'link',
    'special',
    'unsupported_name',
  };
  static const messageBudget = 60 * 1024;
  static bool safePath(String path, {bool rootAllowed = false}) {
    if (path.isEmpty) return rootAllowed;
    final parts = path.split('/');
    if (parts.length > 128 || utf8.encode(path).length > 4096) return false;
    return parts.every(
      (part) =>
          part.isNotEmpty &&
          !part.startsWith('.') &&
          !part.endsWith('.') &&
          !part.endsWith(' ') &&
          !part.contains(RegExp(r'[\x00-\x1f\x7f\\:*?"<>|]')) &&
          !RegExp(
            r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³])(?:\.|$)',
            caseSensitive: false,
          ).hasMatch(part),
    );
  }

  Future<List<Json>> list(String path, {void Function()? check}) async {
    check?.call();
    if (path.isEmpty) {
      return [
        for (final dir in [importedFolder, receivedFolder])
          {
            'path': dir,
            'kind': 'directory',
            'size': 0,
            'modified_ms': null,
            'readonly': true,
            'mode': null,
          },
      ];
    }
    if (path != importedFolder && path != receivedFolder) {
      throw const FormatException('共享目录不存在');
    }
    final data = <Json>[];
    final names = <String>{};
    if (await root.resolveSymbolicLinks() != root.path) {
      throw StateError('本地文件库不可用');
    }
    check?.call();
    final slots = await root
        .list(followLinks: false)
        .where((e) => e is Directory)
        .cast<Directory>()
        .toList();
    check?.call();
    slots.sort((a, b) => a.path.compareTo(b.path));
    int byteCount = 35;
    for (final slot in slots) {
      check?.call();
      final name = slot.path.split('/').last;
      final isImport = validDeviceId(name);
      if (!isImport && !RegExp(r'^[0-9a-f]{64}$').hasMatch(name)) continue;
      if ((path == importedFolder) != isImport) continue;
      if (await slot.resolveSymbolicLinks() != slot.path) continue;
      check?.call();
      await for (final item in slot.list(followLinks: false)) {
        check?.call();
        if (item is! File || await item.resolveSymbolicLinks() != item.path) {
          continue;
        }
        check?.call();
        final name = item.path.split('/').last;
        if (!safePath(name)) continue;
        final stat = await item.stat();
        check?.call();
        if (stat.type != FileSystemEntityType.file) continue;
        var unique = name;
        for (var i = 2; !names.add(unique); i++) {
          unique = '$name ($i)';
        }
        final entry = <String, dynamic>{
          'path': '$path/$unique',
          'kind': 'file',
          'size': stat.size,
          'modified_ms': stat.modified.millisecondsSinceEpoch,
          'readonly': true,
          'mode': null,
        };
        byteCount += utf8.encode(jsonEncode(entry)).length + 1;
        if (byteCount > messageBudget) throw StateError('此目录超出单次浏览容量');
        data.add(entry);
      }
    }
    data.sort((a, b) => (a['path'] as String).compareTo(b['path']));
    return data;
  }

  static List<Json> readEntries(Json response, String requested) {
    if (response.length != 2 ||
        response['result'] != 'entries' ||
        response['data'] is! List ||
        utf8.encode(jsonEncode(response)).length > messageBudget) {
      throw const FormatException('目录清单无效');
    }
    final result = <Json>[], seen = <String>{};
    for (final entry in response['data'] as List) {
      if (entry is! Json ||
          entry['path'] is! String ||
          !kinds.contains(entry['kind']) ||
          entry['size'] is! int ||
          (entry['size'] as int) < 0 ||
          entry['readonly'] is! bool) {
        throw const FormatException('目录项目无效');
      }
      final path = entry['path'] as String, slash = path.lastIndexOf('/');
      // Only a direct child of the directory we requested can appear here.
      if (!safePath(path) ||
          !seen.add(path) ||
          (slash < 0 ? '' : path.substring(0, slash)) != requested) {
        continue;
      }
      result.add(entry);
    }
    result.sort((a, b) {
      final d =
          (a['kind'] == 'directory' ? 0 : 1) -
          (b['kind'] == 'directory' ? 0 : 1);
      return d != 0 ? d : (a['path'] as String).compareTo(b['path']);
    });
    return result;
  }
}
