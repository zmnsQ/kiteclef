import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'device_stage.dart';
import 'device_access.dart';
import 'device_session_tools.dart';
import 'login.dart';
import 'assistance_state.dart';

part 'device_cards.dart';

int compareDirectoryDevices(Obj a, Obj b) {
  final onlineA = a['presence'] == 'online';
  final onlineB = b['presence'] == 'online';
  if (onlineA != onlineB) return onlineA ? -1 : 1;
  return (a['display_name'] ?? '').toString().toLowerCase().compareTo(
    (b['display_name'] ?? '').toString().toLowerCase(),
  );
}

Widget platformIcon(String? os, {double size = 24, Color? color}) {
  if (os == 'windows') {
    return Builder(
      builder: (context) {
        final fill = color ?? IconTheme.of(context).color ?? Colors.black;
        final tile = size * .39;
        Widget row() => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: tile,
              child: ColoredBox(color: fill),
            ),
            SizedBox(width: size * .07),
            SizedBox.square(
              dimension: tile,
              child: ColoredBox(color: fill),
            ),
          ],
        );
        return SizedBox.square(
          dimension: size,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              row(),
              SizedBox(height: size * .07),
              row(),
            ],
          ),
        );
      },
    );
  }
  return Icon(
    switch (os) {
      'macos' => Icons.apple,
      'android' => Icons.android,
      'linux' => Icons.computer,
      'ios' => Icons.smartphone_outlined,
      _ => Icons.devices_outlined,
    },
    size: size,
    color: color,
  );
}

String shareActionLabel(String? os) => switch (os) {
  'android' => '查看手机屏幕',
  'ios' => '查看共享应用',
  _ => '远程控制',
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
        content: SizedBox(width: 340, child: _LocalDetails(d)),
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
    this.onCanvas,
    this.onSettings,
    this.onAccount,
  });
  final DeskController d;
  final VoidCallback onAssist;
  final VoidCallback? onCanvas, onSettings, onAccount;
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
    final entries = d.signedIn ? d.directoryForDisplay : <Obj>[];
    final me = d.identity?['device_id'];
    final selected = entries
        .where((e) => e['device_id'] == detail && detail != null)
        .firstOrNull;
    if (selected != null) {
      return _DeviceDetails(
        d,
        selected,
        isLocal: selected['device_id'] == me,
        onBack: back,
        onAssist: widget.onAssist,
        onCanvas: widget.onCanvas,
        onAccount: widget.onAccount,
        onSettings: widget.onSettings,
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
                  onPressed: d.busy || d.guestStarting || d.guestReconnecting
                      ? null
                      : () => action(
                          context,
                          d.recoveringAccount
                              ? d.restoreOrStartGuest
                              : d.signedIn
                              ? d.refresh
                              : () => d.startGuest(force: true),
                        ),
                  icon: const Icon(Icons.refresh_rounded, size: 19),
                ),
              ),
              const SizedBox(height: 22),
              if (d.recoveringAccount)
                Surface(
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      d.accountRecovery == AccountRecovery.offline
                          ? Icons.cloud_off_outlined
                          : Icons.sync,
                    ),
                    title: Text(d.accountStatus),
                    subtitle: const Text('连接后会自动显示账号中的设备。'),
                    trailing: d.accountRecovery == AccountRecovery.offline
                        ? TextButton(
                            onPressed: d.busy ? null : d.restoreOrStartGuest,
                            child: const Text('重试连接'),
                          )
                        : null,
                  ),
                )
              else if (!d.signedIn)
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
      if (context.mounted) {
        message(context, '旧记录仍已保留，请稍后重试。', kind: NoticeKind.warning);
      }
    }
  }
}

class _DeviceDetails extends StatelessWidget {
  const _DeviceDetails(
    this.d,
    this.device, {
    required this.isLocal,
    required this.onBack,
    required this.onAssist,
    this.onCanvas,
    this.onAccount,
    this.onSettings,
  });
  final DeskController d;
  final Obj device;
  final bool isLocal;
  final VoidCallback onBack, onAssist;
  final VoidCallback? onCanvas, onAccount, onSettings;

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

  Future<void> rename(BuildContext context) async {
    final initial = device['display_name'] as String? ?? '';
    var value = initial;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名设备'),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          maxLength: 64,
          decoration: const InputDecoration(labelText: '此设备在本机的显示名称'),
          onChanged: (s) => value = s,
          onFieldSubmitted: (s) {
            if (s.trim().isNotEmpty) Navigator.pop(ctx, s.trim());
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (value.trim().isNotEmpty) Navigator.pop(ctx, value.trim());
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (name != null && context.mounted) {
      await d.renameDevice(device['device_id'], name);
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = device['device_id'] as String,
        name = device['display_name'] as String? ?? '设备',
        os = device['platform'] as String? ?? 'linux',
        online = device['presence'] == 'online';
    final mobile = isMobileShareHost(os);
    final hasSession = d.sid != null;
    final session = d.sid;
    final sessionPeer = d.peer;
    final sessionHost = d.isSessionHost;
    bool sameSession() =>
        context.mounted &&
        d.sid == session &&
        d.peer == sessionPeer &&
        d.isSessionHost == sessionHost;
    final matched = hasSession && d.peer == id;
    final outgoing = matched && !d.isSessionHost;
    final canOpen =
        !isLocal &&
        online &&
        (matched && d.ready ||
            !hasSession && !d.connecting && d.invite == null);
    void control() {
      if (!sameSession()) return;
      if (outgoing) {
        onCanvas?.call();
        return;
      }
      if (isLocal || matched) {
        onAssist();
        return;
      }
      if (!online) {
        if (!mobile) action(context, () => d.wake(id));
        return;
      }
      showPair(context, d, device);
    }

    void tool(String which) {
      if (!sameSession()) return;
      if (capabilityScopes.containsKey(which)) {
        if (!isLocal && online) showPair(context, d, device, forTool: which);
      } else if (d.sid != null) {
        if (d.peer == id && d.ready) {
          openDeviceSessionTool(context, d, id, which);
        }
      } else if (!isLocal && !d.connecting && online) {
        showPair(context, d, device, forTool: which);
      }
    }

    DeviceStageAction dockAction(String label, IconData icon, String which) =>
        DeviceStageAction(
          label,
          icon,
          (capabilityScopes.containsKey(which) ? !isLocal && online : canOpen)
              ? () => tool(which)
              : null,
          key: Key('device-$which'),
        );
    final note = d.hasInbound || outgoing
        ? DeviceStageNotice(
            title: d.isSessionHost
                ? '本机被控中'
                : d.ready
                ? mobile
                      ? '观看中'
                      : '远控中'
                : '正在连接',
            message: d.isSessionHost
                ? '${d.visitorName} 正在访问本机'
                : d.ready
                ? mobile
                      ? '正在观看 $name 的共享画面'
                      : '本机正在控制 $name'
                : '正在连接 $name',
            actionLabel: '断开所有远控',
            onAction: () {
              if (session != null && sameSession() && sessionPeer != null) {
                action(context, () => d.stopSharingWith(sessionPeer));
              }
            },
          )
        : null;
    return DeviceStage(
      key: ValueKey(id),
      name: name,
      platform: os,
      online: online,
      heroLabel: isLocal
          ? '这台设备'
          : outgoing
          ? d.ready
                ? '已建立远程连接'
                : '正在建立远程连接'
          : online
          ? os == 'android'
                ? 'Android · 屏幕共享'
                : os == 'ios'
                ? 'iOS · 应用画面共享'
                : '${osName(os)} · 可远程连接'
          : '设备离线',
      primaryLabel: isLocal || (matched && d.isSessionHost)
          ? '本机远程协助'
          : outgoing
          ? mobile
                ? '显示观看窗口'
                : '显示远控窗口'
          : online
          ? shareActionLabel(os)
          : mobile
          ? '设备离线'
          : '远程开机',
      heroIcon: isLocal
          ? Icons.desktop_mac_rounded
          : Icons.cast_connected_rounded,
      onPrimary: isLocal || matched || (!online && !mobile) || canOpen
          ? control
          : null,
      notice: note,
      deviceActions: [
        if (!isLocal && !mobile)
          DeviceStageAction(
            '远程开机',
            Icons.power_settings_new_rounded,
            () => action(context, () => d.wake(id)),
          ),
        DeviceStageAction(
          '重命名',
          Icons.drive_file_rename_outline,
          () => action(context, () => rename(context)),
        ),
        DeviceStageAction(
          isLocal ? '本机信息' : '连接安全',
          Icons.verified_user_outlined,
          () => isLocal
              ? showIdentity(context, d)
              : _showRemoteIdentity(context, d, device),
        ),
        if (!isLocal && !mobile && d.supportsAccountCapabilities)
          DeviceStageAction(
            '已记住的工具授权',
            Icons.rule_folder_outlined,
            () => action(context, () => showDeviceAccess(context, d, id, name)),
          ),
        if (!isLocal)
          DeviceStageAction(
            '移除设备',
            Icons.delete_outline,
            () => action(context, () => revoke(context)),
            destructive: true,
          ),
      ],
      tools: [
        DeviceStageAction(
          '系统设置',
          Icons.tune_rounded,
          onSettings,
          key: const Key('nav-settings'),
        ),
      ],
      dock: mobile
          ? const []
          : [
              dockAction('文件传输', Icons.folder_outlined, 'files'),
              dockAction('融合桌面', Icons.filter_none_rounded, 'seamless'),
              dockAction('终端', Icons.terminal_rounded, 'terminal'),
              dockAction('端口映射', Icons.device_hub_outlined, 'ports'),
            ],
      moreActions: mobile
          ? const []
          : [
              DeviceStageAction(
                '观看模式（仅看屏）',
                Icons.visibility_outlined,
                canOpen && !hasSession ? () => tool('watch') : null,
                key: const Key('device-watch'),
              ),
              dockAction('外设与 USB/IP', Icons.usb_rounded, 'usb'),
              dockAction('麦克风与手柄', Icons.sports_esports_outlined, 'avinput'),
              dockAction('游戏键位工作室', Icons.gamepad_outlined, 'gaming'),
            ],
      below: mobile || d.wakeJobs[id] == null
          ? null
          : Text(
              wakeLabel(d.wakeJobs[id]),
              style: const TextStyle(color: muted),
            ),
    );
  }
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
  final tool = forFile ? 'files' : forTool;
  final platform = device['platform'] as String?;
  final mobile = isMobileShareHost(platform);
  if (mobile &&
      (device['presence'] == 'offline' && grant == null ||
          (tool != null && tool != 'watch'))) {
    message(
      context,
      device['presence'] == 'offline' ? '手机当前离线' : '此设备仅支持观看共享画面',
      kind: NoticeKind.warning,
    );
    return;
  }
  final capability = grant == null && capabilityScopes.containsKey(tool)
      ? tool
      : null;
  if (_identityChanged(d, peer, device['public_key'])) {
    message(context, changedDeviceNotice, kind: NoticeKind.error);
    return;
  }
  final DeskController target;
  try {
    target = capability == null
        ? d.viewerWorkspace(peer)
        : d.deviceTool(peer, capability);
  } on RpcFailure catch (e) {
    message(context, userActionError(e), kind: NoticeKind.error);
    return;
  }
  if (target.ready || target.connecting || target.invite != null) {
    if (capability != null &&
        target.peer == peer &&
        (target.ready || target.connecting) &&
        target.sessionCapability == capability) {
      await openDedicatedTool(context, target, peer, capability);
      return;
    }
    if (capability == null &&
        !identical(target, d) &&
        target.peer == peer &&
        target.sid != null) {
      await openViewerWorkspace(context, target);
      return;
    }
    message(context, '请先完成当前连接或审批。', kind: NoticeKind.warning);
    return;
  }
  final requested = grant != null
      ? Set<String>.from(grant['scopes'] as List)
      : capability != null
      ? capabilityScopes[capability]!
      : const {'watch', 'gaming'}.contains(tool)
      ? {'view'}
      : {'view', 'audio', 'input'};
  target.openFilesOnConnect = false;
  target.openToolOnConnect = capability == null && tool != 'watch'
      ? tool
      : null;
  try {
    final connecting = target.connect(
      device: peer,
      grants: mobile ? requested.intersection({'view'}) : requested,
      platform: platform,
      mode: 'builtin.rtc',
      fallback: false,
      grantId: grant?['grant_id'] as String?,
      capability: capability,
      confirmHandoff: capability == null && !mobile && grant == null &&
              requested.contains('input')
          ? () async {
              if (!context.mounted) return false;
              return await showDialog<bool>(
                context: context,
                builder: (dialog) => AlertDialog(
                  title: const Text('接管远程桌面？'),
                  content: const Text('另一台设备正在控制这台电脑。确认后会断开原连接；取消不会影响原连接。'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
                    FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认接管')),
                  ],
                ),
              ) == true;
            }
          : null,
      onHandoffStarted: () async {
        if (!identical(target, d) && context.mounted) {
          unawaited(openViewerWorkspace(context, target));
        }
      },
    );
    if (capability != null &&
        target.sessionCapability == capability &&
        context.mounted) {
      unawaited(
        openDedicatedTool(
          context,
          target,
          peer,
          capability,
          connectionError: connecting.then<String?>(
            (_) => null,
            onError: (Object e) => connectionMessage(e),
          ),
        ),
      );
    }
    await connecting;
    if (capability == null && !identical(target, d) && context.mounted) {
      unawaited(openViewerWorkspace(context, target));
    }
    if (grant != null && d.authenticated) {
      AssistanceState.of(d)
          .record(device['display_name'] as String? ?? '远程设备', incoming: false);
    }
  } catch (e) {
    if (e is RpcFailure && e.code == 'CANCELLED') return;
    target.openFilesOnConnect = false;
    target.openToolOnConnect = null;
    if (context.mounted) {
      message(context, connectionMessage(e), kind: NoticeKind.error);
    } else if (d.authenticated) {
      d.alert(connectionMessage(e), kind: NoticeKind.error);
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
        !widget.d.signedIn
            ? {'view', 'audio', 'input'}
            : widget.invite['capability'] != null
            ? capabilityScopes[widget.invite['capability']] ?? <String>{}
            : requestableScopes.where((scope) => scope != 'ports').toSet(),
      );
  late final selected =
      widget.invite['capability'] != null ||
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
          widget.d.alert('访问请求已过期，请对方重新连接。', kind: NoticeKind.warning);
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
          onPressed: working || changed || secs <= 0 || selected.isEmpty
              ? null
              : submit,
          child: const Text('允许'),
        ),
      ],
    );
  }
}
