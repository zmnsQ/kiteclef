import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'core/native/native_bridge.dart';
import 'core/protocol/mobile_client.dart' show Json;
import 'management/management.dart';
import 'session/rtc_session.dart';
import 'shell/account.dart';
import 'shell/incoming_policy.dart';
import 'shell/design.dart';
import 'shell/android_glass.dart';
import 'shell/devices.dart';
import 'shell/login.dart';
import 'shell/session_permissions.dart';
import 'shell/trusted_devices.dart';
import 'updates/android_update.dart';
import 'terminal/terminal_workspace.dart';
import 'workbench/workbench.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const RemoteMobile(startupUpdate: androidUpdateCheck));
}

typedef UpdateCheck =
    Future<void> Function(
      BuildContext context,
      String endpoint, {
      required bool manual,
    });

class RemoteMobile extends StatelessWidget {
  const RemoteMobile({super.key, this.account, this.startupUpdate});
  final Account? account;
  final UpdateCheck? startupUpdate;
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: '筝序 · Kiteclef',
    theme: androidGlassEnabled ? androidGlassTheme(theme) : theme,
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: MobileHome(account: account, startupUpdate: startupUpdate),
  );
}

class MobileHome extends StatefulWidget {
  const MobileHome({super.key, this.account, this.startupUpdate});
  final Account? account;
  final UpdateCheck? startupUpdate;
  @override
  State<MobileHome> createState() => _HomeState();
}

class _HomeState extends State<MobileHome> {
  late final account = widget.account ?? Account();
  bool loading = true, inWorkbench = false, inTerminal = false;
  late final AppLifecycleListener _lifecycle;
  String? _terminalPeer;
  int tab = 0;
  String? initialError;
  ManagementController? manager;
  static const titles = ['设备', '协助', '我的'];
  static const navAssets = ['nav_devices', 'nav_assist', 'nav_settings'];
  @override
  void initState() {
    super.initState();
    account.addListener(_changed);
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (!loading) unawaited(account.resume());
      },
    );
    account.approve = (name, scopes, withdrawn) async {
      if (!mounted) return false;
      final navigator = Navigator.of(context, rootNavigator: true);
      final prompt = DialogRoute<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          icon: const BrandArtwork('badge_security', size: 42),
          title: Text('$name 请求协助'),
          content: Text(
            '本次允许：${scopes.map((s) => scopeNames[s]).join('、')}。你可以随时结束共享。',
          ),
          actions: [
            TextButton(
              onPressed: () => navigator.pop(false),
              child: const Text('拒绝'),
            ),
            FilledButton(
              onPressed: () => navigator.pop(true),
              child: const Text('允许此次协助'),
            ),
          ],
        ),
      );
      final choice = navigator.push(prompt);
      unawaited(
        withdrawn.then((_) {
          if (prompt.isActive && navigator.mounted) {
            navigator.removeRoute(prompt);
          }
        }),
      );
      return await choice ?? false;
    };
    account.opened = (room) {
      if (room.host) return;
      if (room.peer == _terminalPeer) {
        unawaited(_showTerminal(room, dedicated: true));
      } else {
        unawaited(_work(room: room));
      }
    };
    _boot();
  }

  Future<void> _boot() async {
    try {
      if (account.identity == null) await account.restore();
    } catch (e) {
      initialError = friendly(e);
    }
    if (mounted) {
      _changed();
      setState(() => loading = false);
      final check = widget.startupUpdate;
      if (check != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(check(context, account.server, manual: false));
        });
      }
    }
  }

  void _changed() {
    if (!mounted) return;
    if (account.identity != null) {
      manager ??= ManagementController(account.namespace)
        ..addListener(_managementChanged);
      manager!.attach(account.session);
    } else if (manager != null) {
      manager!.removeListener(_managementChanged);
      manager!.dispose();
      manager = null;
      tab = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && account.identity == null) {
          Navigator.of(context).popUntil((route) => route.isFirst);
        }
      });
    }
    setState(() {});
  }

  void _managementChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _openTerminal(Json device) async {
    final room = account.session;
    if (room != null && !room.ended) {
      if (room.host || room.peer != device['device_id']) {
        throw StateError('请先结束当前设备会话');
      }
      if (!room.terminalAvailable) {
        throw StateError('当前会话未开通终端。请从设备列表打开终端。');
      }
      await _showTerminal(room, dedicated: false);
      return;
    }
    if (_terminalPeer != null) return;
    _terminalPeer = device['device_id'];
    try {
      await account.inviteTerminal(device);
    } finally {
      _terminalPeer = null;
    }
  }

  Future<void> _showTerminal(RtcSession room, {required bool dedicated}) async {
    if (!mounted || inTerminal) return;
    inTerminal = true;
    bool wasReady = room.ready;
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ListenableBuilder(
            listenable: room,
            builder: (context, _) {
              if (room.ready) wasReady = true;
              final Widget panel;
              if (!wasReady) {
                panel = Scaffold(
                  appBar: AppBar(title: Text(room.peerName)),
                  body: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (room.ended)
                            const BrandArtwork('nav_terminal', size: 48)
                          else
                            const CircularProgressIndicator(),
                          const SizedBox(height: 20),
                          Text(room.status, textAlign: TextAlign.center),
                          if (room.ended) ...[
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('返回设备'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              } else {
                panel = TerminalWorkspacePage(
                  deviceName: room.peerName,
                  transport: room.terminal,
                );
              }
              return Stack(
                fit: StackFit.expand,
                children: [
                  // Keep the native RTC owner attached while a dedicated
                  // terminal uses its data channel without displaying video.
                  if (room.browser != null && !room.ended)
                    Positioned(
                      left: 0,
                      top: 0,
                      width: 1,
                      height: 1,
                      child: ExcludeFocus(
                        child: ExcludeSemantics(
                          child: IgnorePointer(
                            child: WebViewWidget(controller: room.browser!),
                          ),
                        ),
                      ),
                    ),
                  KeyedSubtree(
                    key: const ValueKey('terminal-panel'),
                    child: panel,
                  ),
                ],
              );
            },
          ),
        ),
      );
    } finally {
      inTerminal = false;
      if (dedicated && !room.ended) await room.finish('已离开终端');
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    account.removeListener(_changed);
    manager?.dispose();
    account.approve = null;
    account.opened = null;
    super.dispose();
  }

  void _openFiles(RtcSession room) {
    final controller = manager;
    if (controller == null || !controller.hasFileAccess(room)) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: Text('${room.peerName} · 文件传输')),
          body: SafeArea(
            child: TransferPage(controller: controller, room: room),
          ),
        ),
      ),
    );
  }

  Future<void> _work({required RtcSession room}) async {
    if (!mounted || inWorkbench) return;
    inWorkbench = true;
    var retry = false;
    final assisted = room.invite['payload']?['grant_id'] != null;
    final vault = account.scoped('layout'), api = account.api!;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (ctx) => ListenableBuilder(
          listenable: account,
          builder: (ctx, _) {
            final live =
                identical(account.session, room) &&
                room.ready &&
                !room.ended &&
                !room.host;
            final desktop = isDesktopTarget(room.peerPlatform);
            final controller = manager;
            final files = live && controller?.hasFileAccess(room) == true;
            final pads =
                live && desktop && controller?.canForwardPads(room) == true;
            final m = live ? room.metrics : const <String, dynamic>{};
            final caps = <String>{
              if (live && desktop && room.grants.contains('input')) 'input',
              if (live && room.quality) 'quality',
              if (live &&
                  desktop &&
                  room.micNegotiated &&
                  room.grants.contains('audio'))
                'microphone',
              if (live && room.grants.contains('clipboard.write'))
                'clipboard.write',
            };
            return StreamWorkbench(
              deviceName: room.peerName,
              session: WorkbenchSession(
                sessionKey: '${room.sid}:${room.generation}',
                ready: live,
                waitingForVideo:
                    live && room.screenExpected && !room.firstVideoFrame,
                status: room.status,
                width: m['width'],
                height: m['height'],
                path: m['path'],
                encodeMs: m['encode_ms'],
                rttMs: m['network_ms'] ?? m['rttMs'],
                decodeMs: m['decode_ms'],
                fps: m['fps'],
                bitrateMbps: m['bitrateMbps'],
                capabilities: caps,
                quality: room.qualityPreset,
                targetFps: room.targetFps,
                microphone: room.microphoneGate.enabled,
              ),
              video: room.browser == null
                  ? null
                  : IgnorePointer(
                      child: WebViewWidget(controller: room.browser!),
                    ),
              onInput: room.send,
              sessionActions: files || pads
                  ? Column(
                      children: [
                        if (files)
                          ListTile(
                            leading: const Icon(Icons.folder_open),
                            title: const Text('文件传输'),
                            onTap: () => _openFiles(room),
                          ),
                        if (pads)
                          SessionGamepads(
                            key: ObjectKey(room),
                            controller: controller!,
                            room: room,
                          ),
                      ],
                    )
                  : null,
              onControl: room.control,
              loadConfig: api.getConfig,
              saveConfig: (revision, prefs) async {
                await api.replaceConfig(revision, prefs);
              },
              loadLocalLayout: () => NativeBridge.readSecret(vault),
              saveLocalLayout: (v) => NativeBridge.writeSecret(vault, v),
              onExit: () => Navigator.of(ctx).pop(),
              retryLabel: assisted ? '重新输入协助码' : '重新连接',
              onRetry: room.firstVideoTimedOut
                  ? () {
                      retry = true;
                      Navigator.of(ctx).pop();
                    }
                  : null,
            );
          },
        ),
      ),
    );
    inWorkbench = false;
    if (!mounted) return;
    setState(() {
      if (retry && assisted) tab = 1;
    });
    if (retry &&
        !assisted &&
        identical(account.api, api) &&
        identical(account.session, room)) {
      try {
        final device = await api.getDevice(room.peer);
        if (mounted &&
            identical(account.api, api) &&
            identical(account.session, room)) {
          await account.invite(device);
        }
      } catch (error) {
        if (mounted && identical(account.api, api)) {
          account.setNotice(friendly(error));
        }
      }
    }
  }

  Future<void> _logout() async {
    bool forget = false;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('退出账号？'),
          content: CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: forget,
            onChanged: (v) => update(() => forget = v ?? false),
            title: const Text('同时忘掉此设备'),
            subtitle: const Text('下次登录时重新验证邮箱'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('退出'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || confirm != true) return;
    await account.logout(forgetDevice: forget);
    if (mounted) {
      setState(() {
        initialError = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = account;
    if (loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (a.identity == null) {
      return LoginPage(
        account: a,
        initialError: a.notice.isEmpty ? initialError : a.notice,
      );
    }
    final room = a.session;
    final pages = [
      DevicesPage(
        account: a,
        assist: () => setState(() => tab = 1),
        openTerminal: _openTerminal,
      ),
      AssistancePage(account: a),
      _profile(),
    ];
    return Scaffold(
      body: androidGlassBackdrop(
        SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                children: [
                  Padding(
                    padding: androidGlassEnabled
                        ? const EdgeInsets.fromLTRB(16, 5, 12, 6)
                        : const EdgeInsets.fromLTRB(22, 16, 16, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (androidGlassEnabled)
                                const Padding(
                                  padding: EdgeInsets.only(bottom: 4),
                                  child: Row(
                                    children: [
                                      BrandArtwork(
                                        'kiteclef_logo_mark_alpha',
                                        size: 17,
                                      ),
                                      SizedBox(width: 7),
                                      Text(
                                        '筝序 · Kiteclef',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: glassMuted,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: .45,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              else
                                const Text(
                                  '筝序 · Kiteclef',
                                  style: TextStyle(
                                    fontSize: 12,
                                    letterSpacing: .4,
                                    color: muted,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              Text(
                                titles[tab],
                                style: TextStyle(
                                  fontSize: androidGlassEnabled ? 23 : 32,
                                  letterSpacing: -1,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (tab == 0) _refreshDevicesButton(a),
                      ],
                    ),
                  ),
                  if (a.notice.isNotEmpty)
                    MaterialBanner(
                      content: Text(a.notice),
                      actions: [
                        TextButton(
                          onPressed: () => a.setNotice(''),
                          child: const Text('收起'),
                        ),
                      ],
                    ),
                  if (room != null && !room.ended)
                    Container(
                      margin: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                      decoration: BoxDecoration(
                        color: const Color(0xfffdefeb),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xfffbd5cc)),
                      ),
                      child: Material(
                        type: MaterialType.transparency,
                        child: ListTile(
                          dense: true,
                          leading: Icon(
                            room.host
                                ? Icons.screen_share_outlined
                                : Icons.cast_connected_rounded,
                            color: accent,
                          ),
                          title: Text(room.peerName),
                          subtitle: Text(room.status),
                          onTap: room.host ? null : () => _work(room: room),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (manager?.hasFileAccess(room) == true)
                                IconButton(
                                  tooltip: '会话文件传输',
                                  onPressed: () => _openFiles(room),
                                  icon: Badge(
                                    isLabelVisible: manager!.pendingOffers > 0,
                                    label: Text('${manager!.pendingOffers}'),
                                    child: const Icon(Icons.folder_open),
                                  ),
                                ),
                              if (room.ready &&
                                  !room.host &&
                                  room.terminalAvailable)
                                IconButton(
                                  tooltip: '打开远程终端',
                                  icon: const BrandArtwork(
                                    'nav_terminal',
                                    size: 24,
                                  ),
                                  onPressed: () =>
                                      _showTerminal(room, dedicated: false),
                                ),
                              if (room.host && room.ready)
                                IconButton(
                                  tooltip: '管理共享权限',
                                  icon: const BrandArtwork(
                                    'badge_security',
                                    size: 26,
                                  ),
                                  onPressed: () => showModalBottomSheet<void>(
                                    context: context,
                                    showDragHandle: true,
                                    builder: (_) =>
                                        SessionPermissionSheet(room),
                                  ),
                                ),
                              TextButton(
                                onPressed: () => room.finish('已结束会话'),
                                child: const Text('断开'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (room != null && room.ended && tab == 0)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        room.status,
                        style: const TextStyle(color: muted),
                      ),
                    ),
                  if (room?.host == true &&
                      room!.browser != null &&
                      !room.ended)
                    SizedBox(
                      width: 1,
                      height: 1,
                      child: ExcludeSemantics(
                        child: WebViewWidget(controller: room.browser!),
                      ),
                    ),
                  if (room != null &&
                      room.ready &&
                      !room.ended &&
                      room.clipboard != null &&
                      room.grants.contains(
                        room.host ? 'clipboard.write' : 'clipboard.read',
                      ))
                    ListTile(
                      dense: true,
                      title: const Text('对端发来剪贴板文本'),
                      trailing: TextButton(
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: room.clipboard!),
                          );
                          room.clearClipboard();
                        },
                        child: const Text('复制到本机'),
                      ),
                    ),
                  Expanded(child: pages[tab]),
                ],
              ),
            ),
          ),
        ),
      ),
      bottomNavigationBar: androidGlassEnabled
          ? ColoredBox(
              color: Colors.white,
              child: SafeArea(
                top: false,
                minimum: EdgeInsets.zero,
                child: Center(
                  heightFactor: 1,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 550),
                    child: AndroidGlassTabs(
                      key: const Key('android-glass-navigation'),
                      labels: titles,
                      icons: navAssets.map(brandGlyph).toList(growable: false),
                      selected: tab,
                      onSelected: (i) => setState(() => tab = i),
                    ),
                  ),
                ),
              ),
            )
          : DecoratedBox(
              decoration: const BoxDecoration(
                color: Colors.white,
                boxShadow: [
                  BoxShadow(
                    color: Color(0x0a101828),
                    blurRadius: 16,
                    offset: Offset(0, -2),
                  ),
                ],
              ),
              child: NavigationBar(
                height: 69,
                elevation: 0,
                backgroundColor: Colors.white,
                indicatorColor: const Color(0xfffdefeb),
                selectedIndex: tab,
                onDestinationSelected: (i) => setState(() => tab = i),
                destinations: [
                  for (var i = 0; i < titles.length; i++)
                    NavigationDestination(
                      icon: Icon(brandGlyph(navAssets[i]), size: 23),
                      label: titles[i],
                    ),
                ],
              ),
            ),
    );
  }

  Widget _refreshDevicesButton(Account a) {
    final button = IconButton.filledTonal(
      tooltip: '刷新设备',
      style: androidGlassEnabled
          ? IconButton.styleFrom(
              backgroundColor: Colors.transparent,
              minimumSize: const Size(48, 48),
            )
          : null,
      icon: const Icon(Icons.refresh_rounded),
      onPressed: () async {
        try {
          await a.reconnect();
          await a.refresh();
        } catch (e) {
          a.setNotice(friendly(e));
        }
      },
    );
    return button;
  }

  Widget _profile() => ListView(
    padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
    children: [
      DeviceCover(
        art: 'profile',
        height: 135,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              const BrandArtwork('nav_settings', size: 30),
              const SizedBox(height: 6),
              Text(
                account.email,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: ink,
                  fontSize: 19,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
      section('本机与服务'),
      Panel(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        Column(
          children: [
            ListTile(
              leading: const Glyph(Icons.phone_iphone_rounded),
              title: Text(account.name),
              subtitle: const Text('本机名称'),
            ),
            ListTile(
              leading: const Glyph(
                Icons.dns_outlined,
                color: Color(0xff1570ef),
              ),
              title: Text(account.server),
              subtitle: const Text('控制服务地址'),
            ),
          ],
        ),
      ),
      section('账号与应用'),
      Panel(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        Column(
          children: [
            ListTile(
              leading: const Glyph(Icons.screen_share_outlined),
              title: const Text('接收连接'),
              subtitle: Text(switch (account.incomingMode) {
                IncomingMode.auto => '同账号直接连接；协助码需确认',
                IncomingMode.disabled => '已关闭接收',
              }),
              trailing: PopupMenuButton<IncomingMode>(
                tooltip: '更改接收规则',
                initialValue: account.incomingMode,
                enabled: !account.savingIncomingMode,
                onSelected: (mode) async {
                  try {
                    await account.setIncomingMode(mode);
                  } catch (e) {
                    account.setNotice('接收规则保存失败，已暂停接收');
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: IncomingMode.auto, child: Text('开启接收')),
                  PopupMenuItem(
                    value: IncomingMode.disabled,
                    child: Text('关闭接收'),
                  ),
                ],
              ),
            ),
            ListTile(
              leading: const Glyph(Icons.verified_user_outlined),
              title: const Text('已信任的登录设备'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => TrustedDevicesPage(account),
                ),
              ),
            ),
            if (Theme.of(context).platform == TargetPlatform.android)
              ListTile(
                leading: const Glyph(Icons.system_update_rounded),
                title: const Text('检查更新'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => (widget.startupUpdate ?? androidUpdateCheck)(
                  context,
                  account.server,
                  manual: true,
                ),
              ),
          ],
        ),
      ),
      const SizedBox(height: 24),
      OutlinedButton(onPressed: _logout, child: const Text('退出账号')),
    ],
  );
}
