import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import '../state/session_diagnostics.dart';
import '../state/tray_bridge.dart';
import '../state/update_checker.dart';
import 'trusted_devices.dart';
import 'design.dart';
import 'permission_onboarding.dart';
import 'login.dart';
import 'host_display.dart';
import 'host_quality.dart';
import 'windows_gamepad_driver_tile.dart';

const _native = MethodChannel('dev.remotedesktop/preferences');

class DesktopPolicyScope extends StatefulWidget {
  const DesktopPolicyScope({required this.d, required this.child, super.key});
  final DeskController d;
  final Widget child;
  @override
  State<DesktopPolicyScope> createState() => _PolicyState();
}

class _PolicyState extends State<DesktopPolicyScope> {
  bool awake = false, wasReady = false;
  @override
  void initState() {
    super.initState();
    widget.d.addListener(sync);
    HardwareKeyboard.instance.addHandler(hotkey);
    sync();
  }

  bool hotkey(KeyEvent event) {
    final d = widget.d;
    if (!d.authenticated || event is! KeyDownEvent) return false;
    final key = d.desktopSettings['boss_key'];
    if ((key == 'F8' && event.logicalKey == LogicalKeyboardKey.f8) ||
        (key == 'F9' && event.logicalKey == LogicalKeyboardKey.f9)) {
      unawaited(
        _native.invokeMethod<void>('minimize').catchError((Object _) {}),
      );
      return true;
    }
    return false;
  }

  void sync() {
    final d = widget.d;
    final next = d.ready && d.desktopSettings['prevent_sleep'] == true;
    if (next != awake) {
      awake = next;
      unawaited(
        _native
            .invokeMethod<void>('preventSleep', {'enabled': next})
            .catchError((Object e) {
              if (d.authenticated) {
                d.alert('防休眠设置失败 · $e', kind: NoticeKind.error);
              }
            }),
      );
    }
    final lock =
        wasReady &&
        !d.ready &&
        d.authenticated &&
        d.desktopSettings['lock_after_session'] == true;
    wasReady = d.ready;
    if (lock) {
      d.config.password = '';
      scheduleMicrotask(
        () => d.logout().catchError(
          (Object e) => d.alert(userActionError(e), kind: NoticeKind.error),
        ),
      );
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(hotkey);
    widget.d.removeListener(sync);
    if (awake) {
      unawaited(
        _native
            .invokeMethod<void>('preventSleep', {'enabled': false})
            .catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class SettingsPage extends StatefulWidget {
  const SettingsPage(
    this.d, {
    super.key,
    this.tray,
    this.checkUpdates,
    this.version = desktopVersion,
    this.permissionPoll = const Duration(seconds: 1),
    this.permissionReader,
  });
  final TrayBridge? tray;
  final Future<void> Function()? checkUpdates;
  final String version;
  final DeskController d;

  /// Live refresh of the "安全与权限" rows while something is still off;
  /// `null` disables it.
  final Duration? permissionPoll;

  /// Overrides how the permission map is read (tests).
  final Future<Obj?> Function()? permissionReader;
  @override
  State<SettingsPage> createState() => _SettingsState();
}

class _SettingsState extends State<SettingsPage> with WidgetsBindingObserver {
  DeskController get d => widget.d;
  Obj? permission, startup, network;
  String? permissionError, networkError;
  bool testing = false, saving = false, checking = false, polling = false;
  Timer? permissionTimer;
  StreamSubscription<void>? permissionSignal;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(inspect());
    final poll = widget.permissionPoll;
    // TCC switches flip in System Settings while this page stays open.
    if (poll != null && (widget.permissionReader != null || Platform.isMacOS)) {
      permissionTimer = Timer.periodic(poll, (_) => pollPermissions());
    }
    permissionSignal = PermissionSignals.changes.listen(
      (_) => pollPermissions(),
    );
  }

  @override
  void dispose() {
    permissionTimer?.cancel();
    unawaited(permissionSignal?.cancel());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) unawaited(inspect());
  }

  Future<Obj?> readPermission() async {
    final reader = widget.permissionReader;
    if (reader != null) return reader();
    if (Platform.isMacOS) return d.config.permissions();
    if (Platform.isWindows) return d.call('platform.permissions');
    return null;
  }

  /// Quiet background refresh: no spinner, only while something is missing.
  Future<void> pollPermissions() async {
    final current = permission;
    if (!mounted || checking || polling || current == null) return;
    if (current['screen'] == true && current['input'] == true) return;
    polling = true;
    try {
      final next = await readPermission();
      if (mounted && next != null) setState(() => permission = next);
    } catch (_) {
      // Keep the last reading; the next tick retries.
    } finally {
      polling = false;
    }
  }

  Future<void> inspect({String? request}) async {
    if (checking) return;
    setState(() {
      checking = true;
      permissionError = null;
    });
    try {
      if (request != null && Platform.isMacOS) {
        // Ask the OS through the app itself first (never blocked by the
        // helper); the poll then turns the row green once granted.
        await SystemPermissionProbe(
          d,
          platform: 'macos',
        ).request(PermissionKind.values.byName(request));
      }
      permission = await readPermission() ?? permission;
    } catch (e) {
      permissionError = e.toString();
    } finally {
      if (mounted) setState(() => checking = false);
    }
    try {
      final nextStartup = await _native.invokeMapMethod<String, dynamic>(
        'startupStatus',
      );
      if (mounted) setState(() => startup = nextStartup);
    } on MissingPluginException {
      startup = null;
    } on PlatformException {
      startup = null;
    }
  }

  Future<void> save(String key, Object? value) async {
    if (saving) return;
    if (!d.signedIn && (!await showAccountLogin(context, d) || !mounted)) {
      return;
    }
    setState(() => saving = true);
    try {
      await d.saveDesktopSetting(key, value);
    } catch (e) {
      if (mounted) message(context, '设置未保存 · $e', kind: NoticeKind.error);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> runTest() async {
    if (testing) return;
    setState(() {
      testing = true;
      network = null;
      networkError = null;
    });
    try {
      network = await d.call('network.diagnose');
    } catch (e) {
      networkError = e.toString();
    }
    if (mounted) setState(() => testing = false);
  }

  Future<void> openSettings(String kind) async {
    if (Platform.isMacOS) {
      await Process.run('/usr/bin/open', [
        'x-apple.systempreferences:com.apple.preference.security?${kind == 'screen' ? 'Privacy_ScreenCapture' : 'Privacy_Accessibility'}',
      ]);
    }
    if (Platform.isWindows) {
      await Process.run('explorer.exe', [
        kind == 'screen'
            ? 'ms-settings:privacy-screenshotsandapps'
            : 'ms-settings:easeofaccess-keyboard',
      ]);
    }
  }

  Future<void> passwordDialog() async {
    String old = '', next = '';
    final allowed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: const Text('修改登录密码'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '当前密码'),
                  onChanged: (v) => setDialog(() => old = v),
                ),
                const SizedBox(height: 12),
                TextField(
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: '新密码（至少 12 个字符）',
                  ),
                  onChanged: (v) => setDialog(() => next = v),
                ),
                const SizedBox(height: 12),
                const Text('保存后，需要在所有已登录设备上重新登录。'),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: old.isEmpty || next.length < 12 || old == next
                  ? null
                  : () => Navigator.pop(ctx, true),
              child: const Text('保存并退出'),
            ),
          ],
        ),
      ),
    );
    if (allowed != true || !mounted) return;
    await action(context, () async {
      await d.call('account.password', {
        'old_password': old,
        'new_password': next,
      });
      d.config.password = '';
      await d.logout();
    });
  }

  Widget group(String title, IconData icon, List<Widget> rows) {
    final color = switch (title) {
      '本机访问' => const Color(0xff1570ef),
      '安全与权限' => success,
      '网络诊断' => const Color(0xff0e9384),
      _ => primary,
    };
    return ProductCard(
      Material(
        color: panel,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: .1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(icon, color: color, size: 17),
                  ),
                  const SizedBox(width: 10),
                  TitleText(title, size: 17),
                ],
              ),
            ),
            for (final (i, row) in rows.indexed) ...[
              if (i > 0) const Divider(height: 1, color: line),
              row,
            ],
          ],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
    );
  }

  Future<void> editAutoScopes() async {
    final selection = {...d.autoScopes};
    const names = {
      'view': '共享本机画面',
      'audio': '共享本机声音',
      'input': '控制键盘和鼠标',
      'clipboard.read': '对方读取本机剪贴板',
      'clipboard.write': '对方写入本机剪贴板',
      'file.read': '对方从本机接收文件',
      'file.write': '对方发送文件到本机',
    };
    final next = await showDialog<Set<String>>(
      context: context,
      builder: (outer) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('同账号自动连接权限'),
          scrollable: true,
          content: SizedBox(
            width: 345,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final e in names.entries)
                  CheckboxListTile(
                    key: ValueKey('automatic-scope-${e.key}'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(e.value),
                    value: selection.contains(e.key),
                    onChanged: e.key == 'view'
                        ? null
                        : (checked) => update(() {
                            if (checked == true) {
                              selection.add(e.key);
                            } else {
                              selection.remove(e.key);
                            }
                          }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, selection),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (next != null) await d.setIncomingPolicy(scopes: next);
  }

  Widget perm(String key, String title) {
    final windows = permission?['windows'] == true;
    final granted = permission?[key] == true;
    final state = windows
        ? key == 'input'
              ? (granted ? '可控制' : '受系统限制')
              : (granted ? '已就绪' : '待检测')
        : permission == null
        ? (checking ? '检查中' : '未读取')
        : (granted ? '已允许' : '待授权');
    final caption = windows
        ? key == 'input'
              ? '仅在交互式桌面中生效'
              : '依赖本机显示器与图形驱动'
        : key == 'screen'
        ? '用于向对方共享画面和声音'
        : '允许对方操作本机键盘和鼠标';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: LayoutBuilder(
        builder: (_, b) {
          final actions = Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChipLabel(
                state,
                color: granted
                    ? onlineDot
                    : permission == null
                    ? muted
                    : amber,
              ),
              if (Platform.isMacOS && !granted && d.allowIncoming)
                TextButton(
                  onPressed: checking ? null : () => inspect(request: key),
                  child: const Text('申请'),
                ),
              if (Platform.isMacOS || Platform.isWindows)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '打开系统设置',
                  icon: const Icon(Icons.open_in_new, size: 15),
                  onPressed: () => openSettings(key),
                ),
            ],
          );
          final text = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
              Text(caption, style: const TextStyle(color: muted, fontSize: 12)),
            ],
          );
          return b.maxWidth < 360
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [text, actions],
                )
              : Row(
                  children: [
                    Expanded(child: text),
                    const SizedBox(width: 6),
                    actions,
                  ],
                );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = d.desktopSettings;
    final sessionId = d.sid;
    final regions = (network?['regions'] as List? ?? [])
        .whereType<Map>()
        .toList();
    final stuns = (network?['stun'] as List? ?? []).whereType<Map>().toList();
    return ListView(
      padding: const EdgeInsets.all(28),
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(22, 20, 24, 20),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [const Color(0xffc23e2e).withValues(alpha: .08), panel],
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
            ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: line.withValues(alpha: .7)),
          ),
          child: Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: const Color(0xffc23e2e).withValues(alpha: .1),
                  borderRadius: BorderRadius.circular(15),
                ),
                child: const Icon(Icons.tune_rounded, color: primary, size: 23),
              ),
              const SizedBox(width: 15),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '系统设置',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        color: ink,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      '权限、连接质量与本机使用偏好',
                      style: TextStyle(color: muted, fontSize: 13),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: d.authenticated ? success.withValues(alpha: .1) : bg,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  d.recoveringAccount
                      ? d.accountStatus
                      : d.signalingOnline
                      ? '服务已连接'
                      : '服务未连接',
                  style: TextStyle(
                    color: d.authenticated ? success : muted,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 21),
        if (widget.checkUpdates != null) ...[
          group('应用更新', Icons.system_update_alt, [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('筝序 · Kiteclef ${widget.version}'),
              trailing: OutlinedButton(
                onPressed: widget.checkUpdates,
                child: const Text('检查更新'),
              ),
            ),
          ]),
          const SizedBox(height: 16),
        ],
        if (defaultTargetPlatform == TargetPlatform.windows) ...[
          group('手柄', Icons.sports_esports_outlined, [
            WindowsGamepadDriverTile(
              onReady: () async {
                try {
                  await refreshReceiverGamepads(d, sessionId);
                } catch (e) {
                  if (context.mounted && d.sid == sessionId) {
                    message(
                      context,
                      userActionError(e),
                      kind: NoticeKind.error,
                    );
                  }
                }
              },
            ),
          ]),
          const SizedBox(height: 16),
        ],
        if (d.config.bidirectional && d.signedIn) ...[
          group('本机访问', Icons.phonelink_lock_outlined, [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('同账号设备直接连接'),
              subtitle: const Text('仅开放本机允许的功能。其他账号使用协助码时仍需确认。'),
            ),
            if (d.gamepadAuto case final bool automatic)
              SwitchListTile.adaptive(
                key: const Key('incoming-gamepad-auto'),
                title: const Text('自动接入同账号设备的手柄'),
                subtitle: const Text('已允许键鼠输入的远控会话中，手柄接入后自动映射到本机。'),
                contentPadding: EdgeInsets.zero,
                value: automatic,
                onChanged: d.changingIncoming
                    ? null
                    : (value) => action(
                        context,
                        () => d.setIncomingPolicy(gamepad: value),
                      ),
              ),
            if (d.supportsAccountCapabilities)
              for (final tool in capabilityLabels.entries)
                SwitchListTile.adaptive(
                  key: Key('incoming-tool-${tool.key}'),
                  contentPadding: EdgeInsets.zero,
                  title: Text('允许同账号设备访问${tool.value}'),
                  value: d.accountCapabilities.contains(tool.key),
                  onChanged: d.changingIncoming
                      ? null
                      : (enabled) => action(
                          context,
                          () => d.setIncomingPolicy(
                            capabilities: enabled
                                ? {...d.accountCapabilities, tool.key}
                                : d.accountCapabilities.difference({tool.key}),
                          ),
                        ),
                ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动连接时允许的操作'),
              trailing: const Icon(Icons.chevron_right),
              onTap: d.changingIncoming
                  ? null
                  : () => action(context, editAutoScopes),
            ),
          ]),
          const SizedBox(height: 16),
        ],
        if (!d.signedIn) ...[
          group('协助服务', Icons.dns_outlined, [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('连接设置'),
              subtitle: Text(
                d.recoveringAccount
                    ? d.accountStatus
                    : d.guestStarting
                    ? '正在连接…'
                    : d.guestReconnecting
                    ? '协助服务正在重连…'
                    : d.authenticated
                    ? '访客在线'
                    : '服务未连接',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: d.ready || d.invite != null
                  ? null
                  : () => showConnectionSettings(context, d),
            ),
          ]),
          const SizedBox(height: 16),
        ],
        group('安全与权限', Icons.shield_outlined, [
          perm('screen', '屏幕与系统音频录制'),
          perm('input', '键盘与鼠标控制'),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('登录密码'),
            trailing: TextButton(
              onPressed: d.ready
                  ? null
                  : d.signedIn
                  ? passwordDialog
                  : () => showAccountLogin(context, d),
              child: const Text('修改密码'),
            ),
          ),
          if (permissionError != null)
            Text('暂时无法读取权限', style: const TextStyle(color: amber)),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 4,
            children: [
              if (permissionSteps(currentPermissionPlatform()).isNotEmpty)
                TextButton.icon(
                  key: const Key('reopen-permission-onboarding'),
                  onPressed: () async {
                    await showPermissionOnboarding(
                      context,
                      probe: SystemPermissionProbe(d),
                      store: OnboardingStore.forConfig(d.config),
                    );
                    if (mounted) unawaited(inspect());
                  },
                  icon: const Icon(Icons.checklist_rounded, size: 16),
                  label: const Text('重新打开权限引导'),
                ),
              TextButton(
                onPressed: checking ? null : () => inspect(),
                child: const Text('重新检查'),
              ),
            ],
          ),
        ]),
        const SizedBox(height: 16),
        if (d.signedIn) ...[
          group('已信任的登录设备', Icons.verified_user_outlined, [
            TrustedDevices(d, key: ObjectKey(d.identity)),
          ]),
          const SizedBox(height: 16),
        ],
        group('使用偏好', Icons.tune_rounded, [
          if (widget.tray case final tray?)
            ListenableBuilder(
              listenable: tray,
              builder: (_, _) => tray.available
                  ? SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('关闭窗口时最小化到托盘'),
                      subtitle: const Text('可从托盘打开窗口或退出筝序'),
                      value: tray.closeToTray,
                      onChanged: (v) =>
                          action(context, () => tray.setCloseToTray(v)),
                    )
                  : const SizedBox.shrink(),
            ),

          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('登录系统时启动'),
            subtitle: Text(startup?['pending'] == true ? '待系统批准' : '仅在这台电脑生效'),
            value: startup?['enabled'] == true,
            onChanged: startup?['supported'] != true
                ? null
                : (v) => action(context, () async {
                    final r = await _native.invokeMapMethod<String, dynamic>(
                      'setStartup',
                      {'enabled': v},
                    );
                    if (mounted) setState(() => startup = r);
                  }),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('会话期间保持唤醒'),
            value: s['prevent_sleep'] == true,
            onChanged: saving ? null : (v) => save('prevent_sleep', v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('会话结束后锁定工作台'),
            subtitle: const Text('下次使用需要重新登录'),
            value: s['lock_after_session'] == true,
            onChanged: saving ? null : (v) => save('lock_after_session', v),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('快速隐藏窗口'),
            subtitle: const Text('在本应用前台按下快捷键'),
            trailing: DropdownButton<String>(
              value: s['boss_key'] ?? 'none',
              items: [
                for (final key in ['none', 'F8', 'F9'])
                  DropdownMenuItem(
                    value: key,
                    child: Text(key == 'none' ? '关闭' : key),
                  ),
              ],
              onChanged: saving ? null : (v) => save('boss_key', v!),
            ),
          ),
          ListTile(
            key: const Key('settings-host-displays'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.monitor_outlined),
            title: const Text('本机屏幕与虚拟显示器'),
            subtitle: const Text('查看显示器、驱动状态与串流格式'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: d.authenticated ? () => showHostDisplays(context, d) : null,
          ),
          HostQuality(
            d,
            saving: saving,
            onSave: (value) => save('quality', value),
          ),
        ]),
        const SizedBox(height: 16),
        group('网络诊断', Icons.wifi_tethering, [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('连接测试'),
            subtitle: const Text('测量控制服务与 STUN 延迟，查看中转节点健康状态'),
            trailing: OutlinedButton(
              onPressed: testing ? null : runTest,
              child: Text(testing ? '测试中…' : '开始测试'),
            ),
          ),
          if (networkError != null)
            Text('测试失败 · $networkError', style: const TextStyle(color: amber)),
          LayoutBuilder(
            builder: (_, b) {
              final width =
                  (b.maxWidth - (b.maxWidth > 650 ? 24 : 8)) /
                  (b.maxWidth > 650 ? 4 : 2);
              final control = network?['control_ms'];
              final success =
                  stuns
                      .where((e) => e['ok'] == true && e['rtt_ms'] is num)
                      .toList()
                    ..sort(
                      (a, b) =>
                          (a['rtt_ms'] as num).compareTo(b['rtt_ms'] as num),
                    );
              final stun = success.firstOrNull?['rtt_ms'] as num?;
              final healthy = regions.where((e) => e['healthy'] == true).length;
              final measured = network != null;
              final last = d.ready ? d.path : d.lastSessionPath;
              final badge = last['badge'] as String?;
              final rtt = last['rtt_ms'];
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _meter(
                      width,
                      '控制服务',
                      network?['control_ok'] == true && control is num
                          ? '$control ms'
                          : measured
                          ? '未响应'
                          : '未测量',
                      Icons.cloud_outlined,
                      measured ? 'HTTPS 往返' : null,
                    ),
                    _meter(
                      width,
                      'STUN 穿透',
                      stun != null
                          ? '$stun ms'
                          : measured
                          ? (stuns.isEmpty ? '未配置' : '未响应')
                          : '未测量',
                      Icons.swap_horiz_rounded,
                      measured
                          ? '${success.length} / ${stuns.length} 响应'
                          : null,
                    ),
                    _meter(
                      width,
                      '中转健康',
                      measured
                          ? (regions.isEmpty
                                ? '未公布'
                                : '$healthy / ${regions.length}')
                          : '未测量',
                      Icons.hub_outlined,
                      measured && regions.isNotEmpty ? '可用区域' : null,
                    ),
                    _meter(
                      width,
                      !d.ready && badge != null ? '上次会话路径' : '会话路径',
                      badge ?? '未建立会话',
                      Icons.route_outlined,
                      rtt is num ? 'RTT $rtt ms' : null,
                    ),
                  ],
                ),
              );
            },
          ),
        ]),
        const SizedBox(height: 16),
        ProductCard(
          Material(
            color: panel,
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('高级与诊断'),
              children: [
                ListTile(
                  title: const Text('控制服务器'),
                  subtitle: SelectableText(d.config.server),
                ),
                if (d.config.ca.isNotEmpty)
                  ListTile(
                    title: const Text('自定义 CA'),
                    subtitle: SelectableText(d.config.ca),
                  ),
                ListTile(
                  title: const Text('复制远程诊断日志'),
                  subtitle: const Text('复现后复制。仅保留本次运行的状态、耗时和错误分类，不含输入内容。'),
                  trailing: const Icon(Icons.copy_outlined),
                  onTap: () async {
                    final trace = SessionDiagnostics.local;
                    if (trace.length == 0) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('暂无远程连接记录')),
                      );
                      return;
                    }
                    try {
                      await Clipboard.setData(ClipboardData(text: trace.export()));
                    } on PlatformException {
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('复制失败，请重试')),
                      );
                      return;
                    }
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制远程诊断日志')),
                    );
                  },
                ),
                ListTile(
                  title: const Text('节点运行记录'),
                  subtitle: SelectableText(
                    d.diagnostics.isEmpty
                        ? '暂无记录'
                        : d.diagnostics.reversed.take(8).join('\n'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _meter(
    double width,
    String name,
    String value,
    IconData icon,
    String? detail,
  ) => Container(
    width: width,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(9),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 14, color: muted),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                name,
                style: const TextStyle(color: muted, fontSize: 11),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          value,
          style: const TextStyle(
            color: ink,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (detail != null)
          Text(detail, style: const TextStyle(color: muted, fontSize: 11)),
      ],
    ),
  );
}
