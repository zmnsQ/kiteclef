import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:terminal_view/terminal_view.dart' as vt;

import '../rpc/node_rpc_client.dart';
import 'design.dart';

typedef DesktopToolRpc = Future<Obj> Function(String method, [Obj params]);

String toolTitle(Object? value, String fallback) {
  final text = value is String ? value.trim() : '';
  final clean = text
      .replaceAll(
        RegExp(
          r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}',
          caseSensitive: false,
        ),
        '',
      )
      .trim();
  return clean.isEmpty ? fallback : clean;
}

String _tabDetails(Obj? tab, {required bool ended}) {
  if (tab == null) return '远程终端';
  final shell = tab['shell'];
  final cwd = tab['cwd'];
  final state = tab['state'];
  final code = state is Map ? state['code'] : null;
  final status = switch (state is Map ? state['state'] : null) {
    'exited' => code is int ? '已退出（退出码 $code）' : '已退出',
    'failed' => '终端错误',
    _ when ended => '已结束',
    'running' => '运行中',
    _ => null,
  };
  return [
    if (shell == 'demo') '回显演示',
    if (shell is String && shell.isNotEmpty && shell != 'demo') shell,
    if (cwd is String && cwd.isNotEmpty && shell != 'demo') '启动目录 $cwd',
    ?status,
  ].join(' · ');
}

class _TextSink implements Sink<String> {
  _TextSink(this.write);
  final void Function(String) write;
  @override
  void add(String value) => write(value);
  @override
  void close() {}
}

class _Pane {
  _Pane(this.input, this.resize) {
    reset();
  }
  final ValueChanged<String> input;
  final void Function(int, int) resize;
  late vt.Terminal screen;
  late ByteConversionSink decoder;
  int? cursor;
  bool receiving = false, attached = false, ended = false, gap = false;
  void reset() {
    screen = vt.Terminal(
      maxLines: 1800,
      onOutput: (v) {
        if (!receiving) input(v);
      },
      onResize: (c, r, _, _) => resize(c, r),
    );
    decoder = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_TextSink(screen.write));
  }

  void push(Uint8List data, int seq, bool truncated) {
    if (ended) return;
    receiving = true;
    try {
      final next = cursor;
      if (truncated || (next != null && seq > next)) {
        decoder.close();
        final old = screen;
        reset();
        screen.resize(old.viewWidth, old.viewHeight);
        old.dispose();
        gap = true;
      } else if (next != null && seq < next) {
        if (seq + data.length <= next) return;
        data = Uint8List.sublistView(data, next - seq);
        seq = next;
      }
      decoder.add(data);
      cursor = seq + data.length;
    } finally {
      receiving = false;
    }
  }

  void close() {
    receiving = true;
    decoder.close();
    screen.dispose();
  }
}

class TerminalConsole extends StatefulWidget {
  const TerminalConsole({
    super.key,
    required this.sid,
    required this.events,
    required this.rpc,
  });
  final String sid;
  final Stream<NodeEvent> events;
  final DesktopToolRpc rpc;
  @override
  State<TerminalConsole> createState() => _TerminalConsoleState();
}

class _TerminalConsoleState extends State<TerminalConsole>
    with WidgetsBindingObserver {
  final tabs = <String, Obj>{}, panes = <String, _Pane>{};
  late StreamSubscription<NodeEvent> sub;
  String? current, error;
  bool busy = false, foreground = true;
  Future<void> writes = Future.value();
  int inputRevision = 0;
  Timer? resizeTimer;
  String title(Obj tab) => toolTitle(tab['title'], '终端 ${tab['number'] ?? ''}');
  bool writable(String key) =>
      mounted &&
      foreground &&
      current == key &&
      !busy &&
      panes[key]?.attached == true &&
      panes[key]?.ended == false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    sub = widget.events.listen(event);
    unawaited(
      run(() async {
        await refresh();
        if (!mounted) return;
        if (tabs.isEmpty) {
          await create();
        } else {
          await attach(tabs.keys.first);
        }
      }),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == foreground || !mounted) return;
    ++inputRevision;
    resizeTimer?.cancel();
    setState(() => foreground = active);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ++inputRevision;
    resizeTimer?.cancel();
    sub.cancel();
    for (final e in panes.entries) {
      if (e.value.attached) {
        unawaited(_detachQuietly(e.key));
      }
      e.value.close();
    }
    super.dispose();
  }

  Future<void> _detachQuietly(String key) async {
    try {
      await widget.rpc('terminal.detach', {'term_id': key});
    } catch (_) {
      /* A closed session drops all its attachments. */
    }
  }

  Future<void> run(Future<void> Function() op) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    ++inputRevision;
    try {
      await op();
    } catch (e) {
      if (mounted) setState(() => error = userActionError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> refresh() async {
    final r = await widget.rpc('terminal.list');
    if (!mounted) return;
    final next = {
      for (final tab in (r['tabs'] as List).whereType<Map>())
        if (tab['term_id'] is String)
          tab['term_id'] as String: Map<String, dynamic>.from(tab),
    };
    for (final key in panes.keys.toList()) {
      if (!next.containsKey(key)) panes.remove(key)?.close();
    }
    tabs
      ..clear()
      ..addAll(next);
    if (!tabs.containsKey(current)) current = null;
    setState(() {});
  }

  void event(NodeEvent e) {
    final p = e.data;
    if (!mounted || p['sid'] != widget.sid || p['generation'] != 1) return;
    final pane = panes[p['term_id']];
    if (pane == null) return;
    if (e.method == 'terminal.output' &&
        p['data'] is String &&
        p['seq'] is int) {
      try {
        pane.push(base64Decode(p['data']), p['seq'], p['truncated'] == true);
      } on FormatException {
        error = '输出格式无效，请重新打开终端。';
      }
      setState(() {});
    } else if (e.method == 'terminal.end') {
      setState(() => pane.ended = true);
    }
  }

  void type(String key, String value) {
    if (!writable(key) || value.isEmpty) return;
    final rev = inputRevision, bytes = utf8.encode(value);
    writes = writes.then((_) async {
      for (var i = 0; i < bytes.length; i += 12000) {
        if (rev != inputRevision || !writable(key)) return;
        try {
          await widget.rpc('terminal.data', {
            'term_id': key,
            'data': base64Encode(
              Uint8List.sublistView(
                bytes,
                i,
                (i + 12000).clamp(0, bytes.length),
              ),
            ),
          });
        } catch (e) {
          if (mounted) {
            ++inputRevision;
            setState(() => error = '输入未获确认。请核对输出后再继续。');
          }
          return;
        }
      }
    });
  }

  void resize(String key, int cols, int rows) {
    if (!writable(key) || cols < 1 || rows < 1) return;
    resizeTimer?.cancel();
    final rev = inputRevision;
    resizeTimer = Timer(const Duration(milliseconds: 140), () async {
      if (!writable(key) || rev != inputRevision) return;
      try {
        await widget.rpc('terminal.resize', {
          'term_id': key,
          'cols': cols,
          'rows': rows,
        });
      } catch (e) {
        if (mounted && rev == inputRevision) {
          setState(() => error = userActionError(e));
        }
      }
    });
  }

  Future<void> attach(String key) async {
    current = key;
    final pane = panes.putIfAbsent(
      key,
      () => _Pane((s) => type(key, s), (c, r) => resize(key, c, r)),
    );
    if (!pane.attached) {
      final rpc = widget.rpc;
      final r = await rpc('terminal.attach', {
        'term_id': key,
        if (pane.cursor != null) 'since_seq': pane.cursor,
      });
      if (!mounted) {
        try {
          await rpc('terminal.detach', {'term_id': key});
        } catch (_) {}
        return;
      }
      if (r['term'] is Map) {
        tabs[key] = Map<String, dynamic>.from(r['term']);
      }
      pane.attached = true;
    }
  }

  Future<void> create() async {
    final opened = await widget.rpc('terminal.open', {'cols': 88, 'rows': 26});
    if (!mounted) return;
    final tab = Map<String, dynamic>.from(opened['term']),
        key = tab['term_id'] as String;
    tabs[key] = tab;
    await attach(key);
  }

  Future<void> change(String op, String key) async {
    final name = title(tabs[key]!);
    if (op == 'rename') {
      var updated = name;
      final next = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('重命名终端'),
          content: TextFormField(
            initialValue: name,
            autofocus: true,
            onChanged: (v) => updated = v,
            onFieldSubmitted: (v) => Navigator.pop(ctx, v),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, updated),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (next == null || next.trim().isEmpty || !mounted) return;
      await widget.rpc('terminal.rename', {
        'term_id': key,
        'title': next.trim(),
      });
    } else if (op == 'close') {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('关闭“$name”'),
          content: const Text('保持后台运行后可重新打开标签。彻底结束会清除标签及其输出历史。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'detach'),
              child: const Text('保持后台运行'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, 'close'),
              style: FilledButton.styleFrom(backgroundColor: danger),
              child: const Text('彻底结束'),
            ),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      if (choice == 'detach') {
        await change('detach', key);
        return;
      }
      await widget.rpc('terminal.close', {'term_id': key});
      if (!mounted) return;
      panes.remove(key)?.close();
      tabs.remove(key);
      current = null;
    } else {
      await widget.rpc('terminal.detach', {'term_id': key});
      if (!mounted) return;
      panes[key]?.attached = false;
      current = null;
    }
    await refresh();
  }

  @override
  Widget build(BuildContext context) {
    final key = current, pane = panes[key];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _tabDetails(tabs[key], ended: pane?.ended ?? false),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: muted, fontSize: 13),
                ),
              ),
              IconButton(
                tooltip: '刷新终端',
                onPressed: busy ? null : () => run(refresh),
                icon: const Icon(Icons.refresh),
              ),
              FilledButton.icon(
                key: const Key('terminal-new'),
                onPressed: busy ? null : () => run(create),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新建标签'),
              ),
            ],
          ),
        ),
        if (tabs.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final tab in tabs.entries)
                  Padding(
                    padding: const EdgeInsets.all(4),
                    child: ChoiceChip(
                      label: Text(title(tab.value)),
                      avatar: const Icon(Icons.terminal, size: 15),
                      selected: current == tab.key,
                      onSelected: busy
                          ? null
                          : (_) => run(() => attach(tab.key)),
                    ),
                  ),
              ],
            ),
          ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.all(6),
            child: Text(error!, style: const TextStyle(color: danger)),
          ),
        if (pane?.gap == true) const Text('部分较早输出已超过保留范围。'),
        Expanded(
          child: pane == null
              ? Center(
                  child: Text(
                    tabs.isEmpty ? '暂无终端标签' : '选择标签可恢复输出',
                    style: const TextStyle(color: muted),
                  ),
                )
              : ColoredBox(
                  color: const Color(0xff181c24),
                  child: vt.TerminalView(
                    pane.screen,
                    key: ObjectKey(pane.screen),
                    readOnly: !writable(key!),
                    autofocus: true,
                    textStyle: const vt.TerminalStyle(
                      fontFamily: 'monospace',
                      fontSize: 14,
                      height: 1.25,
                    ),
                    padding: const EdgeInsets.all(12),
                    resizeSettleDelay: const Duration(milliseconds: 120),
                  ),
                ),
        ),
        if (key != null && pane != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 6,
              children: [
                TextButton(
                  onPressed: busy
                      ? null
                      : () => run(() => change('rename', key)),
                  child: const Text('重命名'),
                ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () => run(() => change('detach', key)),
                  child: const Text('挂到后台'),
                ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () => run(() => change('close', key)),
                  child: const Text('关闭标签'),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
