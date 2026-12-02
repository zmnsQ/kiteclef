/// Compares SemVer 2.0 releases and GitHub's common v-prefixed tags.
final class ReleaseVersion implements Comparable<ReleaseVersion> {
  ReleaseVersion._(this.text, this._core, this._prerelease);
  final String text;
  final List<BigInt> _core;
  final List<String> _prerelease;

  static final _version = RegExp(
    r'^[vV]?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
    r'(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?'
    r'(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
  );
  static final _numeric = RegExp(r'^[0-9]+$');

  static ReleaseVersion parse(String raw) {
    final text = raw.trim();
    final match = text.length > 256 ? null : _version.firstMatch(text);
    if (match == null) throw const FormatException('版本号格式无效');
    final pre = match[4]?.split('.') ?? const <String>[];
    if (pre.any(
      (p) => p.length > 1 && p.startsWith('0') && _numeric.hasMatch(p),
    )) {
      throw const FormatException('版本号格式无效');
    }
    return ReleaseVersion._(text.replaceFirst(RegExp(r'^[vV]'), ''), [
      for (var i = 1; i <= 3; i++) BigInt.parse(match[i]!),
    ], pre);
  }

  @override
  int compareTo(ReleaseVersion other) {
    for (var i = 0; i < _core.length; i++) {
      final order = _core[i].compareTo(other._core[i]);
      if (order != 0) return order;
    }
    final left = _prerelease, right = other._prerelease;
    if (left.isEmpty != right.isEmpty) return left.isEmpty ? 1 : -1;
    for (var i = 0; i < left.length && i < right.length; i++) {
      final a = left[i], b = right[i];
      if (a == b) continue;
      final na = _numeric.hasMatch(a), nb = _numeric.hasMatch(b);
      if (na != nb) return na ? -1 : 1;
      return na ? BigInt.parse(a).compareTo(BigInt.parse(b)) : a.compareTo(b);
    }
    return left.length.compareTo(right.length);
  }
}
