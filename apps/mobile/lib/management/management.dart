import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import '../core/native/native_bridge.dart';
import '../shell/design.dart';
import '../session/rtc_session.dart';
import 'controller.dart';

export 'controller.dart';

String _size(int n) {
  if (n >= 1 << 30) return '${(n / (1 << 30)).toStringAsFixed(1)} GiB';
  if (n >= 1 << 20) return '${(n / (1 << 20)).toStringAsFixed(1)} MiB';
  if (n >= 1024) return '${(n / 1024).toStringAsFixed(0)} KiB';
  return '$n B';
}

const _stateNames = {
  TransferState.queued: '排队中',
  TransferState.offered: '等待对方接收',
  TransferState.awaiting: '等待接收',
  TransferState.running: '传输中',
  TransferState.paused: '已暂停',
  TransferState.verifying: '正在校验',
  TransferState.complete: '已完成',
  TransferState.rejected: '已拒绝',
  TransferState.interrupted: '连接已中断',
  TransferState.revoked: '权限已撤回',
  TransferState.failed: '失败',
};
Future<void> _act(BuildContext context, Future<void> Function() action) async {
  try {
    await action();
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.toString().replaceFirst('Bad state: ', ''))),
      );
    }
  }
}

class _Segments extends StatelessWidget {
  const _Segments(this.tabs, this.index, this.onChange);
  final List<String> tabs;
  final int index;
  final ValueChanged<int> onChange;
  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: const Color(0xffefebe9),
      borderRadius: BorderRadius.circular(16),
    ),
    padding: const EdgeInsets.all(4),
    child: Row(
      children: [
        for (var i = 0; i < tabs.length; i++)
          Expanded(
            child: Semantics(
              selected: index == i,
              button: true,
              child: InkWell(
                borderRadius: BorderRadius.circular(13),
                onTap: () => onChange(i),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    color: index == i ? Colors.white : Colors.transparent,
                    borderRadius: BorderRadius.circular(13),
                    boxShadow: [
                      if (index == i)
                        const BoxShadow(
                          color: Color(0x12445548),
                          offset: Offset(0, 2),
                          blurRadius: 6,
                        ),
                    ],
                  ),
                  child: Text(
                    tabs[i],
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: index == i ? ink : muted,
                      fontWeight: index == i
                          ? FontWeight.bold
                          : FontWeight.w500,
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

class _Empty extends StatelessWidget {
  const _Empty(this.icon, this.title, {this.detail});
  final IconData icon;
  final String title;
  final String? detail;
  @override
  Widget build(BuildContext context) => Panel(
    Row(
      children: [
        Glyph(icon, color: muted),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (detail != null)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    detail!,
                    style: const TextStyle(
                      fontSize: 12,
                      color: muted,
                      height: 1.45,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

class TransferPage extends StatefulWidget {
  const TransferPage({super.key, required this.controller, required this.room});
  final RtcSession room;
  final ManagementController controller;
  @override
  State<TransferPage> createState() => _TransferState();
}

class _TransferState extends State<TransferPage> {
  late int index = widget.controller.pendingOffers > 0 ? 1 : 0;
  bool working = false;
  Future<void> _import(bool send) async {
    if (working) return;
    setState(() => working = true);
    await _act(context, () async {
      if (send) {
        final queued = await widget.controller.importForSend();
        if (queued && mounted) setState(() => index = 1);
      } else {
        await widget.controller.importFile();
      }
    });
    if (mounted) setState(() => working = false);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final manager = widget.controller;
      if (!manager.hasFileAccess(widget.room)) {
        return const Center(child: Text('本次文件共享已结束'));
      }
      final all = manager.transfers.where((t) => t.peer == widget.room.peer);
      final list = all.where((t) => t.terminal == (index == 2)).toList();
      return RefreshIndicator(
        onRefresh: manager.refreshLibrary,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            _Segments(
              [
                '文件库',
                '队列${all.any((t) => !t.terminal) ? ' · ${all.where((t) => !t.terminal).length}' : ''}',
                '历史',
              ],
              index,
              (i) => setState(() => index = i),
            ),
            const SizedBox(height: 18),
            if (index == 0) ...[
              Panel(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Glyph(
                          Icons.swap_vert_rounded,
                          color: Color(0xff337e80),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                manager.peerName ?? '移动文件传输',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              Text(
                                manager.canSend ? '已获准发送文件' : '已获准接收文件',
                                style: const TextStyle(
                                  color: muted,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (manager.canSend) ...[
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: working ? null : () => _import(true),
                              icon: const Icon(
                                Icons.north_east_rounded,
                                size: 18,
                              ),
                              label: const Text('发送文件'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: working ? null : () => _import(false),
                              icon: const Icon(
                                Icons.file_open_outlined,
                                size: 18,
                              ),
                              label: const Text('系统文件'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              section('本机文件', detail: '${manager.library.length} 项'),
              if (manager.library.isEmpty)
                const _Empty(
                  Icons.folder_open_rounded,
                  '文件库为空',
                  detail: '从系统文件导入，或在队列中接收对方的文件。',
                )
              else
                Panel(
                  Column(
                    children: [
                      for (final file in manager.library)
                        _LocalFile(file, manager, widget.room),
                    ],
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 4,
                  ),
                ),
              if (manager.canBrowse) ...[
                section('远端文件'),
                _RemoteBrowser(manager),
              ],
            ] else ...[
              section(index == 1 ? '传输队列' : '传输记录', detail: '${list.length} 项'),
              if (list.isEmpty)
                _Empty(
                  index == 1 ? Icons.inbox_outlined : Icons.history_rounded,
                  index == 1 ? '队列已清空' : '还没有传输记录',
                ),
              for (final item in list)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _TransferTile(item, manager),
                ),
            ],
            if (manager.error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  manager.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _LocalFile extends StatelessWidget {
  const _LocalFile(this.file, this.manager, this.room);
  final RtcSession room;
  final File file;
  final ManagementController manager;
  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Glyph(
      Icons.insert_drive_file_outlined,
      color: Color(0xff7e6a40),
      size: 36,
    ),
    title: Text(
      file.uri.pathSegments.last,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ),
    trailing: PopupMenuButton<String>(
      tooltip: '文件操作',
      onSelected: (value) => _act(context, () async {
        if (value == 'send') {
          if (manager.hasFileAccess(room)) await manager.queue(file);
        } else {
          await NativeBridge.exportFile(file.path);
        }
      }),
      itemBuilder: (_) => [
        if (manager.canSend)
          const PopupMenuItem(value: 'send', child: Text('发送给当前设备')),
        const PopupMenuItem(value: 'save', child: Text('导出到系统文件')),
      ],
    ),
  );
}

class _TransferTile extends StatelessWidget {
  const _TransferTile(this.t, this.manager);
  final FileTransfer t;
  final ManagementController manager;
  @override
  Widget build(BuildContext context) {
    final progress = t.size == 0
        ? (t.state == TransferState.complete ? 1.0 : 0.0)
        : t.done / t.size;
    return Panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Glyph(
                t.upload ? Icons.north_east_rounded : Icons.south_west_rounded,
                color: t.upload ? accent : const Color(0xff527993),
                size: 36,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.name,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      '${t.upload ? '发往' : '来自'} ${t.peerName}',
                      style: const TextStyle(color: muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Text(
                _stateNames[t.state]!,
                style: const TextStyle(fontSize: 12, color: muted),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (t.state == TransferState.running ||
              t.state == TransferState.paused ||
              t.state == TransferState.verifying) ...[
            LinearProgressIndicator(
              value: progress.clamp(0, 1).toDouble(),
              borderRadius: BorderRadius.circular(3),
              minHeight: 5,
              backgroundColor: const Color(0xffefe7e3),
            ),
            const SizedBox(height: 5),
            Text(
              '${_size(t.done)} / ${_size(t.size)}',
              style: const TextStyle(fontSize: 11, color: muted),
            ),
          ] else
            Text(
              '${_size(t.size)}  ·  ${t.time.month}/${t.time.day} ${t.time.hour.toString().padLeft(2, '0')}:${t.time.minute.toString().padLeft(2, '0')}',
              style: const TextStyle(fontSize: 11, color: muted),
            ),
          if (t.state == TransferState.awaiting)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => _act(context, () => manager.reject(t)),
                  child: const Text('拒绝'),
                ),
                FilledButton.tonal(
                  onPressed: () => _act(context, () => manager.accept(t)),
                  child: const Text('接收'),
                ),
              ],
            )
          else if (t.upload &&
              (t.state == TransferState.running ||
                  t.state == TransferState.paused))
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => _act(
                  context,
                  () => t.state == TransferState.running
                      ? manager.pause(t)
                      : manager.resume(t),
                ),
                child: Text(t.state == TransferState.running ? '暂停' : '继续'),
              ),
            ),
          if (manager.canRetry(t))
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () => _act(context, () => manager.retry(t)),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试传输'),
              ),
            ),
          if (t.detail != null)
            Text(t.detail!, style: const TextStyle(color: muted, fontSize: 12)),
        ],
      ),
    );
  }
}

/// Lists physical gamepads only while the negotiated session can forward them.
class SessionGamepads extends StatefulWidget {
  const SessionGamepads({
    super.key,
    required this.controller,
    required this.room,
  });
  final ManagementController controller;
  final RtcSession room;

  @override
  State<SessionGamepads> createState() => _SessionGamepadsState();
}

class _SessionGamepadsState extends State<SessionGamepads> {
  List<NativePeripheral> devices = [];
  Timer? timer;
  bool checking = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    // Android's input device list can change without a button or axis event.
    timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  Future<void> _refresh() async {
    if (checking || !widget.controller.canForwardPads(widget.room)) return;
    checking = true;
    try {
      final inventory = await NativeBridge.peripherals();
      if (mounted) {
        setState(
          () => devices = inventory.where((d) => d.kind == 'gamepad').toList(),
        );
      }
    } catch (_) {
      if (mounted && devices.isNotEmpty) setState(() => devices = []);
    } finally {
      checking = false;
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final manager = widget.controller, pads = manager.pads;
      if (!manager.canForwardPads(widget.room)) return const SizedBox.shrink();
      return Column(
        children: [
          for (final device in devices)
            SwitchListTile(
              secondary: const Icon(Icons.sports_esports_outlined),
              title: Text(device.name),
              subtitle: Text('将物理手柄共享给 ${widget.room.peerName}'),
              value: pads.slotOf(device.id) != null,
              onChanged: (on) => _act(context, () async {
                if (!manager.canForwardPads(widget.room)) return;
                if (on) {
                  final current = await NativeBridge.peripherals();
                  if (!mounted || !manager.canForwardPads(widget.room)) return;
                  if (!current.any(
                    (d) => d.kind == 'gamepad' && d.id == device.id,
                  )) {
                    await _refresh();
                    return;
                  }
                  await pads.enable(device.id);
                } else {
                  await pads.disable(device.id);
                }
              }),
            ),
        ],
      );
    },
  );
}

class _RemoteBrowser extends StatelessWidget {
  const _RemoteBrowser(this.manager);
  final ManagementController manager;
  @override
  Widget build(BuildContext context) {
    final path = manager.remotePath, entries = manager.remoteEntries;
    final parent = path.split('/')..removeLast();
    return Panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (path.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.arrow_back_rounded),
                  tooltip: '上级目录',
                  onPressed: manager.browsing
                      ? null
                      : () => _act(
                          context,
                          () => manager.browse(parent.join('/')),
                        ),
                ),
              Expanded(
                child: Text(
                  path.isEmpty ? '共享文件夹' : path,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: entries == null ? '浏览远端目录' : '刷新远端目录',
                icon: Icon(
                  entries == null
                      ? Icons.folder_open_rounded
                      : Icons.refresh_rounded,
                ),
                onPressed: manager.browsing
                    ? null
                    : () => _act(context, () => manager.browse(path)),
              ),
            ],
          ),
          if (manager.browsing) const LinearProgressIndicator(),
          if (manager.remoteError.isNotEmpty)
            Text(
              manager.remoteError,
              style: const TextStyle(color: muted, fontSize: 12),
            )
          else if (entries == null)
            TextButton.icon(
              onPressed: manager.browsing
                  ? null
                  : () => _act(context, () => manager.browse()),
              icon: const Icon(Icons.folder_open_rounded),
              label: const Text('读取远端文件夹'),
            )
          else if (entries.isEmpty)
            const Text('文件夹为空', style: TextStyle(color: muted, fontSize: 12))
          else
            for (final item in entries)
              ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: Glyph(
                  item['kind'] == 'directory'
                      ? Icons.folder_outlined
                      : Icons.description_outlined,
                  color: const Color(0xff697a93),
                  size: 32,
                ),
                title: Text(
                  (item['path'] as String).split('/').last,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: item['kind'] == 'file'
                    ? Text(_size(item['size']))
                    : null,
                trailing: item['kind'] == 'directory'
                    ? const Icon(Icons.chevron_right_rounded)
                    : null,
                onTap: item['kind'] == 'directory' && !manager.browsing
                    ? () => _act(context, () => manager.browse(item['path']))
                    : null,
              ),
        ],
      ),
    );
  }
}
