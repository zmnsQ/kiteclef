import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'layout.dart';

typedef LoadConfig = Future<LayoutJson> Function();
typedef SaveConfig =
    Future<void> Function(int revision, LayoutJson preferences);

class LayoutEditor extends StatefulWidget {
  const LayoutEditor({
    super.key,
    required this.initial,
    this.loadConfig,
    this.saveConfig,
    this.saveLocal,
  });
  final LayoutBook initial;
  final LoadConfig? loadConfig;
  final SaveConfig? saveConfig;
  final Future<void> Function(String)? saveLocal;

  @override
  State<LayoutEditor> createState() => _LayoutEditorState();
}

class _LayoutEditorState extends State<LayoutEditor> {
  late LayoutBook book = widget.initial;
  late String? selected = book.active?.keys.firstOrNull?.id;
  bool busy = false;

  KeyLayout? get layout => book.active;
  OverlayKey? get keyItem =>
      layout?.keys.where((k) => k.id == selected).firstOrNull;
  void _replace(OverlayKey key) => setState(() {
    book = book.replace(
      layout!.withKeys([
        for (final old in layout!.keys)
          if (old.id == key.id) key else old,
      ]),
    );
    selected = key.id;
  });

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
      );
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await task();
    } catch (error) {
      _message('操作未完成 · ${error.toString()}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void selectBook(LayoutBook next) => setState(() {
    book = next;
    selected = next.active?.keys.firstOrNull?.id;
  });

  Future<void> _menu(String action) async {
    switch (action) {
      case 'export':
        await Clipboard.setData(ClipboardData(text: jsonEncode(book.json())));
        _message('已将键位方案复制到剪贴板');
      case 'import':
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        if (!mounted) return;
        final imported = LayoutBook.decode(data?.text ?? '');
        if (await _confirm(
          '导入键位方案',
          '用剪贴板中的 ${imported.layouts.length} 个方案替换当前草稿？',
        )) {
          selectBook(imported);
        }
      case 'pull':
        final cloud = await widget.loadConfig!();
        final gaming = (cloud['preferences'] as LayoutJson)['gaming'];
        if (gaming == null) {
          _message('云端还没有键位方案');
          return;
        }
        final next = LayoutBook.parse(gaming);
        if (await _confirm(
          '载入云端方案',
          '将载入 ${next.layouts.length} 个方案。当前草稿可先导出备份。',
        )) {
          selectBook(next);
        }
      case 'push':
        final active = layout;
        if (active == null) return;
        final cloud = await widget.loadConfig!();
        final prefs = Map<String, dynamic>.from(cloud['preferences'] as Map);
        final existing = prefs['gaming'] == null
            ? const LayoutBook([], '')
            : LayoutBook.parse(prefs['gaming']);
        final next = existing.replace(active);
        if (next.layouts.length > 16) {
          throw const FormatException('云端最多可保存 16 个方案');
        }
        if (existing.layouts.any((l) => l.id == active.id) &&
            !await _confirm('更新云端方案', '将更新“${active.name}”的按键和位置，并保留其他方案。')) {
          return;
        }
        prefs['gaming'] = next.json();
        await widget.saveConfig!(cloud['revision'] as int, prefs);
        _message('键位、大小、透明度与外观已同步');
      case 'finish':
        await widget.saveLocal?.call(jsonEncode(book.json()));
        if (mounted) Navigator.pop(context, book);
    }
  }

  Future<bool> _confirm(String title, String message) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _editMapping() async {
    final key = keyItem;
    if (key == null) return;
    String name = key.label, code = key.usage.toString();
    String? error;
    final result = await showDialog<OverlayKey>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
          title: const Text('映射键位'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                initialValue: name,
                maxLength: 12,
                decoration: const InputDecoration(labelText: '按键名称'),
                onChanged: (v) => name = v,
              ),
              TextFormField(
                initialValue: code,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: 'USB HID 键码（4–231）',
                  errorText: error,
                ),
                onChanged: (v) => code = v,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final usage = int.tryParse(code);
                if (usage == null ||
                    usage < 4 ||
                    usage > 231 ||
                    name.trim().isEmpty) {
                  refresh(() => error = '请输入有效名称与键码');
                  return;
                }
                Navigator.pop(
                  dialog,
                  key.copy(label: name.trim(), usage: usage),
                );
              },
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    if (result != null && mounted) _replace(result);
  }

  void _add() {
    final current = layout ?? const KeyLayout('mobile-custom', '自定义', []);
    if (current.keys.length >= 32) {
      _message('每个方案最多 32 个按键');
      return;
    }
    final key = OverlayKey(newKeyId(), '按键', 44, .5, .5);
    setState(() {
      book = book.replace(current.withKeys([...current.keys, key]));
      selected = key.id;
    });
  }

  Widget _canvas() => LayoutBuilder(
    builder: (context, box) {
      final w = box.maxWidth, h = box.maxHeight;
      return ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: Stack(
          children: [
            Positioned.fill(child: CustomPaint(painter: _Grid())),
            for (final k in layout?.keys ?? <OverlayKey>[]) _editorKey(k, w, h),
          ],
        ),
      );
    },
  );

  Widget _editorKey(OverlayKey k, double w, double h) {
    final d = math.min(k.size, math.min(w, h));
    final travelX = math.max(1.0, w - d), travelY = math.max(1.0, h - d);
    return Positioned(
      key: ValueKey(k.id),
      left: k.x * travelX,
      top: k.y * travelY,
      width: d,
      height: d,
      child: GestureDetector(
        key: ValueKey('edit-${k.id}'),
        onTap: () => setState(() => selected = k.id),
        onPanStart: (_) => setState(() => selected = k.id),
        onPanUpdate: (event) {
          final live = layout!.keys.firstWhere((item) => item.id == k.id);
          _replace(
            live.copy(
              x: live.x + event.delta.dx / travelX,
              y: live.y + event.delta.dy / travelY,
            ),
          );
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: k.shape == 'key' ? BoxShape.rectangle : BoxShape.circle,
            borderRadius: k.shape == 'key' ? BorderRadius.circular(12) : null,
            color: Color(0xff884b44).withValues(alpha: k.opacity),
            border: Border.all(
              width: k.id == selected ? 3 : 1,
              color: k.id == selected
                  ? const Color(0xffffb29d)
                  : Colors.white54,
            ),
          ),
          child: Center(
            child: Container(
              alignment: Alignment.center,
              width: k.shape == 'stick' ? d * .72 : d,
              height: k.shape == 'stick' ? d * .72 : d,
              decoration: k.shape == 'stick'
                  ? BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white54),
                      color: Colors.white12,
                    )
                  : null,
              child: Text(
                k.label,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _controls() {
    final key = keyItem;
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      children: [
        DropdownButton<String>(
          isExpanded: true,
          value: layout?.id,
          hint: const Text('选择模板'),
          items: [
            for (final item in [
              ...book.layouts,
              ...LayoutBook.presets.where(
                (p) => !book.layouts.any((l) => l.id == p.id),
              ),
            ])
              DropdownMenuItem(
                value: item.id,
                child: Text(item.name, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (id) {
            if (id == null) return;
            if (book.layouts.any((l) => l.id == id)) {
              selectBook(book.select(id));
            } else if (book.layouts.length < 16) {
              selectBook(
                book.replace(LayoutBook.presets.firstWhere((p) => p.id == id)),
              );
            } else {
              _message('最多可保存 16 个方案');
            }
          },
        ),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _add,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('加按键'),
              ),
            ),
            IconButton(
              tooltip: '移除按键',
              onPressed: key == null
                  ? null
                  : () {
                      selectBook(
                        book.replace(
                          layout!.withKeys(
                            layout!.keys.where((k) => k.id != key.id).toList(),
                          ),
                        ),
                      );
                    },
              icon: const Icon(Icons.remove_circle_outline, size: 19),
            ),
          ],
        ),
        if (key != null) ...[
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            title: Text(key.label),
            subtitle: Text('HID ${key.usage}'),
            trailing: const Icon(Icons.edit_outlined, size: 18),
            onTap: _editMapping,
          ),
          DropdownButton<String>(
            value: key.shape,
            isExpanded: true,
            items: const [
              DropdownMenuItem(value: 'key', child: Text('键帽')),
              DropdownMenuItem(value: 'round', child: Text('圆形')),
              DropdownMenuItem(value: 'stick', child: Text('摇杆帽')),
            ],
            onChanged: (v) {
              if (v != null) _replace(key.copy(shape: v));
            },
          ),
          Text(
            '大小  ${key.size.round()} dp',
            style: const TextStyle(fontSize: 12),
          ),
          Slider(
            value: key.size,
            min: OverlayKey.minSize,
            max: OverlayKey.maxSize,
            onChanged: (v) => _replace(key.copy(size: v)),
          ),
          Text(
            '透明度  ${(key.opacity * 100).round()}%',
            style: const TextStyle(fontSize: 12),
          ),
          Slider(
            value: key.opacity,
            min: .25,
            max: 1,
            onChanged: (v) => _replace(key.copy(opacity: v)),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final landscape = MediaQuery.sizeOf(context).aspectRatio > 1.15;
    return Scaffold(
      backgroundColor: const Color(0xfff8f5f2),
      appBar: AppBar(
        backgroundColor: const Color(0xfff8f5f2),
        title: const Text('键位编辑器'),
        actions: [
          PopupMenuButton<String>(
            enabled: !busy,
            tooltip: '配置菜单',
            onSelected: (a) => _run(() => _menu(a)),
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'export', child: Text('复制配置 JSON')),
              const PopupMenuItem(value: 'import', child: Text('从剪贴板导入')),
              PopupMenuItem(
                value: 'pull',
                enabled: widget.loadConfig != null,
                child: const Text('载入云端方案'),
              ),
              PopupMenuItem(
                value: 'push',
                enabled:
                    widget.loadConfig != null &&
                    widget.saveConfig != null &&
                    layout != null,
                child: const Text('同步当前方案'),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              onPressed: busy ? null : () => _run(() => _menu('finish')),
              child: const Text('应用布局'),
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: AbsorbPointer(
          absorbing: busy,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: landscape
                ? Row(
                    children: [
                      Expanded(child: _canvas()),
                      SizedBox(width: 200, child: _controls()),
                    ],
                  )
                : Column(
                    children: [
                      Expanded(child: _canvas()),
                      SizedBox(height: 230, child: _controls()),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

class _Grid extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xffe7e5e3), BlendMode.src);
    final paint = Paint()..color = const Color(0xffc7c4c6);
    for (double x = 10; x < size.width; x += 18) {
      for (double y = 10; y < size.height; y += 18) {
        canvas.drawCircle(Offset(x, y), 1, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_Grid oldDelegate) => false;
}
