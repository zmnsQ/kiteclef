import 'dart:convert';
import 'dart:math';

typedef LayoutJson = Map<String, dynamic>;

class OverlayKey {
  const OverlayKey(
    this.id,
    this.label,
    this.usage,
    this.x,
    this.y, {
    this.size = 52,
    this.opacity = .82,
    this.shape = 'key',
  });

  static const baseSize = 52.0,
      minSize = baseSize * .65,
      maxSize = baseSize * 1.65;
  static const shapes = {'key', 'round', 'stick'};
  final String id, label, shape;
  final int usage;
  final double x, y, size, opacity;

  OverlayKey copy({
    String? label,
    int? usage,
    double? x,
    double? y,
    double? size,
    double? opacity,
    String? shape,
  }) => OverlayKey(
    id,
    label ?? this.label,
    usage ?? this.usage,
    (x ?? this.x).clamp(0, 1),
    (y ?? this.y).clamp(0, 1),
    size: size ?? this.size,
    opacity: opacity ?? this.opacity,
    shape: shape ?? this.shape,
  );

  LayoutJson json() => {
    'id': id,
    'label': label,
    'usage': usage,
    'x': x,
    'y': y,
    'scale': (size / baseSize).clamp(.65, 1.65),
    'opacity': opacity,
    'shape': shape,
  };

  static OverlayKey parse(LayoutJson j) {
    final usage = j['usage'];
    if (usage is! int || usage < 4 || usage > 231) {
      throw const FormatException('HID 键码须在 4 到 231 之间');
    }
    final legacy = !j.containsKey('scale') && j.containsKey('size');
    final shape = j['shape'] ?? (legacy ? 'round' : 'key');
    if (shape is! String || !shapes.contains(shape)) {
      throw const FormatException('未知的按键外观');
    }
    return OverlayKey(
      _text(j['id'], 64),
      _text(j['label'], 12),
      usage,
      _num(j['x'], 0, 1),
      _num(j['y'], 0, 1),
      size: legacy
          ? _num(j['size'], 32, 94).clamp(minSize, maxSize)
          : (j.containsKey('scale') ? _num(j['scale'], .65, 1.65) : 1) *
                baseSize,
      opacity: j.containsKey('opacity')
          ? _num(j['opacity'], legacy ? .2 : .25, 1).clamp(.25, 1)
          : .82,
      shape: shape,
    );
  }
}

String _text(Object? value, int limit) {
  if (value is String &&
      value.trim().isNotEmpty &&
      value.runes.length <= limit) {
    return value;
  }
  throw const FormatException('方案名称或按键名称无效');
}

double _num(Object? value, double min, double max) {
  if (value is num && value.isFinite && value >= min && value <= max) {
    return value.toDouble();
  }
  throw const FormatException('按键位置、大小或透明度超出范围');
}

List<T> _list<T>(Object? value, int limit, T Function(LayoutJson) parse) {
  if (value is! List || value.length > limit) {
    throw const FormatException('方案或按键数量超限');
  }
  final ids = <String>{};
  return value.map((e) {
    if (e is! LayoutJson || !ids.add(_text(e['id'], 64))) {
      throw const FormatException('配置 ID 冲突');
    }
    return parse(e);
  }).toList();
}

class KeyLayout {
  const KeyLayout(this.id, this.name, this.keys);
  final String id, name;
  final List<OverlayKey> keys;

  static KeyLayout parse(LayoutJson j) => KeyLayout(
    _text(j['id'], 64),
    _text(j['name'], 32),
    _list(j['keys'], 32, OverlayKey.parse),
  );

  KeyLayout withKeys(List<OverlayKey> keys) => KeyLayout(id, name, keys);
  LayoutJson json() => {
    'id': id,
    'name': name,
    'keys': [for (final key in keys) key.json()],
  };
}

const _action = KeyLayout('mobile-action', '动作冒险', [
  OverlayKey('interact', '交互', 8, .71, .57),
  OverlayKey('jump', '跳跃', 44, .86, .70, size: 62),
  OverlayKey('sprint', '冲刺', 225, .18, .72),
]);
const _racing = KeyLayout('mobile-race', '竞速驾驶', [
  OverlayKey('left', '左转', 80, .10, .68),
  OverlayKey('right', '右转', 79, .23, .68),
  OverlayKey('brake', '刹车', 81, .70, .69),
  OverlayKey('gas', '油门', 82, .85, .59, size: 68),
]);
const _fps = KeyLayout('mobile-fps', '战术射击', [
  OverlayKey('reload', '换弹', 21, .76, .52),
  OverlayKey('crouch', '蹲下', 6, .86, .70),
  OverlayKey('jump', '跳跃', 44, .70, .77),
  OverlayKey('walk', '前进', 26, .17, .68),
]);

class LayoutBook {
  const LayoutBook(this.layouts, this.selected);
  static const presets = [_action, _racing, _fps];
  static const initial = LayoutBook(presets, 'mobile-action');
  final List<KeyLayout> layouts;
  final String selected;
  KeyLayout? get active => layouts.where((l) => l.id == selected).firstOrNull;
  LayoutBook select(String id) => LayoutBook(layouts, id);
  LayoutBook replace(KeyLayout entry) => LayoutBook([
    for (final item in layouts)
      if (item.id == entry.id) entry else item,
    if (!layouts.any((item) => item.id == entry.id)) entry,
  ], entry.id);
  LayoutJson json() => {
    'version': 1,
    'selected': selected,
    'layouts': [for (final item in layouts) item.json()],
  };

  static LayoutBook parse(Object? source) {
    if (source is! LayoutJson || source['version'] != 1) {
      throw const FormatException('无法识别键位配置版本');
    }
    final layouts = _list(source['layouts'], 16, KeyLayout.parse);
    final id = source['selected'];
    if (id is! String ||
        !(layouts.isEmpty && id.isEmpty ||
            layouts.any((item) => item.id == id))) {
      throw const FormatException('所选方案不存在');
    }
    return LayoutBook(layouts, id);
  }

  static LayoutBook decode(String data) {
    if (data.length > 256 * 1024) throw const FormatException('配置文件过大');
    return parse(jsonDecode(data));
  }
}

String newKeyId() => List.generate(
  10,
  (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();
final _random = Random.secure();
