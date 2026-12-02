import 'dart:convert';
import 'dart:math';

typedef GamingJson = Map<String, dynamic>;

final _ids = Random.secure();
String gamingId() => List.generate(
  12,
  (_) => _ids.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

String _text(dynamic value, int limit) {
  if (value is! String || value.trim().isEmpty || value.runes.length > limit) {
    throw const FormatException('无效键位配置文本');
  }
  return value;
}

double _coordinate(dynamic value) {
  if (value is! num || !value.isFinite || value < 0 || value > 1) {
    throw const FormatException('键位坐标超出画布');
  }
  return value.toDouble();
}

List<T> _entries<T>(
  dynamic value,
  int limit,
  T Function(GamingJson) from,
  String Function(T) id,
) {
  if (value is! List || value.length > limit) {
    throw const FormatException('配置条目超限');
  }
  final items = value.map((e) {
    if (e is! Map<String, dynamic>) throw const FormatException('无效配置条目');
    return from(e);
  }).toList();
  if (items.map(id).toSet().length != items.length) {
    throw const FormatException('配置 ID 重复');
  }
  return items;
}

class GamingKey {
  const GamingKey(
    this.id,
    this.label,
    this.usage,
    this.x,
    this.y, {
    this.scale = 1,
    this.opacity = .82,
    this.shape = 'key',
  });
  final String id, label, shape;
  final int usage;
  final double x, y, scale, opacity;
  static const shapes = {'key', 'round', 'stick'};
  factory GamingKey.fromJson(GamingJson j) {
    double property(String name, double fallback, double min, double max) {
      if (!j.containsKey(name)) return fallback;
      final value = j[name];
      if (value is! num || !value.isFinite || value < min || value > max) {
        throw FormatException('键位属性超出范围 · $name');
      }
      return value.toDouble();
    }

    final shape = j['shape'] ?? 'key';
    if (shape is! String || !shapes.contains(shape)) {
      throw const FormatException('未知的按键外观');
    }
    final u = j['usage'];
    if (u is! int || u < 4 || u > 231) {
      throw const FormatException('键值超出 HID 范围');
    }
    return GamingKey(
      _text(j['id'], 64),
      _text(j['label'], 12),
      u,
      _coordinate(j['x']),
      _coordinate(j['y']),
      scale: property('scale', 1, .65, 1.65),
      opacity: property('opacity', .82, .25, 1),
      shape: shape,
    );
  }
  GamingKey copy({
    String? label,
    int? usage,
    double? x,
    double? y,
    double? scale,
    double? opacity,
    String? shape,
  }) => GamingKey(
    id,
    label ?? this.label,
    usage ?? this.usage,
    (x ?? this.x).clamp(0.0, 1.0),
    (y ?? this.y).clamp(0.0, 1.0),
    scale: scale ?? this.scale,
    opacity: opacity ?? this.opacity,
    shape: shape ?? this.shape,
  );
  GamingJson toJson() => {
    'id': id,
    'label': label,
    'usage': usage,
    'x': x,
    'y': y,
    'scale': scale,
    'opacity': opacity,
    'shape': shape,
  };
}

class GamingLayout {
  const GamingLayout(this.id, this.name, this.keys);
  final String id, name;
  final List<GamingKey> keys;
  factory GamingLayout.fromJson(GamingJson j) => GamingLayout(
    _text(j['id'], 64),
    _text(j['name'], 32),
    _entries(j['keys'], 32, GamingKey.fromJson, (k) => k.id),
  );
  GamingLayout copy({String? id, String? name, List<GamingKey>? keys}) =>
      GamingLayout(id ?? this.id, name ?? this.name, keys ?? this.keys);
  GamingJson toJson() => {
    'id': id,
    'name': name,
    'keys': keys.map((k) => k.toJson()).toList(),
  };
}

class GamingLibrary {
  const GamingLibrary(this.layouts, this.selected);
  final List<GamingLayout> layouts;
  final String selected;
  GamingLayout get current => layouts.firstWhere((l) => l.id == selected);
  static const initial = GamingLibrary([
    GamingLayout('action', '动作冒险', [
      GamingKey('w', 'W', 26, .20, .51),
      GamingKey('a', 'A', 4, .10, .77),
      GamingKey('s', 'S', 22, .20, .77),
      GamingKey('d', 'D', 7, .30, .77),
      GamingKey('jump', '跳跃', 44, .78, .66, shape: 'stick', scale: 1.22),
      GamingKey('use', '交互', 8, .91, .39, shape: 'round'),
    ]),
    GamingLayout('racing', '竞速驾驶', [
      GamingKey('left', '左转', 80, .12, .77),
      GamingKey('right', '右转', 79, .29, .77),
      GamingKey('brake', '刹车', 81, .70, .75),
      GamingKey('gas', '油门', 82, .85, .55, shape: 'round'),
    ]),
  ], 'action');
  factory GamingLibrary.fromJson(dynamic data) {
    if (data is! Map<String, dynamic> || data['version'] != 1) {
      throw const FormatException('不支持的键位方案格式');
    }
    final layouts = _entries(
      data['layouts'],
      16,
      GamingLayout.fromJson,
      (l) => l.id,
    );
    if (layouts.isEmpty && data['selected'] == '') {
      return const GamingLibrary([], '');
    }
    final selected = _text(data['selected'], 64);
    if (!layouts.any((l) => l.id == selected)) {
      throw const FormatException('当前方案不存在');
    }
    return GamingLibrary(layouts, selected);
  }
  GamingLibrary replace(GamingLayout layout) => GamingLibrary([
    for (final l in layouts)
      if (l.id == layout.id) layout else l,
  ], selected);
  GamingJson toJson() => {
    'version': 1,
    'selected': selected,
    'layouts': layouts.map((l) => l.toJson()).toList(),
  };
  static String _content(GamingLayout? layout) => jsonEncode(layout?.toJson());

  /// Merge against the snapshot originally read. Divergent edits to one layout
  /// keep the remote layout and create a named local copy with a fresh ID.
  static GamingLibrary merge(
    GamingLibrary base,
    GamingLibrary local,
    GamingLibrary remote,
  ) {
    final old = {for (final l in base.layouts) l.id: l};
    final ours = {for (final l in local.layouts) l.id: l};
    final theirs = {for (final l in remote.layouts) l.id: l};
    final merged = Map<String, GamingLayout>.of(theirs);
    String selected = local.selected == base.selected
        ? remote.selected
        : local.selected;
    for (final id in {...old.keys, ...ours.keys}) {
      final a = old[id], b = ours[id], c = theirs[id];
      if (_content(a) == _content(b) || _content(b) == _content(c)) continue;
      if (_content(a) == _content(c)) {
        if (b == null) {
          merged.remove(id);
        } else {
          merged[id] = b;
        }
      } else if (b != null) {
        final copy = b.copy(
          id: gamingId(),
          name: '${String.fromCharCodes(b.name.runes.take(26))}（本地副本）',
        );
        merged[copy.id] = copy;
        if (local.selected == id) selected = copy.id;
      }
    }
    if (merged.length > 16) {
      throw const FormatException('合并后超过 16 个方案，请先导出草稿并调整方案数量');
    }
    return GamingLibrary(
      merged.values.toList(),
      merged.containsKey(selected) ? selected : merged.keys.firstOrNull ?? '',
    );
  }
}
