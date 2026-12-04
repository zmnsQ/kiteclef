import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart' show Obj, RpcFailure;
import 'design.dart';

typedef BrowserRpc = Future<Obj> Function(String method, [Obj params]);

String _message(Object error) {
  final value = error.toString();
  for (final e in const {
    'SHARE_DISABLED': '此设备尚未共享文件夹',
    'FORBIDDEN': '本次会话未授权此操作',
    'DESTINATION_EXISTS': '目标已有同名文件。请先重命名目标文件，再继续传输。',
    'CONFLICT': '目录或任务状态已变更，请刷新后重试。',
    'NOT_FOUND': '文件已移动或删除，请刷新。',
    'INVALID_REQUEST': '名称或路径无效',
    'CAPABILITY_UNAVAILABLE': '另一台设备尚未支持文件管理',
    'IO_ERROR': '文件读写失败，请检查目录权限和可用空间。',
  }.entries) {
    if (value.contains(e.key)) return e.value;
  }
  return error is RpcFailure ? '此操作未能完成，请刷新后重试。' : '文件夹暂时无法访问';
}

String _join(String parent, String child) =>
    parent.isEmpty ? child : '$parent/$child';
String _leaf(String path) => path.split('/').last;
String _bytes(num bytes) {
  if (bytes >= 1048576) return '${(bytes / 1048576).toStringAsFixed(1)} MB';
  if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '$bytes B';
}

class _Folder {
  _Folder(this.side);
  final String side;
  String path = '', name = '';
  String? lease, rootId, error;
  List<Obj> roots = [];
  final back = <String>[], forward = <String>[];
  int version = 0;
  bool shared = false, loading = false;
  List<Obj> entries = [];
  final selected = <String>{};
  bool get local => side == 'local';
}

class _FileSelection {
  _FileSelection(this.source, {this.anchor})
    : base = source.path,
      lease = source.lease;
  final _Folder source;
  final String base;
  final String? anchor, lease;
  List<String> paths = [];
  void capture() {
    final item = anchor;
    paths = item == null || source.selected.contains(item)
        ? source.selected.toList()
        : [item];
  }
}

class FileBrowser extends StatefulWidget {
  const FileBrowser({
    super.key,
    required this.rpc,
    required this.maySend,
    required this.mayReceive,
    required this.pickDirectory,
    this.localName = '',
    this.remoteName = '',
  });
  final BrowserRpc rpc;
  final bool maySend, mayReceive;
  final String localName, remoteName;
  final Future<String?> Function() pickDirectory;

  @override
  State<FileBrowser> createState() => _FileBrowserState();
}

class _FileBrowserState extends State<FileBrowser> {
  final local = _Folder('local'), remote = _Folder('remote');
  bool working = false, showRemote = false, polling = false;
  Obj job = {};
  Timer? timer;
  String? failure;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh(local));
    unawaited(_refresh(remote));
    unawaited(_poll());
  }

  @override
  void didUpdateWidget(covariant FileBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mayReceive != widget.mayReceive) {
      remote.selected.clear();
      remote.entries = [];
      if (!widget.mayReceive) {
        remote.path = '';
        remote.back.clear();
        remote.forward.clear();
      }
      unawaited(_refresh(remote));
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh(
    _Folder pane, {
    String? path,
    int historyStep = 0,
  }) async {
    final revision = ++pane.version;
    final desired = path ?? pane.path;
    setState(() {
      pane.loading = true;
      pane.error = null;
      pane.selected.clear();
    });
    try {
      final state = await widget.rpc('fs.status', {'side': pane.side});
      if (!mounted || revision != pane.version) return;
      final lease = state['lease'] as String?;
      final rootId = state['root_id'] as String?;
      final rootChanged = pane.lease != lease || pane.rootId != rootId;
      final directory = rootChanged ? '' : desired;
      pane.lease = lease;
      pane.rootId = rootId;
      pane.roots = (state['roots'] as List? ?? const [])
          .whereType<Map>()
          .where((r) => r['id'] is String && r['label'] is String)
          .map((r) => Map<String, dynamic>.from(r))
          .toList();
      if (rootChanged) {
        pane.path = '';
        pane.back.clear();
        pane.forward.clear();
      }
      pane.shared = state['shared'] == true;
      pane.name = state['name'] as String? ?? '';
      final list = <Obj>[];
      if (pane.shared && (pane.local || widget.mayReceive)) {
        Obj page = {'path': directory};
        do {
          final result = await widget.rpc('fs.list', {
            'side': pane.side,
            'lease': lease,
            ...page,
          });
          if (!mounted || revision != pane.version) return;
          list.addAll(
            (result['entries'] as List).map(
              (e) => Map<String, dynamic>.from(e),
            ),
          );
          if (result['next'] == null) break;
          page = {'cursor': result['cursor'], 'offset': result['next']};
        } while (true);
      }
      if (directory != pane.path) {
        if (historyStep < 0 && pane.back.isNotEmpty) {
          pane.back.removeLast();
          pane.forward.add(pane.path);
        } else {
          pane.back.add(pane.path);
          if (historyStep > 0 && pane.forward.isNotEmpty) {
            pane.forward.removeLast();
          } else {
            pane.forward.clear();
          }
        }
      }
      pane.path = directory;
      list.sort((a, b) {
        final folderA = a['kind'] == 'directory',
            folderB = b['kind'] == 'directory';
        if (folderA != folderB) return folderA ? -1 : 1;
        return _leaf(a['path'] as String)
            .toLowerCase()
            .compareTo(_leaf(b['path'] as String).toLowerCase());
      });
      pane.entries = list;
    } catch (e) {
      if (mounted && revision == pane.version) {
        pane.entries = [];
        pane.error = _message(e);
      }
    } finally {
      if (mounted && revision == pane.version) {
        setState(() => pane.loading = false);
      }
    }
  }

  Future<void> _act(Future<void> Function() operation) async {
    if (working) return;
    setState(() {
      working = true;
      failure = null;
    });
    try {
      await operation();
    } catch (e) {
      if (mounted) setState(() => failure = _message(e));
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> _poll() async {
    if (polling || !mounted) return;
    polling = true;
    try {
      final next = await widget.rpc('fs.job');
      if (!mounted) return;
      final wasRunning = job['state'] == 'running';
      setState(() => job = next);
      if (next['state'] == 'running') {
        timer?.cancel();
        timer = Timer(const Duration(milliseconds: 400), _poll);
      } else if (wasRunning) {
        await Future.wait([_refresh(local), _refresh(remote)]);
      }
    } catch (e) {
      if (mounted) setState(() => failure = _message(e));
    } finally {
      polling = false;
    }
  }

  Future<void> _share() => _act(() async {
    final selection = await widget.pickDirectory();
    if (selection == null || !mounted) return;
    final allowed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('共享此文件夹？'),
        content: Text('仅在本次会话中，对方可按已获权限浏览、写入或删除此目录的内容。\n\n$selection'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('开始共享'),
          ),
        ],
      ),
    );
    if (allowed != true || !mounted) return;
    await widget.rpc('fs.share', {'path': selection});
    if (mounted) await _refresh(local);
  });

  Future<void> _selectRoot(_Folder pane, String id) => _act(() async {
    if (id == pane.rootId) {
      await _refresh(pane, path: '');
      return;
    }
    if (!pane.roots.any((r) => r['id'] == id) || pane.lease == null) return;
    await widget.rpc('fs.root.select', {
      'side': pane.side,
      'lease': pane.lease,
      'root_id': id,
    });
    if (mounted) await _refresh(pane, path: '');
  });

  Widget _locations(_Folder pane) {
    final pieces = pane.path.isEmpty ? <String>[] : pane.path.split('/');
    final canBrowse = pane.local || widget.mayReceive;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (pane.roots.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final root in pane.roots)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: ChoiceChip(
                      key: ValueKey('fs-root-${pane.side}-${root['id']}'),
                      label: Text(root['label'] as String),
                      selected: root['id'] == pane.rootId,
                      visualDensity: VisualDensity.compact,
                      showCheckmark: false,
                      onSelected: working || pane.loading
                          ? null
                          : (_) => _selectRoot(pane, root['id'] as String),
                    ),
                  ),
              ],
            ),
          ),
        if (pane.shared)
          Row(
            children: [
              IconButton(
                tooltip: '后退',
                key: ValueKey('fs-back-${pane.side}'),
                onPressed:
                    !canBrowse || pane.loading || working || pane.back.isEmpty
                    ? null
                    : () =>
                          _refresh(pane, path: pane.back.last, historyStep: -1),
                icon: const Icon(Icons.chevron_left, size: 18),
                visualDensity: VisualDensity.compact,
              ),
              IconButton(
                tooltip: '前进',
                key: ValueKey('fs-forward-${pane.side}'),
                onPressed:
                    !canBrowse ||
                        pane.loading ||
                        working ||
                        pane.forward.isEmpty
                    ? null
                    : () => _refresh(
                        pane,
                        path: pane.forward.last,
                        historyStep: 1,
                      ),
                icon: const Icon(Icons.chevron_right, size: 18),
                visualDensity: VisualDensity.compact,
              ),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var depth = 0; depth <= pieces.length; depth++) ...[
                        if (depth > 0)
                          const Text('/', style: TextStyle(color: faint)),
                        TextButton(
                          key: ValueKey('fs-crumb-${pane.side}-$depth'),
                          onPressed:
                              !canBrowse ||
                                  pane.loading ||
                                  working ||
                                  depth == pieces.length
                              ? null
                              : () => _refresh(
                                  pane,
                                  path: pieces.take(depth).join('/'),
                                ),
                          child: Text(
                            depth == 0
                                ? (pane.name.isEmpty ? '共享目录' : pane.name)
                                : pieces[depth - 1],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
      ],
    );
  }

  Future<void> _edit(_Folder pane, String op) => _act(() async {
    final lease = pane.lease,
        directory = pane.path,
        selected = pane.selected.toList()..sort();
    if (op == 'delete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('永久删除 ${selected.length} 项？'),
          content: Text(
            '位置：${pane.local ? '本机' : '对方'} · ${pane.name}/$directory\n\n${selected.take(5).map(_leaf).join('\n')}${selected.length > 5 ? '\n…' : ''}\n\n包含所选文件夹内的全部内容。此操作不可撤销。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('fs-confirm-delete'),
              style: FilledButton.styleFrom(backgroundColor: danger),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('永久删除'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      await widget.rpc('fs.delete', {
        'side': pane.side,
        'lease': lease,
        'paths': selected,
        'recursive': true,
        'confirmed': true,
      });
    } else {
      var name = op == 'rename' ? _leaf(selected.single) : '';
      final chosen = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(op == 'rename' ? '重命名' : '新建文件夹'),
          content: TextFormField(
            key: const Key('fs-name'),
            initialValue: name,
            autofocus: true,
            onChanged: (v) => name = v,
            onFieldSubmitted: (value) => Navigator.pop(ctx, value),
            decoration: const InputDecoration(labelText: '名称'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, name),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (chosen == null || !mounted) return;
      if (chosen.trim().isEmpty ||
          chosen == '.' ||
          chosen == '..' ||
          chosen.contains(RegExp(r'[/\\]'))) {
        throw const RpcFailure('INVALID_REQUEST', 'name');
      }
      final path = _join(directory, chosen);
      await widget.rpc('fs.$op', {
        'side': pane.side,
        'lease': lease,
        if (op == 'mkdir') 'path': path,
        if (op == 'rename') ...{'from': selected.single, 'to': path},
      });
    }
    if (mounted) await _refresh(pane);
  });

  bool _canCopy(_Folder from, _Folder to) =>
      !working &&
      job['state'] != 'running' &&
      from.shared &&
      to.shared &&
      !from.loading &&
      !to.loading &&
      from.error == null &&
      to.error == null &&
      (from.local ? widget.maySend : widget.mayReceive);

  Future<void> _copy(_FileSelection pick, _Folder dest, String folder) async {
    if (pick.paths.isEmpty ||
        pick.source.lease != pick.lease ||
        !_canCopy(pick.source, dest)) {
      return;
    }
    await _act(() async {
      final result = await widget.rpc('fs.copy', {
        'side': pick.source.side,
        'paths': pick.paths,
        'base': pick.base,
        'destination': folder,
        'source_lease': pick.lease,
        'destination_lease': dest.lease,
      });
      if (!mounted) return;
      setState(() => job = {'job_id': result['job_id'], 'state': 'running'});
      await _poll();
    });
  }

  Widget _dropZone(_Folder dest, String path, Widget child) =>
      DragTarget<_FileSelection>(
        key: ValueKey('fs-drop-${dest.side}-$path'),
        onWillAcceptWithDetails: (d) =>
            d.data.source != dest &&
            d.data.source.lease == d.data.lease &&
            _canCopy(d.data.source, dest),
        onAcceptWithDetails: (d) => _copy(d.data, dest, path),
        builder: (_, candidates, _) => Stack(
          fit: StackFit.passthrough,
          children: [
            child,
            if (candidates.isNotEmpty)
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: primary.withValues(alpha: .08),
                      border: Border.all(color: primary, width: 2),
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );

  Widget _dragRow(_Folder source, String path, bool directory, Widget child) {
    final pick = _FileSelection(source, anchor: path);
    final selected = source.selected.contains(path)
        ? source.selected.length
        : 1;
    final row = Draggable<_FileSelection>(
      key: ValueKey('fs-drag-${source.side}-$path'),
      data: pick,
      onDragStarted: pick.capture,
      affinity: Axis.horizontal,
      maxSimultaneousDrags: _canCopy(source, source.local ? remote : local)
          ? 1
          : 0,
      feedback: Material(
        color: primary,
        elevation: 4,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            child: Text(
              selected > 1 ? '$selected 个项目' : _leaf(path),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ),
        ),
      ),
      child: child,
    );
    return directory ? _dropZone(source, path, row) : row;
  }

  Widget _pane(_Folder pane) {
    final dest = pane.local ? remote : local,
        write = pane.local || widget.maySend;
    final enabled = !working && pane.shared && !pane.loading;
    final canCopy = _canCopy(pane, dest) && pane.selected.isNotEmpty;
    Widget tool(String title, IconData icon, VoidCallback? onTap) => IconButton(
      tooltip: title,
      onPressed: onTap,
      icon: Icon(icon, size: 18),
      visualDensity: VisualDensity.compact,
    );
    final contents = Material(
      color: panel,
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: line),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 4, 4),
            child: Row(
              children: [
                Icon(
                  pane.local ? Icons.computer : Icons.devices_other,
                  size: 18,
                  color: primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    pane.local
                        ? (widget.localName.isEmpty
                              ? '本机文件夹'
                              : '本机 · ${widget.localName}')
                        : (widget.remoteName.isEmpty
                              ? '对方文件夹'
                              : '远端 · ${widget.remoteName}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                tool(
                  '刷新${pane.local ? '本机' : '对方'}',
                  Icons.refresh,
                  pane.loading ? null : () => _refresh(pane),
                ),
                if (pane.local && pane.shared)
                  tool('选择其他共享目录', Icons.folder_open, working ? null : _share),
                if (pane.local && pane.shared)
                  tool(
                    '停止共享',
                    Icons.link_off,
                    working
                        ? null
                        : () => _act(() async {
                            await widget.rpc('fs.unshare');
                            if (mounted) await _refresh(pane);
                          }),
                  ),
              ],
            ),
          ),
          if (pane.shared || pane.roots.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: _locations(pane),
            ),
          if (pane.shared)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      pane.selected.isEmpty
                          ? '${pane.entries.length} 项'
                          : '已选 ${pane.selected.length} 项',
                      style: const TextStyle(color: muted, fontSize: 12),
                    ),
                  ),
                  tool(
                    '新建文件夹',
                    Icons.create_new_folder_outlined,
                    enabled && write ? () => _edit(pane, 'mkdir') : null,
                  ),
                  tool(
                    '重命名',
                    Icons.edit_outlined,
                    enabled && write && pane.selected.length == 1
                        ? () => _edit(pane, 'rename')
                        : null,
                  ),
                  tool(
                    '删除所选',
                    Icons.delete_outline,
                    enabled && write && pane.selected.isNotEmpty
                        ? () => _edit(pane, 'delete')
                        : null,
                  ),
                ],
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: pane.loading
                ? const Center(child: CircularProgressIndicator())
                : pane.error != null
                ? Center(child: Text(pane.error!, textAlign: TextAlign.center))
                : !pane.shared
                ? Center(
                    child: pane.local
                        ? OutlinedButton.icon(
                            onPressed: working ? null : _share,
                            icon: const Icon(Icons.folder_open),
                            label: const Text('选择共享文件夹'),
                          )
                        : const Text('等待对方共享文件夹'),
                  )
                : !pane.local && !widget.mayReceive
                ? const Center(child: Text('对方仅开放接收文件'))
                : pane.entries.isEmpty
                ? const Center(
                    child: Text('空文件夹', style: TextStyle(color: muted)),
                  )
                : ListView.builder(
                    itemCount: pane.entries.length,
                    itemBuilder: (_, i) {
                      final e = pane.entries[i],
                          p = e['path'] as String,
                          dir = e['kind'] == 'directory',
                          regular = e['kind'] == 'file';
                      void select() {
                        setState(() {
                          if (!pane.selected.remove(p)) pane.selected.add(p);
                        });
                      }

                      final tile = ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                        ),
                        horizontalTitleGap: 4,
                        leading: Checkbox(
                          value: pane.selected.contains(p),
                          onChanged: dir || regular ? (_) => select() : null,
                        ),
                        title: Row(
                          children: [
                            Icon(
                              dir
                                  ? Icons.folder_outlined
                                  : regular
                                  ? Icons.insert_drive_file_outlined
                                  : Icons.link,
                              size: 16,
                              color: dir ? primary : muted,
                            ),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                _leaf(p),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                        trailing: dir
                            ? const Icon(Icons.chevron_right, size: 16)
                            : regular
                            ? Text(
                                _bytes((e['size'] as num?) ?? 0),
                                style: const TextStyle(
                                  color: muted,
                                  fontSize: 11,
                                ),
                              )
                            : null,
                        onTap: dir
                            ? () => _refresh(pane, path: p)
                            : regular
                            ? select
                            : null,
                      );
                      return dir || regular
                          ? _dragRow(pane, p, dir, tile)
                          : tile;
                    },
                  ),
          ),
          if (pane.shared)
            Padding(
              padding: const EdgeInsets.all(6),
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  key: Key('fs-copy-${pane.side}'),
                  onPressed: canCopy
                      ? () => _copy(
                          _FileSelection(pane)..capture(),
                          dest,
                          dest.path,
                        )
                      : null,
                  icon: Icon(
                    pane.local
                        ? Icons.upload_outlined
                        : Icons.download_outlined,
                    size: 17,
                  ),
                  label: Text(
                    '${pane.local ? '发送到对方' : '下载到本机'}${pane.selected.isEmpty ? '' : ' (${pane.selected.length})'}',
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    return _dropZone(pane, pane.path, contents);
  }

  @override
  Widget build(BuildContext context) {
    final state = job['state'],
        running = state == 'running',
        resumable = state == 'paused' || state == 'failed';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (failure != null)
          Text(failure!, style: const TextStyle(color: danger)),
        Expanded(
          child: LayoutBuilder(
            builder: (_, size) {
              if (size.maxWidth >= 650) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _pane(local)),
                    const SizedBox(width: 10),
                    Expanded(child: _pane(remote)),
                  ],
                );
              }
              return Column(
                children: [
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('本机')),
                      ButtonSegment(value: true, label: Text('对方')),
                    ],
                    selected: {showRemote},
                    onSelectionChanged: (s) =>
                        setState(() => showRemote = s.single),
                  ),
                  const SizedBox(height: 8),
                  Expanded(child: _pane(showRemote ? remote : local)),
                ],
              );
            },
          ),
        ),
        if (state != null && state != 'idle')
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${switch (state) {
                      'complete' => '已校验 ${job['files'] ?? 0} 个文件',
                      'paused' => '已暂停',
                      'failed' => '${job['path'] is String ? '“${_leaf(job['path'])}” · ' : ''}${_message(job['error'] ?? '')}',
                      _ => '正在传输',
                    }} · ${_bytes((job['bytes'] as num?) ?? 0)} / ${_bytes((job['total'] as num?) ?? 0)}${(job['skipped'] ?? 0) > 0 ? ' · 已跳过 ${job['skipped']} 项不可传输内容' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (running || resumable)
                  TextButton(
                    onPressed: working
                        ? null
                        : () => _act(() async {
                            await widget.rpc(
                              running ? 'fs.pause' : 'fs.resume',
                              {'job_id': job['job_id']},
                            );
                            await _poll();
                          }),
                    child: Text(running ? '暂停' : '继续传输'),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
