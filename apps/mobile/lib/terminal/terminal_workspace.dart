import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:terminal_view/terminal_view.dart' as vt;

import 'terminal_model.dart';
import 'terminal_transport.dart';

const _graphite = Color(0xff19191c);
const _panel = Color(0xff242426);
const _rule = Color(0xff39393d);
const _muted = Color(0xffb7b3b0);
const _vermilion = Color(0xffff816b);
const _warm = Color(0xfff6f2ed);
const _ink = Color(0xff2c2725);
const _terminalTheme = vt.TerminalTheme(
  cursor: _vermilion,
  foreground: _warm,
  background: _graphite,
  selection: Color(0x665f86a3),
  black: Color(0xff222226),
  red: Color(0xfff38977),
  green: Color(0xff94c7a4),
  yellow: Color(0xffddbb83),
  blue: Color(0xff94b9db),
  magenta: Color(0xffcf99cf),
  cyan: Color(0xff91cccf),
  white: Color(0xffddd8d0),
  brightBlack: Color(0xff979392),
  brightRed: Color(0xffffa590),
  brightGreen: Color(0xffb4e2bc),
  brightYellow: Color(0xfff9d79e),
  brightBlue: Color(0xffbfd7ff),
  brightMagenta: Color(0xffecbcec),
  brightCyan: Color(0xffb6e9e9),
  brightWhite: Colors.white,
  searchHitBackground: Color(0xff63522d),
  searchHitBackgroundCurrent: Color(0xff916d34),
  searchHitForeground: _warm,
);

String _shellLabel(TerminalTab tab, {bool showDirectory = false}) {
  if (tab.shell == 'demo') return '回显演示';
  final name = tab.shell.split(RegExp(r'[/\\]')).last;
  return showDirectory ? '$name   ${tab.cwd}' : name;
}

String _duration(Duration d) => d.inHours > 0
    ? '${d.inHours} 小时 ${d.inMinutes.remainder(60)} 分'
    : d.inMinutes > 0
    ? '${d.inMinutes} 分 ${d.inSeconds.remainder(60)} 秒'
    : '${d.inSeconds} 秒';

String _state(TerminalTab tab) => switch (tab.state) {
  'running' => '运行中',
  'exited' => tab.exitCode == null ? '已退出' : '已退出 · ${tab.exitCode}',
  'failed' => '异常退出',
  _ => '状态待确认',
};

class TerminalWorkspacePage extends StatefulWidget {
  const TerminalWorkspacePage({
    super.key,
    required this.transport,
    required this.deviceName,
  });
  final TerminalTransport transport;
  final String deviceName;

  @override
  State<TerminalWorkspacePage> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<TerminalWorkspacePage>
    with WidgetsBindingObserver {
  late TerminalWorkspaceModel model;
  bool allowPop = false;
  bool choosingExit = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    model = TerminalWorkspaceModel(widget.transport);
  }

  @override
  void didUpdateWidget(TerminalWorkspacePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.transport, oldWidget.transport)) {
      model.dispose();
      model = TerminalWorkspaceModel(widget.transport);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    model.foreground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    model.dispose();
    super.dispose();
  }

  Future<void> _leave({bool page = false}) async {
    if (choosingExit || model.busy) return;
    final workspace = model;
    final ids = page
        ? model.opened.map((p) => p.info.id).toList()
        : [?model.selectedId];
    if (ids.isNotEmpty) {
      choosingExit = true;
      final stop = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        backgroundColor: _warm,
        showDragHandle: true,
        builder: (context) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 16),
            child: ListenableBuilder(
              listenable: workspace,
              builder: (context, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    page
                        ? '离开终端工作台？'
                        : '关闭「${workspace.selected?.info.title ?? '终端'}」？',
                    style: const TextStyle(
                      color: _ink,
                      fontSize: 21,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    ids.length == 1
                        ? '选择如何处理这个终端。'
                        : '此选择会应用到工作台内的 ${ids.length} 个标签。',
                    style: const TextStyle(color: _ink),
                  ),
                  const SizedBox(height: 14),
                  _SheetAction(
                    icon: Icons.layers_outlined,
                    label: '保持后台运行（下次连上继续）',
                    onTap: () => Navigator.pop(context, false),
                  ),
                  _SheetAction(
                    icon: Icons.stop_circle_outlined,
                    label: '停止并结束会话',
                    destructive: true,
                    onTap: workspace.available
                        ? () => Navigator.pop(context, true)
                        : null,
                  ),
                  if (!workspace.available)
                    const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: Text('重新连接设备后可结束远端会话。'),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      choosingExit = false;
      if (!mounted || model != workspace || stop == null) return;
      final ok = await model.leave(ids, stop: stop);
      if (!mounted || model != workspace || !ok) return;
    }
    if (page) {
      setState(() => allowPop = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).pop();
      });
    }
  }

  Future<void> _inventory() async {
    final workspace = model;
    if (model.available) await model.refresh();
    if (!mounted || model != workspace) return;
    final id = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: _warm,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => _SessionsSheet(model: workspace),
    );
    if (mounted && model == workspace && id != null) await model.select(id);
  }

  Future<void> _rename() async {
    final pane = model.selected;
    if (pane == null) return;
    final workspace = model;
    final text = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initial: pane.info.title),
    );
    if (mounted && model == workspace && text != null) {
      await model.rename(pane.info.id, text);
    }
  }

  Future<void> _paste() => model.pasteFrom(() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return mounted && ModalRoute.of(context)?.isCurrent == true
        ? data?.text
        : null;
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) {
      final pane = model.selected;
      return PopScope(
        canPop: allowPop || (model.opened.isEmpty && !model.busy),
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(_leave(page: true));
        },
        child: Scaffold(
          backgroundColor: _graphite,
          appBar: AppBar(
            backgroundColor: _panel,
            foregroundColor: _warm,
            elevation: 0,
            toolbarHeight: 52,
            titleSpacing: 0,
            leading: IconButton(
              tooltip: '返回',
              onPressed: model.busy ? null : () => _leave(page: true),
              icon: const Icon(Icons.arrow_back_rounded),
            ),
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '终端',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                Text(
                  widget.deviceName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: _muted, fontSize: 11),
                ),
              ],
            ),
            actions: [
              IconButton(
                tooltip: '后台会话',
                onPressed: model.busy ? null : _inventory,
                icon: const Icon(Icons.layers_outlined),
              ),
              IconButton(
                tooltip: '新建终端',
                color: _vermilion,
                onPressed: model.available && !model.busy ? model.create : null,
                icon: const Icon(Icons.add_rounded),
              ),
              if (pane != null)
                PopupMenuButton<String>(
                  tooltip: '标签操作',
                  enabled: !model.busy,
                  onSelected: (action) =>
                      action == 'rename' ? _rename() : _leave(),
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'rename',
                      enabled: model.available,
                      child: const Text('重命名'),
                    ),
                    const PopupMenuItem(value: 'close', child: Text('关闭标签')),
                  ],
                ),
            ],
          ),
          body: SafeArea(
            top: false,
            child: LayoutBuilder(
              builder: (context, box) {
                final compact = box.maxHeight < 250;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (model.busy)
                      const LinearProgressIndicator(
                        minHeight: 2,
                        color: _vermilion,
                        backgroundColor: _rule,
                      ),
                    if (pane != null && !compact) _TabStrip(model),
                    if (model.problem != null ||
                        (pane != null && !model.available) ||
                        pane?.outputError != null)
                      _Notice(
                        model.problem ?? pane?.outputError ?? '连接已中断，等待恢复',
                        retry: model.available && !model.busy
                            ? model.refresh
                            : null,
                      ),
                    if (pane == null)
                      Expanded(
                        child: _Empty(
                          model: model,
                          onInventory: _inventory,
                          deviceName: widget.deviceName,
                        ),
                      )
                    else ...[
                      if (pane.missingHistory && !compact)
                        const _Notice('较早的输出已超出主机保留范围'),
                      if (!compact) _SessionLine(pane: pane),
                      Expanded(
                        child: vt.TerminalView(
                          pane.screen,
                          key: ObjectKey(pane.screen),
                          theme: _terminalTheme,
                          textStyle: const vt.TerminalStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                            height: 1.25,
                          ),
                          readOnly: !model.writable,
                          deleteDetection: true,
                          resizeSettleDelay: const Duration(milliseconds: 180),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          keyboardType: TextInputType.visiblePassword,
                          alwaysShowCursor: model.writable,
                        ),
                      ),
                      if (box.maxHeight > 60)
                        _Shortcuts(model: model, onPaste: _paste),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      );
    },
  );
}

class _TabStrip extends StatelessWidget {
  const _TabStrip(this.model);
  final TerminalWorkspaceModel model;
  @override
  Widget build(BuildContext context) => Container(
    height: 43,
    color: _panel,
    child: ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(left: 8, right: 8),
      children: [
        for (final pane in model.opened)
          Semantics(
            selected: pane == model.selected,
            child: TextButton(
              key: ValueKey('tab-${pane.info.id}'),
              onPressed: model.busy || !model.available
                  ? null
                  : () => model.select(pane.info.id),
              style: TextButton.styleFrom(
                foregroundColor: pane == model.selected ? _warm : _muted,
                shape: const RoundedRectangleBorder(),
                minimumSize: const Size(66, 40),
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      width: 2,
                      color: pane == model.selected
                          ? _vermilion
                          : Colors.transparent,
                    ),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 5,
                    horizontal: 4,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 150),
                    child: Text(
                      pane.info.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

class _SessionLine extends StatelessWidget {
  const _SessionLine({required this.pane});
  final TerminalPane pane;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
    child: Row(
      children: [
        const Icon(Icons.terminal, color: _vermilion, size: 15),
        const SizedBox(width: 6),
        Expanded(
          child: Tooltip(
            message: pane.info.shell == 'demo'
                ? '回显演示'
                : '${pane.info.shell}\n${pane.info.cwd}',
            child: Text(
              _shellLabel(pane.info, showDirectory: true),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: _muted,
                fontFamily: 'monospace',
                fontSize: 11,
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          pane.ended && pane.info.state == 'running'
              ? '已结束'
              : _state(pane.info),
          style: const TextStyle(color: _muted, fontSize: 11),
        ),
      ],
    ),
  );
}

class _Notice extends StatelessWidget {
  const _Notice(this.text, {this.retry});
  final String text;
  final VoidCallback? retry;
  @override
  Widget build(BuildContext context) => Container(
    color: const Color(0xff47312d),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    child: Row(
      children: [
        Expanded(
          child: Text(text, style: const TextStyle(fontSize: 12, color: _warm)),
        ),
        if (retry != null)
          InkWell(
            onTap: retry,
            child: const Padding(
              padding: EdgeInsets.all(5),
              child: Text('刷新', style: TextStyle(color: _vermilion)),
            ),
          ),
      ],
    ),
  );
}

class _Empty extends StatelessWidget {
  const _Empty({
    required this.model,
    required this.onInventory,
    required this.deviceName,
  });
  final String deviceName;
  final TerminalWorkspaceModel model;
  final VoidCallback onInventory;

  @override
  Widget build(BuildContext context) {
    final known = model.tabs.length;
    final title = !model.available
        ? '终端暂不可用'
        : known == 0
        ? '创建第一个终端'
        : '继续远端会话';
    final copy = !model.available
        ? '连接已授权、支持终端的主机后即可使用。'
        : known == 0
        ? '在「$deviceName」上新建终端会话。'
        : '主机上有 $known 个终端，可查看状态与运行时长。';
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 58,
              height: 54,
              decoration: BoxDecoration(
                color: _panel,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: _rule),
              ),
              child: const Icon(Icons.terminal, size: 29, color: _vermilion),
            ),
            const SizedBox(height: 17),
            Text(
              title,
              style: const TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w700,
                color: _warm,
              ),
            ),
            const SizedBox(height: 7),
            Text(
              copy,
              textAlign: TextAlign.center,
              style: const TextStyle(color: _muted, fontSize: 13),
            ),
            if (model.available) ...[
              const SizedBox(height: 17),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: _vermilion,
                  foregroundColor: _ink,
                ),
                onPressed: model.busy
                    ? null
                    : known == 0
                    ? model.create
                    : onInventory,
                icon: Icon(known == 0 ? Icons.add : Icons.layers_outlined),
                label: Text(known == 0 ? '新建会话' : '查看后台会话'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Shortcuts extends StatelessWidget {
  const _Shortcuts({required this.model, required this.onPaste});
  final TerminalWorkspaceModel model;
  final VoidCallback onPaste;

  @override
  Widget build(BuildContext context) {
    final screen = model.selected!.screen;
    final shortcuts = <String, VoidCallback>{
      'Ctrl': model.toggleCtrl,
      'Esc': () => screen.keyInput(vt.TerminalKey.escape),
      'Tab': () => screen.keyInput(vt.TerminalKey.tab),
      '↑': () => screen.keyInput(vt.TerminalKey.arrowUp),
      '↓': () => screen.keyInput(vt.TerminalKey.arrowDown),
      '←': () => screen.keyInput(vt.TerminalKey.arrowLeft),
      '→': () => screen.keyInput(vt.TerminalKey.arrowRight),
      '|': () => screen.textInput('|'),
      '~': () => screen.textInput('~'),
      '粘贴': onPaste,
    };
    return Container(
      height: 49,
      decoration: const BoxDecoration(
        color: _panel,
        border: Border(top: BorderSide(color: _rule)),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        children: shortcuts.entries.map((entry) {
          final active = entry.key == 'Ctrl' && model.ctrl;
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Semantics(
              toggled: entry.key == 'Ctrl' ? model.ctrl : null,
              child: TextButton(
                key: ValueKey('shortcut-${entry.key}'),
                onPressed: model.writable ? entry.value : null,
                style: TextButton.styleFrom(
                  foregroundColor: active ? _ink : _warm,
                  disabledForegroundColor: _muted.withValues(alpha: .5),
                  backgroundColor: active
                      ? _vermilion
                      : const Color(0xff323234),
                  minimumSize: const Size(38, 36),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: Text(
                  entry.key,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 14),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}

class _SessionsSheet extends StatefulWidget {
  const _SessionsSheet({required this.model});
  final TerminalWorkspaceModel model;
  @override
  State<_SessionsSheet> createState() => _SessionsState();
}

class _SessionsState extends State<_SessionsSheet> {
  late final Timer timer;
  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 1), (tick) {
      if (tick.tick % 10 == 0 && widget.model.available && !widget.model.busy) {
        unawaited(widget.model.refresh());
      }
      setState(() {});
    });
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: SizedBox(
      height: MediaQuery.sizeOf(context).height * .58,
      child: ListenableBuilder(
        listenable: widget.model,
        builder: (context, _) {
          final tabs = widget.model.tabs;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(22, 0, 22, 12),
                child: Text(
                  '后台会话',
                  style: TextStyle(
                    color: _ink,
                    fontSize: 21,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (!widget.model.available)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 22),
                  child: Text('设备已断开，当前为上次获取的状态。'),
                ),
              if (tabs.isEmpty)
                const Expanded(child: Center(child: Text('暂无会话')))
              else
                Expanded(
                  child: ListView.builder(
                    itemCount: tabs.length,
                    itemBuilder: (context, i) {
                      final tab = tabs[i];
                      final now = DateTime.now();
                      return ListTile(
                        leading: const Icon(
                          Icons.terminal_rounded,
                          color: Color(0xffa43f32),
                        ),
                        title: Text(
                          tab.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${_state(tab)} · ${_duration(widget.model.uptime(tab, now))} · ${_shellLabel(tab)}',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        enabled: widget.model.available && !widget.model.busy,
                        onTap: () => Navigator.pop(context, tab.id),
                      );
                    },
                  ),
                ),
            ],
          );
        },
      ),
    ),
  );
}

class _SheetAction extends StatelessWidget {
  const _SheetAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.destructive = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool destructive;
  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon),
    iconColor: destructive ? const Color(0xffab4236) : _ink,
    textColor: destructive ? const Color(0xffab4236) : _ink,
    enabled: onTap != null,
    title: Text(label),
    onTap: onTap,
  );
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial});
  final String initial;
  @override
  State<_RenameDialog> createState() => _RenameState();
}

class _RenameState extends State<_RenameDialog> {
  late final TextEditingController name;
  @override
  void initState() {
    super.initState();
    name = TextEditingController(text: widget.initial)
      ..selection = TextSelection(
        baseOffset: 0,
        extentOffset: widget.initial.length,
      );
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  bool get valid {
    final title = name.text.trim();
    return title.isNotEmpty &&
        utf8.encode(title).length <= 256 &&
        !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(title);
  }

  void submit() {
    if (valid) Navigator.pop(context, name.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重命名标签'),
      content: TextField(
        controller: name,
        autofocus: true,
        decoration: const InputDecoration(labelText: '标签名称'),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: valid ? submit : null, child: const Text('保存')),
      ],
    );
  }
}
