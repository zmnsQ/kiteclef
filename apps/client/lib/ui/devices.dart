import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'local_role.dart';
import 'login.dart';
import 'assistance_state.dart';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;

part 'device_cards.dart';

int compareDirectoryDevices(Obj a, Obj b) {
  final onlineA = a['presence'] == 'online';
  final onlineB = b['presence'] == 'online';
  if (onlineA != onlineB) return onlineA ? -1 : 1;
  return (a['display_name'] ?? '').toString().toLowerCase().compareTo(
    (b['display_name'] ?? '').toString().toLowerCase(),
  );
}

IconData platformIcon(String? os) => switch (os) {
  'macos' => Icons.laptop_mac,
  'linux' => Icons.computer,
  'windows' => Icons.desktop_windows_outlined,
  'android' || 'ios' => Icons.smartphone_outlined,
  _ => Icons.devices_outlined,
};
String osName(String? os) => switch (os) {
  'macos' => 'macOS',
  'linux' => 'Linux',
  'windows' => 'Windows',
  'android' => 'Android',
  'ios' => 'iOS',
  _ => '未知平台',
};

class IdentityCard extends StatelessWidget {
  const IdentityCard(this.d, {super.key, this.detail = false});
  final DeskController d;
  final bool detail;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      const Icon(Icons.computer_outlined, color: mint, size: 30),
      const SizedBox(width: 14),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              d.config.name.isEmpty ? '这台设备' : d.config.name,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
            ),
            if (detail)
              Text(
                d.allowIncoming ? '可接收远程访问请求' : '已关闭远程访问',
                style: const TextStyle(color: muted, fontSize: 13),
              ),
          ],
        ),
      ),
    ],
  );
}

Future<void> showIdentity(BuildContext context, DeskController d) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('本机信息'),
        content: SizedBox(width: 340, child: IdentityCard(d, detail: true)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('完成'),
          ),
        ],
      ),
    );

class DevicesPage extends StatefulWidget {
  const DevicesPage(
    this.d, {
    super.key,
    required this.onAssist,
    this.selectedDeviceId,
    this.onShowAll,
    this.onSelectDevice,
  });
  final DeskController d;
  final VoidCallback onAssist;
  final String? selectedDeviceId;
  final VoidCallback? onShowAll;
  final ValueChanged<String>? onSelectDevice;
  @override
  State<DevicesPage> createState() => _DeviceState();
}

class _DeviceState extends State<DevicesPage> {
  String term = '';
  bool onlineOnly = false;
  String? detail;
  @override
  void initState() {
    super.initState();
    detail = widget.selectedDeviceId;
  }

  @override
  void didUpdateWidget(DevicesPage old) {
    super.didUpdateWidget(old);
    if (old.selectedDeviceId != widget.selectedDeviceId) {
      detail = widget.selectedDeviceId;
    }
  }

  void select(String id) {
    setState(() => detail = id);
    widget.onSelectDevice?.call(id);
  }

  void back() {
    setState(() => detail = null);
    widget.onShowAll?.call();
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.d;
    final entries = d.signedIn
        ? d.devices.where((e) => e['revoked'] != true).toList()
        : <Obj>[];
    final me = d.identity?['device_id'];
    final local = entries.where((e) => e['device_id'] == me).firstOrNull;
    final selected = entries
        .where((e) => e['device_id'] == detail && detail != null)
        .firstOrNull;
    if (selected != null) {
      return _DeviceDetails(
        d,
        selected,
        isLocal: selected['device_id'] == me,
        onBack: back,
      );
    }
    final all = entries.where((e) => e['device_id'] != me).toList()
      ..sort(compareDirectoryDevices);
    final found = all
        .where(
          (e) =>
              (!onlineOnly || e['presence'] == 'online') &&
              (e['display_name'] ?? '').toString().toLowerCase().contains(
                term.trim().toLowerCase(),
              ),
        )
        .toList();
    final computers = found
        .where((e) => !['android', 'ios'].contains(e['platform']))
        .toList();
    final mobile = found
        .where((e) => ['android', 'ios'].contains(e['platform']))
        .toList();
    return LayoutBuilder(
      builder: (context, b) {
        final tiny = b.maxWidth < 470, pad = tiny ? 18.0 : 30.0;
        return ColoredBox(
          color: bg,
          child: ListView(
            padding: EdgeInsets.fromLTRB(pad, 27, pad, 32),
            children: [
              PageTitle(
                '全部设备',
                trailing: IconButton(
                  tooltip: '刷新设备',
                  onPressed: d.guestStarting || d.guestReconnecting
                      ? null
                      : () => action(
                          context,
                          d.signedIn
                              ? d.refresh
                              : () => d.startGuest(force: true),
                        ),
                  icon: const Icon(Icons.refresh_rounded, size: 19),
                ),
              ),
              const SizedBox(height: 22),
              if (term.trim().isEmpty) ...[
                _LocalCard(
                  d,
                  local ??
                      {
                        'display_name': d.config.name,
                        'platform': defaultTargetPlatform.name.toLowerCase(),
                        'presence': d.authenticated ? 'online' : 'offline',
                      },
                  onDetails: () {
                    if (local != null) {
                      select(local['device_id']);
                    } else {
                      showIdentity(context, d);
                    }
                  },
                ),
                const SizedBox(height: 24),
              ],
              if (!d.signedIn)
                Surface(
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const TitleText('我的设备', size: 18),
                      const SizedBox(height: 6),
                      const Text(
                        '登录后可访问账号设备，或使用协助码连接另一台电脑。',
                        style: TextStyle(color: muted),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 8,
                        children: [
                          FilledButton.icon(
                            key: const Key('guest-connect'),
                            onPressed: () => showAccountLogin(context, d),
                            icon: const Icon(Icons.devices_rounded, size: 17),
                            label: const Text('连接设备'),
                          ),
                          TextButton(
                            onPressed: widget.onAssist,
                            child: const Text('远程协助'),
                          ),
                        ],
                      ),
                    ],
                  ),
                )
              else ...[
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10,
                  runSpacing: 6,
                  children: [
                    SizedBox(
                      width: (b.maxWidth - 2 * pad).clamp(0, 260).toDouble(),
                      height: 36,
                      child: TextField(
                        onChanged: (v) => setState(() => term = v),
                        style: const TextStyle(fontSize: 13),
                        decoration: const InputDecoration(
                          hintText: '搜索设备',
                          prefixIcon: Icon(Icons.search_rounded, size: 18),
                        ),
                      ),
                    ),
                    FilterChip(
                      label: const Text('仅看在线', style: TextStyle(fontSize: 12)),
                      selected: onlineOnly,
                      onSelected: (v) => setState(() => onlineOnly = v),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                for (final group in [('电脑', computers), ('手机与平板', mobile)])
                  if (group.$2.isNotEmpty) ...[
                    _GroupTitle(group.$1, count: group.$2.length),
                    LayoutBuilder(
                      builder: (context, constraints) {
                        const gap = 12.0;
                        final room = constraints.maxWidth;
                        final cols = room >= 840
                            ? 3
                            : room >= 460
                            ? 2
                            : 1;
                        final width = (room - (cols - 1) * gap) / cols;
                        return Wrap(
                          spacing: gap,
                          runSpacing: gap,
                          children: [
                            for (final item in group.$2)
                              SizedBox(
                                width: width,
                                child: _RemoteCard(
                                  d,
                                  item,
                                  onDetails: () => select(item['device_id']),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 22),
                  ],
                if (found.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Column(
                      children: [
                        Icon(
                          all.isEmpty
                              ? Icons.devices_other_outlined
                              : Icons.search_off_rounded,
                          size: 31,
                          color: faint,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          all.isEmpty ? '还没有其他设备' : '没有符合条件的设备',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        if (all.isEmpty) ...[
                          const SizedBox(height: 5),
                          const Text(
                            '在其他设备上登录同一账号，即可在这里访问。',
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                          const SizedBox(height: 7),
                          TextButton(
                            onPressed: widget.onAssist,
                            child: const Text('使用协助码连接'),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _GroupTitle extends StatelessWidget {
  const _GroupTitle(this.title, {this.count});
  final String title;
  final int? count;
  @override
  Widget build(BuildContext context) => Container(
    height: 32,
    alignment: Alignment.centerLeft,
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: line)),
    ),
    child: Row(
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: muted,
          ),
        ),
        if (count != null) ...[
          const SizedBox(width: 7),
          Text('$count', style: const TextStyle(color: faint, fontSize: 12)),
        ],
      ],
    ),
  );
}

class _DeviceMark extends StatelessWidget {
  const _DeviceMark(this.os, {this.large = false, this.online = true});
  final String? os;
  final bool large, online;
  @override
  Widget build(BuildContext context) {
    final color = online ? primary : muted;
    return Container(
      width: large ? 68 : 38,
      height: large ? 68 : 38,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: online ? selectedSurface : panel2,
        borderRadius: BorderRadius.circular(large ? 14 : 9),
      ),
      child: Icon(platformIcon(os), size: large ? 34 : 21, color: color),
    );
  }
}

const changedDeviceNotice =
    '这台设备的身份发生了变化，连接已暂停。确认对方重新安装或更换设备后，可在设备详情的“连接安全”中忘记旧记录。';

String connectionMessage(Object failure) {
  final code = failure is RpcFailure ? failure.code : '';
  return switch (code) {
    'IDENTITY_MISMATCH' => changedDeviceNotice,
    'EXPIRED' ||
    'NOT_FOUND' ||
    'INVALID_CODE' ||
    'GRANT_EXPIRED' => '请求已失效，请向对方获取新的协助码。',
    'RATE_LIMITED' => '尝试过于频繁，请稍后再试。',
    'CONFLICT' => '设备正在处理其他连接，请稍后再试。',
    'FORBIDDEN' || 'PERMISSION_DENIED' => '本次访问未获允许，请与对方确认。',
    'OFFLINE' || 'DEVICE_OFFLINE' => '对方设备已离线。',
    _ => '连接未能完成，请确认设备在线后重试。',
  };
}

bool _identityChanged(DeskController d, String id, Object? directoryKey) {
  final saved = d.paired(id);
  return saved != null && directoryKey is String && saved != directoryKey;
}

Future<void> _showRemoteIdentity(
  BuildContext context,
  DeskController d,
  Obj device,
) async {
  final id = device['device_id'] as String;
  final remembered = d.paired(id) != null;
  final changed = _identityChanged(d, id, device['public_key']);
  final forget = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('连接安全'),
      content: Text(
        changed
            ? '这台设备的身份发生了变化，当前已暂停连接。请先与设备所有者确认是否重新安装了应用或更换了设备。'
            : remembered
            ? '已记住这台设备。设备身份发生变化时，连接会自动暂停。'
            : '首次连接成功后，这台设备将自动记入受信任设备。',
      ),
      actions: [
        if (remembered)
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('忘记这台设备', style: TextStyle(color: danger)),
          ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('完成'),
        ),
      ],
    ),
  );
  if (forget != true || !context.mounted) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('忘记旧设备记录？'),
      content: const Text('下次连接将重新信任对方。请先确认对方设备的变更来自设备所有者。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('确认忘记'),
        ),
      ],
    ),
  );
  if (confirmed == true && context.mounted) {
    try {
      await d.forgetPairing(id);
    } catch (_) {
      if (context.mounted) message(context, '旧记录仍已保留，请稍后重试。');
    }
  }
}

class _DeviceDetails extends StatelessWidget {
  const _DeviceDetails(
    this.d,
    this.device, {
    required this.isLocal,
    required this.onBack,
  });
  final DeskController d;
  final Obj device;
  final bool isLocal;
  final VoidCallback onBack;

  Future<void> revoke(BuildContext context) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('吊销设备身份？'),
        content: Text(
          '「${device['display_name'] ?? '该设备'}」的活动会话将关闭，此设备需要重新注册。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('吊销设备'),
          ),
        ],
      ),
    );
    if (yes == true) {
      await d.revoke(device['device_id'] as String);
      if (context.mounted) onBack();
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = device['device_id'] as String,
        online = device['presence'] == 'online';
    final os = device['platform'] as String?,
        name = device['display_name'] as String? ?? '设备';
    final mobile = ['android', 'ios'].contains(os);
    void identity() {
      if (isLocal) {
        showIdentity(context, d);
      } else {
        _showRemoteIdentity(context, d, device);
      }
    }

    return ColoredBox(
      color: panel,
      child: LayoutBuilder(
        builder: (ctx, b) {
          final pad = b.maxWidth < 460 ? 18.0 : 28.0,
              room = b.maxWidth - 2 * pad;
          final compact = room < 505;
          final art = mobile
              ? Center(child: _DeviceMark(os, large: true, online: online))
              : Image.asset(
                  'assets/studio/empty_devices.png',
                  fit: BoxFit.contain,
                  alignment: Alignment.centerRight,
                  semanticLabel: '电脑硬件示意',
                  errorBuilder: (_, _, _) => Center(
                    child: _DeviceMark(os, large: true, online: online),
                  ),
                );
          final profile = Padding(
            padding: EdgeInsets.all(compact ? 20 : 26),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(platformIcon(os), size: 15, color: muted),
                    const SizedBox(width: 6),
                    Text(
                      osName(os),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: muted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                    height: 1.18,
                    letterSpacing: -.6,
                    color: ink,
                  ),
                ),
                const SizedBox(height: 9),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle,
                      size: 7,
                      color: online ? onlineDot : faint,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      isLocal
                          ? '本机'
                          : online
                          ? '在线'
                          : '离线',
                      style: const TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
                if (!isLocal) ...[
                  const SizedBox(height: 22),
                  Wrap(
                    spacing: 8,
                    runSpacing: 7,
                    children: [
                      FilledButton.icon(
                        onPressed: online
                            ? () => action(
                                context,
                                () => showPair(context, d, device),
                              )
                            : null,
                        icon: const Icon(
                          Icons.desktop_windows_outlined,
                          size: 15,
                        ),
                        label: const Text('远程控制'),
                      ),
                      OutlinedButton.icon(
                        onPressed: online
                            ? () => action(
                                context,
                                () =>
                                    showPair(context, d, device, forFile: true),
                              )
                            : null,
                        icon: const Icon(Icons.folder_open_outlined, size: 15),
                        label: const Text('传文件'),
                      ),
                      for (final choice in const [
                        ('terminal', '远程终端', Icons.terminal),
                        ('seamless', '融合桌面', Icons.filter_none),
                      ])
                        OutlinedButton.icon(
                          key: ValueKey('device-${choice.$1}'),
                          onPressed: online && d.sid == null
                              ? () => showPair(
                                  context,
                                  d,
                                  device,
                                  forTool: choice.$1,
                                )
                              : null,
                          icon: Icon(choice.$3, size: 15),
                          label: Text(choice.$2),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          );
          return ListView(
            padding: EdgeInsets.fromLTRB(pad, 22, pad, 32),
            children: [
              Row(
                children: [
                  TextButton.icon(
                    onPressed: onBack,
                    icon: const Icon(Icons.chevron_left_rounded, size: 17),
                    label: const Text('全部设备'),
                  ),
                  const Spacer(),
                  if (!isLocal)
                    PopupMenuButton<String>(
                      tooltip: '更多设备操作',
                      icon: const Icon(Icons.more_horiz),
                      onSelected: (_) => action(context, () => revoke(context)),
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: 'revoke',
                          child: Text('吊销设备', style: TextStyle(color: danger)),
                        ),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 13),
              Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: const Color(0xffedeef2),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: line),
                ),
                child: compact
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(height: 139, child: art),
                          profile,
                        ],
                      )
                    : Stack(
                        children: [
                          Positioned(
                            top: 0,
                            right: 0,
                            bottom: 0,
                            width: room * .54,
                            child: art,
                          ),
                          SizedBox(
                            width: room * .5,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 228),
                              child: profile,
                            ),
                          ),
                        ],
                      ),
              ),
              const SizedBox(height: 29),
              const _GroupTitle('设备管理'),
              _ManagementRow(
                icon: Icons.verified_user_outlined,
                title: isLocal ? '本机信息' : '连接安全',
                note: isLocal
                    ? '查看本机的远程访问状态'
                    : _identityChanged(d, id, device['public_key'])
                    ? '设备信息已变化，连接已暂停'
                    : d.paired(id) != null
                    ? '已记住这台设备'
                    : '首次连接后自动记住设备',
                onTap: identity,
              ),
              if (!isLocal)
                _ManagementRow(
                  icon: Icons.power_settings_new_rounded,
                  title: '远程开机',
                  note: d.wakeJobs[id] == null
                      ? '通过同一网络中的设备唤醒'
                      : wakeLabel(d.wakeJobs[id]),
                  onTap: () => action(context, () => d.wake(id)),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _ManagementRow extends StatelessWidget {
  const _ManagementRow({
    required this.icon,
    required this.title,
    required this.note,
    required this.onTap,
  });
  final IconData icon;
  final String title, note;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Material(
    color: panel,
    child: InkWell(
      onTap: onTap,
      child: Container(
        height: 64,
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: line, width: .7)),
        ),
        child: Row(
          children: [
            Icon(icon, size: 19, color: muted),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    note,
                    style: const TextStyle(fontSize: 12, color: muted),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, size: 18, color: faint),
          ],
        ),
      ),
    ),
  );
}

String wakeLabel(dynamic v) => switch (v) {
  'queued' => '唤醒已排队',
  'sent' => '已发送唤醒包',
  'online' => '设备在线',
  'expired' => '唤醒已过期',
  'failed' => '唤醒失败',
  _ => '唤醒',
};

Future<void> showPair(
  BuildContext context,
  DeskController d,
  Obj device, {
  Obj? assistance,
  bool forFile = false,
  String? forTool,
}) async {
  if (!d.signedIn &&
      (!await showAccountLogin(context, d) || !context.mounted)) {
    return;
  }
  final peer = device['device_id'] as String;
  final grant = assistance?['grant'] as Map?;
  if (d.ready || d.connecting || d.invite != null) {
    message(context, '请先完成当前连接。');
    return;
  }
  if (_identityChanged(d, peer, device['public_key'])) {
    message(context, changedDeviceNotice);
    return;
  }
  var requestWindowInput = false;
  if (grant == null && forTool == 'seamless') {
    final decision = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('申请融合桌面'),
          content: CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('同时申请键盘与鼠标权限'),
            subtitle: const Text('对方批准后，可申请操作已选窗口。'),
            value: requestWindowInput,
            onChanged: (v) => set(() => requestWindowInput = v ?? false),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('发送请求'),
            ),
          ],
        ),
      ),
    );
    if (decision != true ||
        !context.mounted ||
        d.ready ||
        d.connecting ||
        d.invite != null) {
      return;
    }
  }
  final requested = grant != null
      ? Set<String>.from(grant['scopes'] as List)
      : forTool == 'terminal' || forTool == 'seamless'
      ? {'view', forTool!, if (requestWindowInput) 'input'}
      : forFile
      ? {'view', 'file.write'}
      : {'view', 'audio', 'input'};
  d.openFilesOnConnect = forFile;
  d.openToolOnConnect = forTool;
  try {
    await d.connect(
      device: peer,
      grants: requested,
      mode: 'builtin.rtc',
      fallback: false,
      grantId: grant?['grant_id'] as String?,
    );
    if (grant != null && d.authenticated) {
      AssistanceState.of(d)
          .record(device['display_name'] as String? ?? '远程设备', incoming: false);
    }
  } catch (e) {
    d.openFilesOnConnect = false;
    d.openToolOnConnect = null;
    if (context.mounted) {
      message(context, connectionMessage(e));
    } else if (d.authenticated) {
      d.alert(connectionMessage(e));
    }
  }
}

class PairDialog extends StatefulWidget {
  const PairDialog(this.d, this.device, {super.key, required this.invite});
  final DeskController d;
  final Obj device, invite;
  @override
  State<PairDialog> createState() => _PairState();
}

class _PairState extends State<PairDialog> {
  late final id = widget.device['device_id'] as String;
  late final offered = Set<String>.from(widget.invite['scopes'] as List)
      .intersection(
        widget.d.signedIn
            ? requestableScopes.toSet()
            : {'view', 'audio', 'input'},
      );
  late final selected =
      offered.length == 2 &&
          offered.contains('view') &&
          offered.contains('file.write')
      ? Set.of(offered)
      : offered.intersection({'view', 'audio', 'input'});
  bool get changed => _identityChanged(
    widget.d,
    id,
    widget.invite['peer_key'] ?? widget.device['public_key'],
  );
  late final expires = DateTime.parse(widget.invite['expires_at']);
  int get secs =>
      ((expires.millisecondsSinceEpoch -
                  DateTime.now().millisecondsSinceEpoch) /
              1000)
          .ceil();
  bool working = false;
  String? error;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (secs <= 0) {
        timer?.cancel();
        if (widget.d.invite?['sid'] == widget.invite['sid']) {
          widget.d.invite = null;
          widget.d.changed();
          widget.d.alert('访问请求已过期，请对方重新连接。');
        }
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.pop(context);
        }
      } else {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> submit() async {
    if (working || changed || secs <= 0) return;
    setState(() {
      working = true;
      error = null;
    });
    final d = widget.d;
    final requested = Set.of(selected);
    try {
      if (Platform.isMacOS) {
        final required = [
          if (d.config.source == 'screen' && requested.contains('view'))
            'screen',
          if (d.config.inputBackend == 'os' && requested.contains('input'))
            'input',
        ];
        if (required.isNotEmpty) {
          var permissions = await d.config.permissions();
          for (final kind in required) {
            if (!mounted ||
                secs <= 0 ||
                d.invite?['sid'] != widget.invite['sid']) {
              return;
            }
            if (permissions[kind] == true) continue;
            permissions = await d.config.permissions(request: kind);
            if (!mounted) return;
            if (permissions[kind] != true) {
              setState(
                () => error = kind == 'screen'
                    ? '请在系统设置的“隐私与安全性”中允许屏幕录制，再回来点允许。'
                    : '请在系统设置中允许辅助功能，或取消“键盘与鼠标”后继续。',
              );
              return;
            }
          }
        }
      }
      if (!mounted || secs <= 0 || d.invite?['sid'] != widget.invite['sid']) {
        return;
      }
      await d.connect(
        device: id,
        grants: requested,
        approval: widget.invite['sid'],
        mode: 'builtin.rtc',
        fallback: false,
      );
      if (widget.invite['grant_id'] != null && d.authenticated) {
        AssistanceState.of(d).record(
          widget.invite['peer_name'] ?? widget.device['display_name'] ?? '远程设备',
          incoming: true,
        );
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) setState(() => error = connectionMessage(e));
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> decline() async {
    setState(() => working = true);
    try {
      await widget.d.decline(widget.invite['sid']);
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          error = connectionMessage(e);
          working = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final name =
        widget.invite['peer_name'] ?? widget.device['display_name'] ?? '远程设备';
    return AlertDialog(
      title: const Text('远程访问请求'),
      scrollable: true,
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '“$name”请求访问这台设备。',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 7),
            Text(
              '仅允许你认识的人访问。请求将在 ${secs.clamp(0, 3600)} 秒后过期。',
              style: const TextStyle(color: muted, fontSize: 13),
            ),
            const SizedBox(height: 21),
            const Text('允许对方使用', style: TextStyle(color: muted, fontSize: 12)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 5,
              children: [
                for (final scope in requestableScopes.where(offered.contains))
                  FilterChip(
                    label: Text(scopeNames[scope]!),
                    selected: selected.contains(scope),
                    onSelected: working || scope == 'view'
                        ? null
                        : (on) => setState(() {
                            if (on) {
                              selected.add(scope);
                            } else {
                              selected.remove(scope);
                            }
                          }),
                  ),
              ],
            ),
            if (changed || error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  changed ? changedDeviceNotice : error!,
                  style: const TextStyle(color: danger),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: working ? null : decline,
          child: const Text('拒绝'),
        ),
        FilledButton(
          key: const Key('pair-submit'),
          onPressed: working || changed || secs <= 0 ? null : submit,
          child: const Text('允许'),
        ),
      ],
    );
  }
}
