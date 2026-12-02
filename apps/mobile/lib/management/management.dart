import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../core/native/native_bridge.dart';
import '../shell/design.dart';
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
  const _Empty(this.icon, this.title, {this.detail}) : image = null;
  const _Empty.art(this.image, this.title, {this.detail}) : icon = null;
  final String? image;
  final IconData? icon;
  final String title;
  final String? detail;
  @override
  Widget build(BuildContext context) => Panel(
    Row(
      children: [
        if (image != null) BrandArtwork(image!, size: 42) else Glyph(icon!),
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
  const TransferPage({super.key, required this.controller});
  final ManagementController controller;
  @override
  State<TransferPage> createState() => _TransferState();
}

class _TransferState extends State<TransferPage> {
  int index = 0;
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
      final manager = widget.controller, all = manager.transfers;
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
                                manager.canSend ? '已获准发送文件' : '连接设备并获得文件权限后可发送',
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
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: working || !manager.canSend
                                ? null
                                : () => _import(true),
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
                        _LocalFile(file, manager),
                    ],
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 4,
                  ),
                ),
              section('远端文件'),
              if (manager.canBrowse)
                _RemoteBrowser(manager)
              else
                _Empty(
                  Icons.cloud_outlined,
                  manager.peerName == null
                      ? '等待设备连接'
                      : manager.advertisesFs
                      ? '当前会话未获目录授权'
                      : '远端目录未开放',
                  detail: manager.peerName == null
                      ? null
                      : '对方仍可在会话授权范围内主动发送文件。',
                ),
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
  const _LocalFile(this.file, this.manager);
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
          await manager.queue(file);
        } else {
          await NativeBridge.exportFile(file.path);
        }
      }),
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'send',
          enabled: manager.canSend,
          child: const Text('发送给当前设备'),
        ),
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

class PeripheralsPage extends StatefulWidget {
  const PeripheralsPage({super.key, required this.controller});
  final ManagementController controller;
  @override
  State<PeripheralsPage> createState() => _PeripheralsState();
}

class _PeripheralsState extends State<PeripheralsPage> {
  var index = 0;
  bool checking = false;
  String? readError;
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(PeripheralsPage old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) _refresh();
  }

  Future<void> _refresh() async {
    if (checking) return;
    checking = true;
    try {
      await widget.controller.refreshPeripherals();
      readError = null;
    } catch (_) {
      readError = '系统外设列表读取失败';
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final manager = widget.controller;
      return RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
          children: [
            _Segments(
              const ['USB 与手柄', '端口映射'],
              index,
              (v) => setState(() => index = v),
            ),
            if (index == 0) ...[
              section('本机外设', detail: '${manager.peripherals.length} 台'),
              if (manager.peripherals.isEmpty)
                _Empty(
                  Icons.sports_esports_outlined,
                  readError ?? (checking ? '正在检测外设' : '未发现外接设备'),
                  detail: '连接兼容的 USB 设备或蓝牙手柄后，下拉刷新。',
                )
              else
                Panel(
                  Column(
                    children: [
                      for (final p in manager.peripherals)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Glyph(
                            p.kind == 'gamepad'
                                ? Icons.sports_esports_outlined
                                : Icons.usb_rounded,
                          ),
                          title: Text(p.name),
                          subtitle: Text(
                            p.kind == 'gamepad' ? '物理手柄 · 查看输入' : 'USB 设备',
                          ),
                          trailing: const StatusPill('已连接', online: true),
                          onTap: p.kind == 'gamepad'
                              ? () => showModalBottomSheet<void>(
                                  context: context,
                                  showDragHandle: true,
                                  builder: (_) => _GamepadDetails(p, manager),
                                )
                              : null,
                        ),
                    ],
                  ),
                ),
              section('外设共享'),
              Panel(
                Column(
                  children: [
                    _linkRow(
                      Icons.upload_rounded,
                      '本机 → 远端',
                      manager.peerName == null ? '等待远端设备连接' : '当前会话未协商 USB 转发',
                    ),
                    const Divider(height: 22),
                    _linkRow(
                      Icons.download_rounded,
                      '远端 → 本机',
                      manager.peerName == null
                          ? '等待远端设备连接'
                          : '对端尚未发布可挂载的 USB 外设',
                    ),
                  ],
                ),
              ),
            ] else ...[
              section('TCP 端口规则', detail: '${manager.rules.length} 条'),
              if (manager.rules.isEmpty)
                const _Empty.art(
                  'nav_tunnel',
                  '还没有端口规则',
                  detail: '为本机和对端的固定回环端口配置映射。',
                ),
              for (final rule in manager.rules)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Panel(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const BrandArtwork('nav_tunnel', size: 36),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                rule.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline),
                              tooltip: '删除规则',
                              onPressed: () =>
                                  _act(context, () => manager.removeRule(rule)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          rule.fromLocal
                              ? '本机 ${rule.local} → 远端 ${rule.remote}'
                              : '远端 ${rule.remote} → 本机 ${rule.local}',
                          style: const TextStyle(fontSize: 14),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            rule.enabled ? '规则已启用' : '规则已停用',
                            style: const TextStyle(fontSize: 14),
                          ),
                          subtitle: Text(
                            rule.enabled
                                ? (manager.peerName == null
                                      ? '等待兼容会话，尚未监听'
                                      : '对端未协商映射通道，尚未监听')
                                : '端口未监听',
                            style: const TextStyle(fontSize: 12),
                          ),
                          value: rule.enabled,
                          onChanged: (v) => _act(
                            context,
                            () => manager.setRuleEnabled(rule, v),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              FilledButton.icon(
                icon: const Icon(Icons.add_rounded),
                label: const Text('添加端口规则'),
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  showDragHandle: true,
                  builder: (_) => _RuleForm(manager),
                ),
              ),
            ],
          ],
        ),
      );
    },
  );
  Widget _linkRow(IconData icon, String title, String subtitle) => Row(
    children: [
      Glyph(icon, color: const Color(0xff5d6d81), size: 36),
      const SizedBox(width: 12),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(subtitle, style: const TextStyle(fontSize: 12, color: muted)),
          ],
        ),
      ),
    ],
  );
}

class _RuleForm extends StatefulWidget {
  const _RuleForm(this.manager);
  final ManagementController manager;
  @override
  State<_RuleForm> createState() => _RuleFormState();
}

class _RuleFormState extends State<_RuleForm> {
  final name = TextEditingController(),
      local = TextEditingController(),
      remote = TextEditingController();
  int direction = 0;
  bool saving = false;
  String? error;
  @override
  void dispose() {
    name.dispose();
    local.dispose();
    remote.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        20,
        6,
        20,
        18 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '添加端口规则',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 22),
          ),
          const SizedBox(height: 14),
          _Segments(
            const ['本机 → 远端', '远端 → 本机'],
            direction,
            (i) => setState(() => direction = i),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: name,
            maxLength: 48,
            decoration: const InputDecoration(
              labelText: '规则名称',
              hintText: '例如 工作站服务',
            ),
          ),
          Row(
            children: [
              Expanded(child: _port(local, '本机端口')),
              const SizedBox(width: 12),
              Expanded(child: _port(remote, '远端端口')),
            ],
          ),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: saving
                  ? null
                  : () async {
                      setState(() => saving = true);
                      try {
                        await widget.manager.addRule(
                          name.text,
                          int.tryParse(local.text) ?? 0,
                          int.tryParse(remote.text) ?? 0,
                          direction == 0,
                        );
                        if (context.mounted) Navigator.pop(context);
                      } catch (e) {
                        if (mounted) {
                          setState(
                            () => error = e.toString().replaceFirst(
                              'Bad state: ',
                              '',
                            ),
                          );
                        }
                      } finally {
                        if (mounted) setState(() => saving = false);
                      }
                    },
              child: const Text('保存规则'),
            ),
          ),
        ],
      ),
    ),
  );
  Widget _port(TextEditingController c, String label) => TextField(
    controller: c,
    keyboardType: TextInputType.number,
    inputFormatters: [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(5),
    ],
    decoration: InputDecoration(labelText: label),
  );
}

class _GamepadDetails extends StatefulWidget {
  const _GamepadDetails(this.device, this.manager);
  final ManagementController manager;
  final NativePeripheral device;
  @override
  State<_GamepadDetails> createState() => _GamepadDetailsState();
}

class _GamepadDetailsState extends State<_GamepadDetails> {
  late final Stream<Map<String, dynamic>> input = NativeBridge.gamepadEvents
      .where((e) => e['id'] == widget.device.id);
  String? feedback;
  @override
  Widget build(BuildContext context) => SafeArea(
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
      child: StreamBuilder<Map<String, dynamic>>(
        stream: input,
        builder: (context, snapshot) {
          final state = snapshot.data;
          final bits = state?['buttons'] as int? ?? 0;
          const names = [
            'A',
            'B',
            'X',
            'Y',
            'L1',
            'R1',
            '返回',
            '开始',
            'L3',
            'R3',
            '↑',
            '↓',
            '←',
            '→',
          ];
          final pressed = [
            for (int i = 0; i < names.length; i++)
              if (bits & (1 << i) != 0) names[i],
          ];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.device.name,
                style: const TextStyle(
                  fontSize: 21,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                snapshot.hasError
                    ? '读取手柄状态失败'
                    : state == null
                    ? '拨动摇杆或按下按钮以查看输入'
                    : pressed.isEmpty
                    ? '按钮已释放'
                    : '按住 ${pressed.join(" · ")}',
                style: const TextStyle(color: muted),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  for (final pair in [('l', '左摇杆'), ('r', '右摇杆')])
                    Column(
                      children: [
                        Container(
                          width: 76,
                          height: 76,
                          padding: const EdgeInsets.all(8),
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0xffefeae7),
                          ),
                          child: Align(
                            alignment: Alignment(
                              (state?['${pair.$1}x'] as num? ?? 0)
                                  .clamp(-1, 1)
                                  .toDouble(),
                              (state?['${pair.$1}y'] as num? ?? 0)
                                  .clamp(-1, 1)
                                  .toDouble(),
                            ),
                            child: Container(
                              width: 23,
                              height: 23,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: accent,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 7),
                        Text(
                          pair.$2,
                          style: const TextStyle(fontSize: 12, color: muted),
                        ),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 16),
              for (final trigger in [('lt', 'L2'), ('rt', 'R2')])
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 28,
                        child: Text(
                          trigger.$2,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      Expanded(
                        child: LinearProgressIndicator(
                          value: (state?[trigger.$1] as num? ?? 0)
                              .clamp(0, 1)
                              .toDouble(),
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
              ListenableBuilder(
                listenable: widget.manager,
                builder: (context, _) {
                  final pads = widget.manager.pads,
                      id = widget.device.id,
                      slot = pads.slotOf(id);
                  return SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('转发到远端设备'),
                    subtitle: Text(
                      slot != null
                          ? '正在共享 · 手柄 $slot'
                          : pads.canForward
                          ? '通过当前会话共享此手柄'
                          : '需要支持手柄的会话及输入授权',
                    ),
                    value: slot != null,
                    onChanged: slot == null && !pads.canForward
                        ? null
                        : (on) => _act(
                            context,
                            () => on ? pads.enable(id) : pads.disable(id),
                          ),
                  );
                },
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.vibration_rounded),
                label: const Text('测试手柄振动'),
                onPressed: () => _act(context, () async {
                  final ok = await NativeBridge.rumbleGamepad(
                    widget.device.id,
                    low: .3,
                    high: .12,
                    durationMs: 150,
                  );
                  if (mounted) {
                    setState(() => feedback = ok ? '振动指令已发送' : '此手柄未开放振动反馈');
                  }
                }),
              ),
              if (feedback != null)
                Text(
                  feedback!,
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
            ],
          );
        },
      ),
    ),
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
