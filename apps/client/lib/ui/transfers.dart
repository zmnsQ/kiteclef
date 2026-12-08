import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';
import '../rpc/node_rpc_client.dart';
import 'design.dart';
import 'flat_art.dart';
import 'login.dart';
import 'devices.dart' show showPair;
import 'file_browser.dart';

String _size(num n) {
  if (n >= 1048576) return '${(n / 1048576).toStringAsFixed(1)} MB';
  if (n >= 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
  return '$n B';
}

Future<void> showFileBrowser(BuildContext context, DeskController d) async {
  final sid = d.sid;
  if (!d.ready || sid == null) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.all(18),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1060, maxHeight: 680),
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            children: [
              Row(
                children: [
                  const Expanded(child: TitleText('双栏文件管理', size: 20)),
                  IconButton(
                    tooltip: '关闭文件管理',
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: ListenableBuilder(
                  listenable: d,
                  builder: (_, _) {
                    if (!d.ready ||
                        d.sid != sid ||
                        (!d.canReceive('file') && !d.canSend('file'))) {
                      return const Center(child: Text('本次文件访问已结束'));
                    }
                    return sessionFileBrowser(d, sid);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget sessionFileBrowser(DeskController d, String sid) => FileBrowser(
  key: ValueKey(sid),
  localName: d.config.name,
  remoteName: d.visitorName,
  maySend: d.canSend('file'),
  mayReceive: d.canReceive('file'),
  pickDirectory: () => getDirectoryPath(confirmButtonText: '选择文件夹'),
  rpc: (method, [params = const {}]) {
    if (d.sid != sid || !d.ready) {
      throw const RpcFailure('FORBIDDEN', '文件访问已结束');
    }
    return d.active(method, params);
  },
);

// Ordinary desktop sessions deliberately do not request file permissions.
// Start the existing same-account file tool for the same peer, never reroute
// a file RPC to the viewer SID or request new scopes on that SID.
Obj? samePeerFileToolDevice(DeskController d) {
  final peer = d.peer;
  if (!d.ready ||
      d.sid == null ||
      peer == null ||
      d.isSessionHost ||
      d.sessionCapability != null ||
      d.viewingMobile ||
      !d.signedIn ||
      d.canSend('file') ||
      d.canReceive('file')) {
    return null;
  }
  return d.devices.where((device) {
    return device['device_id'] == peer &&
        device['device_id'] != d.identity?['device_id'] &&
        device['revoked'] != true &&
        device['presence'] == 'online' &&
        !isMobileShareHost(device['platform'] as String?);
  }).firstOrNull;
}

class SessionFileToolButton extends StatelessWidget {
  const SessionFileToolButton(this.d, {super.key});
  final DeskController d;

  @override
  Widget build(BuildContext context) {
    if (samePeerFileToolDevice(d) == null) return const SizedBox.shrink();
    final sid = d.sid;
    final attempt = d.sessionAttempt;
    return FilledButton.icon(
      key: const Key('open-session-file-tool'),
      icon: const Icon(Icons.folder_open_outlined, size: 17),
      label: const Text('打开文件传输'),
      onPressed: () async {
        // A stale button cannot open a tool for a replacement viewer session.
        if (d.sid != sid || d.sessionAttempt != attempt) return;
        final device = samePeerFileToolDevice(d);
        if (device != null) await showPair(context, d, device, forFile: true);
      },
    );
  }
}

class TransfersPage extends StatelessWidget {
  const TransfersPage(this.d, {super.key});
  final DeskController d;
  static const finished = {'已完成', '已拒绝', '失败', '会话已结束'};
  Future<void> _send(BuildContext context) => action(context, () async {
    final session = d.sid;
    final file = await openFile();
    if (file != null && d.ready && d.sid == session) {
      await d.sendFile(file.path);
    }
  });
  Future<void> _chooseDevice(BuildContext context) async {
    if (!d.signedIn &&
        (!await showAccountLogin(context, d) || !context.mounted)) {
      return;
    }
    final selected = await showDialog<Obj>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('选择设备传文件'),
        content: SizedBox(
          width: 360,
          child: ListenableBuilder(
            listenable: d,
            builder: (ctx, _) {
              final peers = d.devices
                  .where(
                    (item) =>
                        item['device_id'] != d.identity?['device_id'] &&
                        item['revoked'] != true &&
                        item['presence'] == 'online',
                  )
                  .toList();
              if (peers.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 18),
                  child: Text('暂无其他在线设备。请在另一台设备上打开应用并登录同一账号。'),
                );
              }
              return ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final item in peers)
                      ListTile(
                        leading: const Icon(
                          Icons.computer_rounded,
                          color: primary,
                        ),
                        title: Text(item['display_name'] as String? ?? '远程设备'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.pop(ctx, item),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => action(ctx, d.refresh),
            child: const Text('刷新设备'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (selected != null && context.mounted && d.sid == null) {
      await showPair(context, d, selected, forFile: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = {
      ...d.transferHistory,
      ...d.transfers,
    }.entries.toList().reversed.toList();
    final active = entries
        .where((item) => !finished.contains(item.value['state']))
        .toList();
    final history = entries
        .where((item) => finished.contains(item.value['state']))
        .toList();
    final separateFileTool = samePeerFileToolDevice(d) != null;
    Widget button() => separateFileTool
        ? SessionFileToolButton(d)
        : FilledButton.icon(
            key: const Key('transfer-connect'),
            onPressed: d.sid == null
                ? () => _chooseDevice(context)
                : d.ready && d.canSend('file')
                ? () => _send(context)
                : null,
            icon: Icon(
              d.sid == null
                  ? Icons.devices_rounded
                  : Icons.upload_file_outlined,
              size: 17,
            ),
            label: Text(d.sid == null ? '选择设备传文件' : '发送文件'),
          );
    Widget list(String title, List<MapEntry<String, Obj>> items) => ProductCard(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: TitleText(title, size: 17)),
              ChipLabel('${items.length}', color: muted),
            ],
          ),
          const Divider(height: 24),
          for (final e in items) _item(context, e.key, e.value),
        ],
      ),
    );
    return ListView(
      padding: const EdgeInsets.all(28),
      children: [
        PageTitle('传输中心', trailing: entries.isNotEmpty ? button() : null),
        if (d.ready &&
            d.sessionExtensions.contains('files') &&
            (d.canSend('file') || d.canReceive('file')))
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const Key('open-file-browser'),
              onPressed: () => showFileBrowser(context, d),
              icon: const Icon(Icons.folder_copy_outlined),
              label: const Text('双栏文件管理'),
            ),
          ),
        const SizedBox(height: 22),
        if (entries.isEmpty)
          ProductCard(
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 22, 16, 32),
              child: Column(
                children: [
                  const FlatIllustration(
                    icon: Icons.drive_file_move_outline,
                    size: 148,
                  ),
                  const SizedBox(height: 14),
                  const TitleText('还没有传输记录', size: 20),
                  const SizedBox(height: 8),
                  Text(
                    d.sid == null
                        ? '选择一台在线设备，向对方发送文件。'
                        : d.canSend('file')
                        ? '选择文件后可在此查看传输进度。'
                        : separateFileTool
                        ? '文件传输使用独立连接，不会断开当前远程桌面。'
                        : '本次会话未获得文件发送权限。',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: muted),
                  ),
                  const SizedBox(height: 18),
                  button(),
                ],
              ),
            ),
          ),
        if (active.isNotEmpty) list('传输队列', active),
        if (active.isNotEmpty && history.isNotEmpty) const SizedBox(height: 14),
        if (history.isNotEmpty) list('历史记录', history),
      ],
    );
  }

  Widget _item(BuildContext context, String id, Obj v) {
    final state = v['state'] ?? '准备中',
        n = v['size'] as num? ?? 0,
        offset = v['offset'] as num? ?? 0;
    final receive = v['inbound'] == true;
    Widget op(String name, String key) => TextButton(
      onPressed: d.ready && (receive ? d.canReceive('file') : d.canSend('file'))
          ? () => action(context, () => d.fileAction(id, key))
          : null,
      child: Text(name),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                receive ? Icons.south_west : Icons.north_east,
                size: 16,
                color: mint,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(v['name'] ?? '文件', overflow: TextOverflow.ellipsis),
              ),
              Text(state, style: const TextStyle(fontSize: 12, color: muted)),
            ],
          ),
          const SizedBox(height: 9),
          LinearProgressIndicator(
            value: state == '已完成'
                ? 1
                : n > 0
                ? (offset / n).clamp(0.0, 1.0)
                : 0,
            minHeight: 3,
          ),
          const SizedBox(height: 5),
          Text(
            "${receive ? '接收' : '发送'} · ${_size(offset)} / ${_size(n)}",
            style: const TextStyle(color: muted, fontSize: 12),
          ),
          if (state == '待审批')
            Wrap(children: [op('接受', 'accept'), op('拒绝', 'reject')]),
          if (!receive && state == '传输中') op('暂停', 'pause'),
          if (!receive && state == '已暂停') op('恢复', 'resume'),
          if (v['path'] case final String path)
            TextButton.icon(
              onPressed: () => Clipboard.setData(ClipboardData(text: path)),
              icon: const Icon(Icons.copy, size: 14),
              label: const Text('复制保存路径'),
            ),
          if (v['sha256'] is String && state == '已完成')
            const Text(
              'SHA-256 校验完成',
              style: TextStyle(color: mint, fontSize: 12),
            ),
        ],
      ),
    );
  }
}
