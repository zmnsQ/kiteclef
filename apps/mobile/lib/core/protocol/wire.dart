import 'dart:convert';
import 'dart:math';

import 'contract.g.dart';

typedef Json = Map<String, dynamic>;
final _random = Random.secure();
final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
bool validDeviceId(String id) => _uuid.hasMatch(id);
String hexBytes(List<int> bytes) => bytes.map((n) => n.toRadixString(16).padLeft(2, '0')).join();
String newId() {
  final b = List.generate(16, (_) => _random.nextInt(256));
  b[6] = (b[6] & 15) | 64;
  b[8] = (b[8] & 63) | 128;
  final s = hexBytes(b);
  return '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-${s.substring(16, 20)}-${s.substring(20)}';
}

String wireTime(DateTime time) => '${time.toUtc().toIso8601String().split('.').first}Z';
String raw64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
List<int> readRaw64(String raw, int length) {
  final bytes = base64Url.decode(base64Url.normalize(raw));
  if (bytes.length != length || raw64(bytes) != raw) {
    throw const FormatException('Invalid base64url encoding');
  }
  return bytes;
}

void _checkUnicode(String value) {
  for (var i = 0; i < value.length; i++) {
    final u = value.codeUnitAt(i);
    if (u < 0xd800 || u > 0xdfff) continue;
    if (u > 0xdbff || ++i >= value.length) throw const FormatException('Invalid Unicode');
    final low = value.codeUnitAt(i);
    if (low < 0xdc00 || low > 0xdfff) throw const FormatException('Invalid Unicode');
  }
}

/// RFC 8785 canonical JSON. The Dart VM uses shortest-roundtrip binary64
/// digits, with the same fixed/scientific notation cutoffs as ECMAScript.
String canonicalJson(dynamic value) {
  if (value is Map<String, dynamic>) {
    final keys = value.keys.toList()..sort();
    return '{${keys.map((k) => '${canonicalJson(k)}:${canonicalJson(value[k])}').join(',')}}';
  }
  if (value is List) return '[${value.map(canonicalJson).join(',')}]';
  if (value is String) {
    _checkUnicode(value);
    return jsonEncode(value);
  }
  if (value is num) {
    // RFC 8785 uses the IEEE 754 binary64 data model.
    final n = value.toDouble();
    if (!n.isFinite) throw const FormatException('Non-finite number');
    if (n == 0) return '0';
    final s = n.toString();
    return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
  }
  if (value == null || value is bool) return jsonEncode(value);
  throw const FormatException('Invalid JSON value');
}

/// Dart's built-in parser accepts duplicate keys. Scan string tokens in the
/// already-valid document before trusting a peer signature or response.
Json decodeWire(String raw) {
  final parsed = jsonDecode(raw);
  if (parsed is! Json) throw const FormatException('Expected JSON object');
  final objects = <Set<String>>[];
  for (var i = 0; i < raw.length; i++) {
    final c = raw.codeUnitAt(i);
    if (c == 123) {
      objects.add({});
      continue;
    }
    if (c == 125) {
      objects.removeLast();
      continue;
    }
    if (c != 34) continue;
    final start = i++;
    while (raw.codeUnitAt(i) != 34) {
      if (raw.codeUnitAt(i) == 92) i++;
      i++;
    }
    final token = jsonDecode(raw.substring(start, i + 1)) as String;
    _checkUnicode(token);
    var next = i + 1;
    while (next < raw.length && raw.codeUnitAt(next) <= 32) {
      next++;
    }
    if (next < raw.length && raw.codeUnitAt(next) == 58 && !objects.last.add(token)) {
      throw const FormatException('Duplicate JSON member');
    }
  }
  return parsed;
}

final _shapes = wireShapes.map((name, raw) => MapEntry(name, jsonDecode(raw) as Json));
final _patterns = <String, RegExp>{};
void validateShape(String name, dynamic value) => _check(_shapes[name]!, value);

/// A newer control plane may advertise additional instance metadata.
void validateInstanceResponse(Json value) =>
    _check(_shapes['Instance']!, value, allowUnknown: true);

Never _invalid() => throw const FormatException('Invalid protocol message');
void _check(Json s, dynamic v, {bool allowUnknown = false}) {
  final ref = s[r'$ref'] as String?;
  if (ref != null) {
    _check(_shapes[ref.split('/').last]!, v, allowUnknown: allowUnknown);
    return;
  }
  if (s.containsKey('const') && s['const'] != v) _invalid();
  if (s['enum'] is List && !(s['enum'] as List).contains(v)) _invalid();
  switch (s['type']) {
    case 'object':
      if (v is! Json) _invalid();
      final props = s['properties'] as Json;
      if ((s['required'] as List? ?? []).any((k) => !v.containsKey(k))) _invalid();
      for (final entry in v.entries) {
        final prop = props[entry.key];
        if (prop == null) {
          if (!allowUnknown && s['additionalProperties'] == false) _invalid();
        } else {
          _check(prop as Json, entry.value, allowUnknown: allowUnknown);
        }
      }
    case 'array':
      if (v is! List ||
          v.length < (s['minItems'] ?? 0) ||
          v.length > (s['maxItems'] ?? 2147483647)) {
        _invalid();
      }
      for (final entry in v) {
        _check(s['items'], entry, allowUnknown: allowUnknown);
      }
      if (s['uniqueItems'] == true && v.map(canonicalJson).toSet().length != v.length) _invalid();
      if (s['contains'] != null && !v.contains(s['contains']['const'])) _invalid();
    case 'string':
      if (v is! String ||
          v.runes.length < (s['minLength'] ?? 0) ||
          v.runes.length > (s['maxLength'] ?? 2147483647)) {
        _invalid();
      }
      if (s['pattern'] case final String pattern) {
        if (!_patterns.putIfAbsent(pattern, () => RegExp(pattern)).hasMatch(v)) _invalid();
        if (pattern.endsWith('Z\$') &&
            (DateTime.tryParse(v) == null || wireTime(DateTime.parse(v)) != v)) {
          _invalid();
        }
      }
    case 'integer':
    case 'number':
      if (v is! num ||
          !v.isFinite ||
          (s['type'] == 'integer' && v is! int) ||
          v < (s['minimum'] ?? -double.infinity) ||
          v > (s['maximum'] ?? double.infinity)) {
        _invalid();
      }
    case 'boolean':
      if (v is! bool) _invalid();
  }
}

void validateSignal(Json f) {
  final shape = signalShapes[f['type']];
  if (shape == null || f['v'] != 1 || !validDeviceId(f['id'] as String? ?? '')) _invalid();
  final (payload, serverFrom, serverTo, session) = shape;
  final signed = !serverFrom && !serverTo;
  final keys = {
    'v',
    'id',
    'type',
    'from',
    'to',
    'payload',
    if (session) ...['sid', 'generation'],
    if (signed) ...['sig', 'key_version'],
  };
  if (f.keys.length != keys.length || !keys.containsAll(f.keys)) _invalid();
  if (serverFrom ? f['from'] != 'server' : !validDeviceId(f['from'] as String? ?? '')) _invalid();
  if (serverTo ? f['to'] != 'server' : !validDeviceId(f['to'] as String? ?? '')) _invalid();
  if (session && (!validDeviceId(f['sid'] as String? ?? '') || !_positive(f['generation']))) {
    _invalid();
  }
  if (const {'session.invite', 'session.accept', 'session.reject'}.contains(f['type']) &&
      f['generation'] != 1) {
    _invalid();
  }
  if (signed) {
    if (!_positive(f['key_version'])) _invalid();
    readRaw64(f['sig'] as String, 64);
  }
  validateShape(payload, f['payload']);
}

bool _positive(dynamic n) => n is int && n >= 1 && n <= 2147483647;

class ProtocolException implements Exception {
  const ProtocolException(this.code, {this.status, this.requestId, this.retryAfterMs});
  final String code;
  final int? status, retryAfterMs;
  final String? requestId;
  @override
  String toString() => code;
}
