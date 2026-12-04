import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import '../state/gaming_layout.dart';
import 'design.dart';

class _Draft extends ChangeNotifier {
  void changed() => notifyListeners();
  _Draft(this.account);
  final Object? account;
  GamingLibrary base = GamingLibrary.initial, library = GamingLibrary.initial;
  Obj preferences = {};
  int revision = 0;
  bool loaded = false, conflict = false, busy = false;
  String? error;
  bool get dirty => jsonEncode(base.toJson()) != jsonEncode(library.toJson());
  void accept(Obj reply) {
    final rev = reply['revision'], prefs = reply['preferences'];
    if (rev is! int || rev < 0 || prefs is! Obj) {
      throw const FormatException('云配置响应无效');
    }
    final next = prefs.containsKey('gaming')
        ? GamingLibrary.fromJson(prefs['gaming'])
        : GamingLibrary.initial;
    revision = rev;
    preferences = Map.of(prefs);
    base = library = next;
    loaded = true;
    conflict = false;
    error = null;
  }
}

class GamingPage extends StatefulWidget {
  const GamingPage(this.d, {super.key, this.exportFile});
  final DeskController d;
  final Future<void> Function(String name, String data)? exportFile;
  @override
  State<GamingPage> createState() => _GamingPageState();
}

class _GamingPageState extends State<GamingPage> {
  // Retain unsynced edits when navigating between pages during this login.
  static final drafts = Expando<_Draft>();
  late _Draft draft;
  String? selectedKey;
  GamingLibrary get library => draft.library;
  GamingLayout get layout => library.current;
  GamingKey? get currentKey => library.layouts.isEmpty
      ? null
      : layout.keys.where((k) => k.id == selectedKey).firstOrNull ??
            layout.keys.firstOrNull;
  @override
  void initState() {
    super.initState();
    bind();
  }

  @override
  void didUpdateWidget(GamingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.d != widget.d ||
        !identical(draft.account, widget.d.identity)) {
      draft.removeListener(redraw);
      selectedKey = null;
      bind();
    }
  }

  void bind() {
    final cached = drafts[widget.d];
    draft = cached != null && identical(cached.account, widget.d.identity)
        ? cached
        : (drafts[widget.d] = _Draft(widget.d.identity));
    draft.addListener(redraw);
    if (!draft.loaded && !draft.busy) load();
  }

  @override
  void dispose() {
    draft.removeListener(redraw);
    super.dispose();
  }

  void redraw() {
    if (mounted) setState(() {});
  }

  Future<void> load() async {
    final state = draft, controller = widget.d;
    if (state.busy || !identical(state.account, controller.identity)) return;
    state.busy = true;
    state.error = null;
    state.changed();
    try {
      final reply = await controller.call('config.get');
      if (identical(state.account, controller.identity)) state.accept(reply);
    } catch (e) {
      state.error = '读取云配置失败 · $e';
    } finally {
      state.busy = false;
      state.changed();
    }
  }

  Future<void> save({bool merge = false}) async {
    final state = draft, controller = widget.d;
    if (state.busy ||
        !state.loaded ||
        !identical(state.account, controller.identity)) {
      return;
    }
    state.busy = true;
    state.error = null;
    state.changed();
    try {
      var lib = state.library,
          prefs = state.preferences,
          revision = state.revision;
      if (merge) {
        final remote = _Draft(state.account)
          ..accept(await controller.call('config.get'));
        if (!identical(state.account, controller.identity)) return;
        lib = GamingLibrary.merge(state.base, lib, remote.library);
        prefs = remote.preferences;
        revision = remote.revision;
      }
      final reply = await controller.call('config.put', {
        'expected_revision': revision,
        'preferences': {...prefs, 'gaming': lib.toJson()},
      });
      if (identical(state.account, controller.identity)) state.accept(reply);
    } catch (e) {
      if (e is RpcFailure && e.code == 'CONFLICT') {
        state.conflict = true;
        state.error = '云端修订已变化。已保留本地草稿。合并时，同一方案的两种修改将分别保存。';
      } else {
        state.error = '保存失败，草稿已保留 · $e';
      }
    } finally {
      state.busy = false;
      state.changed();
    }
  }

  void update(GamingLibrary next) {
    if (!draft.loaded || draft.busy) return;
    setState(() {
      draft.library = next;
      if (!draft.conflict) draft.error = null;
    });
  }

  void modify(GamingLayout l) => update(library.replace(l));
  void editKey(GamingKey key) => modify(
    layout.copy(
      keys: [
        for (final k in layout.keys)
          if (k.id == key.id) key else k,
      ],
    ),
  );
  Future<bool> confirm(String title, String content, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: Text(content),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> newLayout({bool rename = false, bool copy = false}) async {
    if (!rename && library.layouts.length >= 16) {
      message(context, '最多保存 16 个方案', kind: NoticeKind.warning);
      return;
    }
    final value = await showDialog<String>(
      context: context,
      builder: (c) => _NameDialog(
        title: rename
            ? '重命名方案'
            : copy
            ? '复制方案'
            : '新建方案',
        initial: rename
            ? layout.name
            : copy
            ? '${String.fromCharCodes(layout.name.runes.take(28))} 副本'
            : '',
      ),
    );
    if (!mounted || value == null) return;
    if (rename) {
      modify(layout.copy(name: value));
      return;
    }
    final l = GamingLayout(gamingId(), value, copy ? List.of(layout.keys) : []);
    selectedKey = null;
    update(GamingLibrary([...library.layouts, l], l.id));
  }

  Future<void> removeLayout() async {
    if (!await confirm('删除方案？', '将从当前草稿移除“${layout.name}”。保存后同步到其他设备。', '删除') ||
        !mounted) {
      return;
    }
    final kept = library.layouts.where((l) => l.id != layout.id).toList();
    selectedKey = null;
    update(GamingLibrary(kept, kept.firstOrNull?.id ?? ''));
  }

  Future<void> keyDialog([GamingKey? existing]) async {
    if (existing == null && layout.keys.length >= 32) {
      message(context, '每个方案最多 32 个键', kind: NoticeKind.warning);
      return;
    }
    final next = await showDialog<GamingKey>(
      context: context,
      builder: (c) => _KeyDialog(existing),
    );
    if (!mounted || next == null) return;
    selectedKey = next.id;
    if (existing == null) {
      modify(layout.copy(keys: [...layout.keys, next]));
    } else {
      editKey(next);
    }
  }

  Future<void> export() async {
    final text = const JsonEncoder.withIndent('  ').convert(library.toJson());
    const name = 'remote-desktop-keymaps.json';
    try {
      if (widget.exportFile case final write?) {
        await write(name, text);
      } else {
        final target = await getSaveLocation(
          suggestedName: name,
          acceptedTypeGroups: [
            const XTypeGroup(
              label: 'JSON',
              extensions: ['json'],
              uniformTypeIdentifiers: ['public.json'],
            ),
          ],
        );
        if (target == null) return;
        await XFile.fromData(
          Uint8List.fromList(utf8.encode(text)),
          mimeType: 'application/json',
          name: name,
        ).saveTo(target.path);
      }
      if (mounted) message(context, '已导出键位方案', kind: NoticeKind.success);
    } catch (e) {
      if (mounted) message(context, '导出失败 · $e', kind: NoticeKind.error);
    }
  }

  Future<void> refresh() async {
    if (draft.dirty &&
        (!await confirm('重新载入云端方案？', '当前草稿中的修改将被云端版本替换。', '重新载入') ||
            !mounted)) {
      return;
    }
    await load();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = draft.loaded && !draft.busy;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const PageTitle('游戏与虚拟键位', subtitle: '管理按键方案，在画布上调整位置与映射。'),
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChipLabel(
                draft.busy
                    ? '同步中'
                    : !draft.loaded
                    ? '尚未载入'
                    : draft.conflict
                    ? '版本冲突'
                    : draft.dirty
                    ? '有未保存的修改'
                    : '云端修订 ${draft.revision}',
                color: draft.conflict || draft.dirty ? amber : muted,
              ),
              FilledButton.icon(
                key: const Key('gaming-save'),
                onPressed: enabled && draft.dirty && !draft.conflict
                    ? () => save()
                    : null,
                icon: const Icon(Icons.cloud_upload_outlined, size: 17),
                label: const Text('保存到云端'),
              ),
              OutlinedButton.icon(
                key: const Key('gaming-export'),
                onPressed: enabled ? export : null,
                icon: const Icon(Icons.file_download_outlined, size: 17),
                label: const Text('导出 JSON'),
              ),
              IconButton(
                onPressed: draft.busy ? null : refresh,
                tooltip: '重新载入云端方案',
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          if (draft.error case final error?)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Wrap(
                spacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    error,
                    style: TextStyle(color: draft.conflict ? amber : danger),
                  ),
                  if (draft.conflict)
                    OutlinedButton(
                      key: const Key('gaming-merge'),
                      onPressed: enabled ? () => save(merge: true) : null,
                      child: const Text('合并后保存'),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 18),
          if (!draft.loaded) ...[
            if (draft.busy) const LinearProgressIndicator(),
          ] else
            AbsorbPointer(
              absorbing: !enabled,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  plans(),
                  const SizedBox(height: 12),
                  if (library.layouts.isEmpty)
                    ProductCard(
                      Center(
                        child: TextButton(
                          onPressed: newLayout,
                          child: const Text('创建第一个方案'),
                        ),
                      ),
                    )
                  else
                    LayoutBuilder(
                      builder: (_, b) => b.maxWidth >= 650
                          ? Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(child: editor()),
                                const SizedBox(width: 12),
                                SizedBox(width: 216, child: inspector()),
                              ],
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                editor(),
                                const SizedBox(height: 12),
                                inspector(),
                              ],
                            ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget plans() => Wrap(
    spacing: 6,
    runSpacing: 4,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (final l in library.layouts)
        ChoiceChip(
          key: ValueKey('plan-${l.id}'),
          selected: l.id == library.selected,
          showCheckmark: false,
          label: Text(l.name),
          avatar: Icon(
            l.id == 'racing'
                ? Icons.sports_motorsports_outlined
                : Icons.sports_esports_outlined,
            size: 17,
          ),
          onSelected: (_) {
            selectedKey = null;
            update(GamingLibrary(library.layouts, l.id));
          },
        ),
      IconButton(
        key: const Key('gaming-add-plan'),
        tooltip: '新建方案',
        onPressed: newLayout,
        icon: const Icon(Icons.add),
      ),
    ],
  );

  Widget editor() => ClipRRect(
    borderRadius: BorderRadius.circular(14),
    child: ColoredBox(
      color: const Color(0xff111d2c),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(17, 8, 7, 8),
            child: Row(
              children: [
                const Icon(
                  Icons.gamepad_outlined,
                  color: Color(0xffb0c5de),
                  size: 21,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    layout.name,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('gaming-add-key'),
                  tooltip: '添加按键',
                  onPressed: () => keyDialog(),
                  icon: const Icon(
                    Icons.add_circle_outline,
                    color: Colors.white70,
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: '方案操作',
                  iconColor: Colors.white70,
                  onSelected: (op) {
                    if (op == 'rename') newLayout(rename: true);
                    if (op == 'copy') newLayout(copy: true);
                    if (op == 'remove') removeLayout();
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'rename', child: Text('重命名')),
                    PopupMenuItem(value: 'copy', child: Text('复制方案')),
                    PopupMenuItem(value: 'remove', child: Text('删除方案')),
                  ],
                ),
              ],
            ),
          ),
          AspectRatio(
            aspectRatio: 1.78,
            child: LayoutBuilder(
              builder: (_, box) => Stack(
                key: const Key('gaming-canvas'),
                children: [
                  Positioned.fill(
                    child: Image.asset(
                      'assets/studio/cover_linux.png',
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) =>
                          const ColoredBox(color: Color(0xff2d4055)),
                    ),
                  ),
                  const Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0x99121c29),
                            Color(0x66203246),
                            Color(0xdc0a1524),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const Positioned.fill(child: CustomPaint(painter: _Grid())),
                  for (final key in layout.keys) control(key, box),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 11),
            child: Row(
              children: [
                const Icon(Icons.open_with, size: 15, color: Colors.white60),
                const SizedBox(width: 7),
                const Expanded(
                  child: Text(
                    '拖动按键调整位置',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ),
                Text(
                  '${layout.keys.length} 个按键',
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget control(GamingKey k, BoxConstraints box) {
    final round = k.shape != 'key', stick = k.shape == 'stick';
    final base = box.maxWidth < 480 ? 32.0 : 42.0;
    final size =
        (stick
            ? 1.55
            : round
            ? 1.22
            : 1.0) *
        base *
        k.scale;
    final height = round ? size : size * .82, width = round ? size : size * 1.1;
    final dx = (box.maxWidth - width).clamp(1.0, double.infinity),
        dy = (box.maxHeight - height).clamp(1.0, double.infinity);
    final selected = currentKey?.id == k.id;
    final radius = BorderRadius.circular(round ? 100 : 8);
    return Positioned(
      key: ValueKey('position-${k.id}'),
      left: k.x * dx,
      top: k.y * dy,
      width: width,
      height: height,
      child: Semantics(
        button: true,
        selected: selected,
        label: '${k.label}，${_usageName(k.usage)}',
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: GestureDetector(
            key: ValueKey('canvas-${k.id}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => selectedKey = k.id),
            onPanStart: (_) => setState(() => selectedKey = k.id),
            onPanUpdate: (e) {
              final at = layout.keys.firstWhere((v) => v.id == k.id);
              editKey(
                at.copy(x: at.x + e.delta.dx / dx, y: at.y + e.delta.dy / dy),
              );
            },
            child: Opacity(
              opacity: k.opacity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: selected
                        ? const [Color(0xcc5776a0), Color(0xcc253c5c)]
                        : const [Color(0xbb6b7c91), Color(0xcc283548)],
                  ),
                  borderRadius: radius,
                  border: Border.all(
                    color: selected ? Colors.white : Colors.white60,
                    width: selected ? 1.7 : 1,
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x66000000),
                      blurRadius: 5,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (stick)
                      FractionallySizedBox(
                        widthFactor: .68,
                        heightFactor: .68,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: const RadialGradient(
                              center: Alignment(-.25, -.45),
                              colors: [Color(0xff73879e), Color(0xff384b63)],
                            ),
                            border: Border.all(color: Colors.white54),
                          ),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(3),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          k.label,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget inspector() {
    final k = currentKey;
    Widget slider(
      String tag,
      String title,
      double v,
      double min,
      double max,
      ValueChanged<double> onChange,
    ) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: const TextStyle(fontSize: 12, color: muted),
              ),
            ),
            Text('${(v * 100).round()}%', style: mono),
          ],
        ),
        Slider(
          key: ValueKey('gaming-key-$tag'),
          padding: const EdgeInsets.symmetric(vertical: 12),
          min: min,
          max: max,
          value: v,
          onChanged: onChange,
        ),
      ],
    );
    return ProductCard(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            children: [
              Icon(Icons.tune_rounded, size: 18, color: primary),
              SizedBox(width: 7),
              TitleText('按键属性', size: 16),
            ],
          ),
          const Divider(height: 24),
          if (k == null)
            const Text('添加按键后可编辑属性。', style: TextStyle(color: muted))
          else ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    k.label,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('gaming-edit-key'),
                  tooltip: '编辑名称与映射',
                  onPressed: () => keyDialog(k),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                ),
              ],
            ),
            const SizedBox(height: 6),
            DropdownButtonFormField<int>(
              key: ValueKey('usage-${k.id}-${k.usage}'),
              initialValue: k.usage,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '映射到键盘'),
              menuMaxHeight: 260,
              items: [
                for (final v in {..._usages.keys, k.usage})
                  DropdownMenuItem(value: v, child: Text(_usageName(v))),
              ],
              onChanged: (v) {
                if (v != null) editKey(k.copy(usage: v));
              },
            ),
            const SizedBox(height: 13),
            DropdownButtonFormField<String>(
              key: ValueKey('shape-${k.id}'),
              initialValue: k.shape,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '按键外观'),
              items: const [
                DropdownMenuItem(value: 'key', child: Text('键帽')),
                DropdownMenuItem(value: 'round', child: Text('圆形按钮')),
                DropdownMenuItem(value: 'stick', child: Text('摇杆帽')),
              ],
              onChanged: (v) {
                if (v != null) editKey(k.copy(shape: v));
              },
            ),
            const SizedBox(height: 15),
            slider(
              'scale',
              '尺寸',
              k.scale,
              .65,
              1.65,
              (v) => editKey(k.copy(scale: v)),
            ),
            slider(
              'opacity',
              '透明度',
              k.opacity,
              .25,
              1,
              (v) => editKey(k.copy(opacity: v)),
            ),
            const Divider(height: 14),
            Text(
              'X ${(k.x * 100).round()}%    Y ${(k.y * 100).round()}%',
              style: mono,
            ),
            Wrap(
              spacing: 0,
              children: [
                for (final (icon, label, x, y) in [
                  (Icons.arrow_left, '向左微调', -.01, 0.0),
                  (Icons.arrow_right, '向右微调', .01, 0.0),
                  (Icons.arrow_drop_up, '向上微调', 0.0, -.01),
                  (Icons.arrow_drop_down, '向下微调', 0.0, .01),
                ])
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: label,
                    onPressed: () => editKey(k.copy(x: k.x + x, y: k.y + y)),
                    icon: Icon(icon),
                  ),
              ],
            ),
            TextButton.icon(
              onPressed: () {
                selectedKey = null;
                modify(
                  layout.copy(
                    keys: layout.keys
                        .where((other) => other.id != k.id)
                        .toList(),
                  ),
                );
              },
              icon: const Icon(Icons.remove_circle_outline, size: 16),
              label: const Text('移除按键'),
            ),
          ],
        ],
      ),
      padding: const EdgeInsets.all(14),
    );
  }
}

class _Grid extends CustomPainter {
  const _Grid();
  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = Colors.white.withValues(alpha: .055)
      ..strokeWidth = 1;
    for (var i = 1; i < 16; i++) {
      final x = size.width * i / 16;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    for (var i = 1; i < 9; i++) {
      final y = size.height * i / 9;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    final c = size.center(Offset.zero),
        axis = Paint()
          ..color = Colors.white38
          ..strokeWidth = 1.5;
    canvas.drawLine(c - const Offset(7, 0), c + const Offset(7, 0), axis);
    canvas.drawLine(c - const Offset(0, 7), c + const Offset(0, 7), axis);
  }

  @override
  bool shouldRepaint(_Grid oldDelegate) => false;
}

final _usages = <int, String>{
  for (var i = 0; i < 26; i++) 4 + i: String.fromCharCode(65 + i),
  for (var i = 0; i < 10; i++) 30 + i: '${(i + 1) % 10}',
  40: 'Enter',
  41: 'Esc',
  42: 'Backspace',
  43: 'Tab',
  44: 'Space',
  79: '→',
  80: '←',
  81: '↓',
  82: '↑',
  224: 'Ctrl',
  225: 'Shift',
  226: 'Alt',
  227: 'Meta',
  for (var i = 0; i < 12; i++) 58 + i: 'F${i + 1}',
};
String _usageName(int u) => _usages[u] ?? 'HID $u';

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.initial});
  final String title, initial;
  @override
  State<_NameDialog> createState() => _NameState();
}

class _NameState extends State<_NameDialog> {
  late String value = widget.initial;
  bool get validName =>
      value.trim().isNotEmpty && value.trim().runes.length <= 32;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextFormField(
      key: const Key('gaming-name'),
      initialValue: value,
      autofocus: true,
      maxLength: 32,
      decoration: InputDecoration(
        labelText: '方案名称',
        errorText: value.trim().runes.length > 32 ? '方案名称过长' : null,
      ),
      onChanged: (v) => setState(() => value = v),
      onFieldSubmitted: (v) {
        if (validName) Navigator.pop(context, v.trim());
      },
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: validName
            ? () => Navigator.pop(context, value.trim())
            : null,
        child: const Text('确定'),
      ),
    ],
  );
}

class _KeyDialog extends StatefulWidget {
  const _KeyDialog(this.existing);
  final GamingKey? existing;
  @override
  State<_KeyDialog> createState() => _KeyState();
}

class _KeyState extends State<_KeyDialog> {
  late int usage = widget.existing?.usage ?? 44;
  late String label = widget.existing?.label ?? '';
  bool get labelTooLong => label.trim().runes.length > 12;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.existing == null ? '添加按键' : '编辑映射'),
    content: SizedBox(
      width: 300,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            initialValue: label,
            key: const Key('gaming-key-label'),
            maxLength: 12,
            autofocus: true,
            decoration: InputDecoration(
              labelText: '画布标签',
              hintText: _usageName(usage),
              errorText: labelTooLong ? '画布标签过长' : null,
            ),
            onChanged: (v) => setState(() => label = v),
          ),
          DropdownButtonFormField<int>(
            initialValue: usage,
            isExpanded: true,
            menuMaxHeight: 260,
            decoration: const InputDecoration(labelText: '映射到键盘'),
            items: [
              for (final u in {..._usages.keys, usage})
                DropdownMenuItem(
                  value: u,
                  child: Text('${_usageName(u)}  ·  HID $u'),
                ),
            ],
            onChanged: (v) {
              if (v != null) setState(() => usage = v);
            },
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('gaming-key-submit'),
        onPressed: labelTooLong
            ? null
            : () {
                final current =
                    widget.existing ?? GamingKey(gamingId(), '', usage, .5, .5);
                Navigator.pop(
                  context,
                  current.copy(
                    label: label.trim().isEmpty
                        ? _usageName(usage)
                        : label.trim(),
                    usage: usage,
                  ),
                );
              },
        child: const Text('确定'),
      ),
    ],
  );
}
