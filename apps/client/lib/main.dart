import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';

import 'state/desk_controller.dart';
import 'rpc/input_diagnostic.dart';

import 'dart:io';

import 'ui/design.dart';
import 'ui/devices.dart';
import 'ui/desktop_tools.dart';
import 'ui/login.dart';
import 'ui/assist.dart';
import 'ui/local_role.dart';
import 'ui/product_pages.dart';
import 'ui/ports.dart';
import 'ui/peripherals.dart';
import 'ui/session.dart';
import 'ui/inbound_panel.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (await inputDiagnostic()) exit(0);
  runApp(const DeskApp());
}

class DeskApp extends StatefulWidget {
  const DeskApp({super.key, this.controller});
  final DeskController? controller;
  @override
  State<DeskApp> createState() => _DeskAppState();
}

class _DeskAppState extends State<DeskApp> {
  late final d = widget.controller ?? DeskController();
  final nav = GlobalKey<NavigatorState>();
  final messages = GlobalKey<ScaffoldMessengerState>();
  late final StreamSubscription<String> notes;
  late final AppLifecycleListener lifecycle;
  String? offered, selectedDeviceId;
  DialogRoute<void>? approvalRoute;
  var tab = _WorkspacePage.devices;
  bool assistVisited = false;
  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(
      onResume: bootGuest,
      onExitRequested: () async {
        exiting = true;
        await d.logout();
        return AppExitResponse.exit;
      },
    );
    notes = d.notices.stream.listen(
      (s) => messages.currentState?.showSnackBar(SnackBar(content: Text(s))),
    );
    d.addListener(prompt);
    WidgetsBinding.instance.addPostFrameCallback((_) => bootGuest());
  }

  bool exiting = false;
  void bootGuest() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        exiting ||
        d.signedIn ||
        d.authenticated ||
        d.guestStarting ||
        d.guestError != null ||
        !d.config.bidirectional ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      return;
    }
    unawaited(d.startGuest());
  }

  void prompt() {
    final invite = d.invite;
    if (!d.authenticated || invite == null) {
      if (!d.authenticated) selectedDeviceId = null;
      offered = null;
      final stale = approvalRoute;
      approvalRoute = null;
      if (stale != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (stale.isActive) nav.currentState?.removeRoute(stale);
        });
      }
      return;
    }
    if (offered == invite['sid']) return;
    offered = invite['sid'];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = nav.currentState?.overlay?.context;
      if (context == null || !identical(d.invite, invite)) return;
      final device =
          d.devices
              .where((e) => e['device_id'] == invite['peer_id'])
              .firstOrNull ??
          {
            'device_id': invite['peer_id'],
            'display_name': invite['peer_name'] ?? '远端设备',
          };
      final prior = approvalRoute;
      if (prior != null && prior.isActive) nav.currentState?.removeRoute(prior);
      final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PairDialog(d, device, invite: invite),
      );
      approvalRoute = route;
      unawaited(
        nav.currentState!.push(route).then((_) {
          if (approvalRoute == route) approvalRoute = null;
        }),
      );
    });
  }

  @override
  void dispose() {
    lifecycle.dispose();
    notes.cancel();
    d.removeListener(prompt);
    if (widget.controller == null) d.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '筝序 · Kiteclef',
    theme: deskTheme(),
    builder: (_, child) => DesktopPolicyScope(d: d, child: child!),
    debugShowCheckedModeBanner: false,
    navigatorKey: nav,
    scaffoldMessengerKey: messages,
    home: ListenableBuilder(
      listenable: d,
      builder: (context, _) {
        if (!d.isSessionHost && (d.connecting || d.sid != null)) {
          return Scaffold(body: SafeArea(child: SessionPage(d)));
        }
        return Scaffold(
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, c) {
                final narrow = c.maxWidth < 880;
                final devices =
                    (d.signedIn ? d.devices : <Map<String, dynamic>>[])
                        .where(
                          (device) =>
                              device['device_id'] is String &&
                              device['revoked'] != true,
                        )
                        .toList()
                      ..sort((a, b) {
                        final localId = d.identity?['device_id'];
                        final localA = a['device_id'] == localId,
                            localB = b['device_id'] == localId;
                        if (localA != localB) return localA ? -1 : 1;
                        return compareDirectoryDevices(a, b);
                      });
                Widget navItem(_WorkspacePage page) {
                  final selected =
                      tab == page &&
                      (page != _WorkspacePage.devices ||
                          selectedDeviceId == null);
                  return _NavigationItem(
                    actionKey: page == _WorkspacePage.assist
                        ? const Key('open-assist')
                        : page == _WorkspacePage.ports
                        ? const Key('nav-ports')
                        : ValueKey('nav-${page.index}'),
                    icon: page.icon,
                    asset: switch (page) {
                      _WorkspacePage.devices => 'devices',
                      _WorkspacePage.assist => 'assist',
                      _WorkspacePage.transfers => 'transfer',
                      _WorkspacePage.gaming => 'gaming',
                      _WorkspacePage.terminal => 'terminal',
                      _WorkspacePage.seamless => 'devices',
                      _WorkspacePage.peripherals => 'peripherals',
                      _WorkspacePage.ports => 'ports',
                      _WorkspacePage.settings => 'settings',
                    },
                    label: page.label,
                    compact: narrow,
                    selected: selected,
                    onTap: () => setState(() {
                      tab = page;
                      if (page == _WorkspacePage.devices) {
                        selectedDeviceId = null;
                      }
                    }),
                  );
                }

                final nav = Container(
                  width: narrow ? 70 : 216,
                  padding: EdgeInsets.fromLTRB(
                    narrow ? 10 : 14,
                    Platform.isMacOS ? 44 : 20,
                    narrow ? 10 : 14,
                    14,
                  ),
                  decoration: const BoxDecoration(
                    color: panel,
                    border: Border(right: BorderSide(color: line)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Brand(compact: narrow),
                      ),
                      const SizedBox(height: 25),
                      Expanded(
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (!narrow) const _NavigationGroup('设备'),
                              navItem(_WorkspacePage.devices),
                              if (!narrow)
                                for (final device in devices.take(5))
                                  _NavigationItem(
                                    actionKey: ValueKey(
                                      'sidebar-device-${device['device_id']}',
                                    ),
                                    label: (device['display_name'] ?? '远端设备')
                                        .toString(),
                                    icon: Icons.computer_rounded,
                                    online: device['presence'] == 'online',
                                    compact: false,
                                    selected:
                                        tab == _WorkspacePage.devices &&
                                        selectedDeviceId == device['device_id'],
                                    onTap: () => setState(() {
                                      selectedDeviceId =
                                          device['device_id'] as String;
                                      tab = _WorkspacePage.devices;
                                    }),
                                  ),
                              if (narrow)
                                const Divider(height: 24)
                              else
                                const _NavigationGroup('连接与工具'),
                              for (final page in [
                                _WorkspacePage.assist,
                                _WorkspacePage.transfers,
                                _WorkspacePage.terminal,
                                _WorkspacePage.seamless,
                                _WorkspacePage.ports,
                                _WorkspacePage.peripherals,
                                _WorkspacePage.gaming,
                              ])
                                navItem(page),
                            ],
                          ),
                        ),
                      ),
                      navItem(_WorkspacePage.settings),
                      const Divider(height: 16),
                      if (narrow)
                        IconButton(
                          tooltip: d.allowIncoming ? '关闭本机被控' : '开启本机被控',
                          icon: Icon(
                            d.allowIncoming
                                ? Icons.toggle_on
                                : Icons.toggle_off,
                            color: d.allowIncoming ? mint : muted,
                          ),
                          onPressed:
                              !d.authenticated || d.busy || d.changingIncoming
                              ? null
                              : () => action(context, () async {
                                  await selectRole(
                                    context,
                                    d,
                                    !d.allowIncoming,
                                  );
                                }),
                        )
                      else
                        Row(
                          children: [
                            const Icon(
                              Icons.phonelink_lock_outlined,
                              size: 17,
                              color: muted,
                            ),
                            const SizedBox(width: 8),
                            const Expanded(
                              child: Text(
                                '允许本机被控',
                                style: TextStyle(fontSize: 13),
                              ),
                            ),
                            Transform.scale(
                              scale: .78,
                              child: Switch(
                                key: const Key('host-mode-toggle'),
                                value: d.allowIncoming,
                                onChanged:
                                    !d.authenticated ||
                                        d.busy ||
                                        d.changingIncoming
                                    ? null
                                    : (v) => action(context, () async {
                                        await selectRole(context, d, v);
                                      }),
                              ),
                            ),
                          ],
                        ),
                      const Divider(height: 23),
                      if (!d.signedIn)
                        Tooltip(
                          message: '未登录 · 登录账号',
                          child: TextButton(
                            key: const Key('account-login'),
                            style: TextButton.styleFrom(
                              alignment: narrow
                                  ? Alignment.center
                                  : Alignment.centerLeft,
                              padding: EdgeInsets.symmetric(
                                horizontal: narrow ? 3 : 6,
                              ),
                            ),
                            onPressed: () => showAccountLogin(context, d),
                            child: narrow
                                ? const Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.person_outline_rounded,
                                        size: 19,
                                      ),
                                      Text(
                                        '未登录',
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: muted,
                                        ),
                                      ),
                                    ],
                                  )
                                : const Row(
                                    children: [
                                      CircleAvatar(
                                        radius: 16,
                                        backgroundColor: panel2,
                                        child: Icon(
                                          Icons.person_outline_rounded,
                                          color: muted,
                                          size: 19,
                                        ),
                                      ),
                                      SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '未登录',
                                              style: TextStyle(
                                                color: ink,
                                                fontWeight: FontWeight.w600,
                                                fontSize: 13,
                                              ),
                                            ),
                                            Text(
                                              '登录账号',
                                              style: TextStyle(
                                                color: primary,
                                                fontSize: 12,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        )
                      else
                        PopupMenuButton<String>(
                          tooltip: '账户与安全',
                          onSelected: (v) => action(context, () async {
                            if (v == 'logout') {
                              d.config.password = '';
                              tab = _WorkspacePage.devices;
                              assistVisited = false;
                              await d.logout();
                              if (mounted &&
                                  !exiting &&
                                  d.config.bidirectional) {
                                await d.startGuest();
                              }
                            } else {
                              await showIdentity(context, d);
                            }
                          }),
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: 'identity',
                              child: Text('本机信息'),
                            ),
                            PopupMenuItem(value: 'logout', child: Text('退出登录')),
                          ],
                          child: Row(
                            mainAxisAlignment: narrow
                                ? MainAxisAlignment.center
                                : MainAxisAlignment.start,
                            children: [
                              CircleAvatar(
                                radius: 17,
                                backgroundColor: panel2,
                                child: Text(
                                  d.config.email.isEmpty
                                      ? 'R'
                                      : d.config.email
                                            .substring(0, 1)
                                            .toUpperCase(),
                                  style: const TextStyle(
                                    color: mint,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              if (!narrow) ...[
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        d.config.email.split('@').first,
                                        overflow: TextOverflow.ellipsis,
                                        maxLines: 1,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      const Row(
                                        children: [
                                          Icon(
                                            Icons.circle,
                                            size: 6,
                                            color: onlineDot,
                                          ),
                                          SizedBox(width: 5),
                                          Text(
                                            '服务在线',
                                            style: TextStyle(
                                              color: muted,
                                              fontSize: 11,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                                const Icon(
                                  Icons.unfold_more,
                                  size: 15,
                                  color: muted,
                                ),
                              ],
                            ],
                          ),
                        ),
                    ],
                  ),
                );
                if (tab == _WorkspacePage.assist) assistVisited = true;
                final page = IndexedStack(
                  index: tab.index,
                  children: [
                    for (final page in _WorkspacePage.values)
                      if (tab == page ||
                          (page == _WorkspacePage.assist && assistVisited))
                        switch (page) {
                          _WorkspacePage.devices => DevicesPage(
                            d,
                            onAssist: () =>
                                setState(() => tab = _WorkspacePage.assist),
                            selectedDeviceId: selectedDeviceId,
                            onSelectDevice: (id) =>
                                setState(() => selectedDeviceId = id),
                            onShowAll: () =>
                                setState(() => selectedDeviceId = null),
                          ),
                          _WorkspacePage.assist => AssistPage(d),
                          _WorkspacePage.transfers => TransfersPage(d),
                          _WorkspacePage.gaming =>
                            d.signedIn
                                ? GamingPage(d)
                                : ListView(
                                    padding: const EdgeInsets.all(28),
                                    children: [
                                      const PageTitle('游戏与键位'),
                                      const SizedBox(height: 24),
                                      ProductCard(
                                        ListTile(
                                          contentPadding: EdgeInsets.zero,
                                          leading: const Icon(
                                            Icons.sports_esports_outlined,
                                          ),
                                          title: const Text('账号键位方案'),
                                          trailing: TextButton(
                                            onPressed: () =>
                                                showAccountLogin(context, d),
                                            child: const Text('登录账号'),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                          _WorkspacePage.terminal => ToolDevices(d, "terminal"),
                          _WorkspacePage.seamless => ToolDevices(d, "seamless"),
                          _WorkspacePage.ports => PortsPage(d),
                          _WorkspacePage.peripherals => PeripheralsPage(d),
                          _WorkspacePage.settings => SettingsPage(d),
                        }
                      else
                        const SizedBox.shrink(),
                  ],
                );
                return InboundWorkspace(
                  d,
                  onFiles: () => setState(() => tab = _WorkspacePage.transfers),
                  child: Row(
                    children: [
                      nav,
                      Expanded(child: page),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    ),
  );
}

class _NavigationGroup extends StatelessWidget {
  const _NavigationGroup(this.label);
  final String label;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(11, 15, 8, 7),
    child: Text(
      label,
      style: const TextStyle(
        color: muted,
        fontSize: 11,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}

class _NavigationItem extends StatelessWidget {
  const _NavigationItem({
    required this.actionKey,
    required this.label,
    required this.icon,
    required this.compact,
    required this.selected,
    required this.onTap,
    this.online,
    this.asset,
  });
  final Key actionKey;
  final String label;
  final IconData icon;
  final bool compact, selected;
  final bool? online;
  final String? asset;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final device = online != null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Tooltip(
        message: label,
        child: Material(
          color: selected ? selectedSurface : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            key: actionKey,
            onTap: onTap,
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              height: device ? 34 : 40,
              child: Row(
                mainAxisAlignment: compact
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  if (!compact) SizedBox(width: device ? 22 : 11),
                  if (asset != null)
                    Image.asset(
                      'assets/studio/$asset.png',
                      width: 24,
                      height: 24,
                      excludeFromSemantics: true,
                      errorBuilder: (_, _, _) =>
                          Icon(icon, size: 20, color: primary),
                    )
                  else
                    Icon(
                      icon,
                      size: device ? 15 : 19,
                      color: selected ? mint : muted,
                    ),
                  if (!compact) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: device ? 12 : 14,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: selected
                              ? mint
                              : device
                              ? muted
                              : ink,
                        ),
                      ),
                    ),
                    if (device)
                      Semantics(
                        label: online! ? '在线' : '离线',
                        child: Icon(
                          Icons.circle,
                          size: 6,
                          color: online! ? onlineDot : faint,
                        ),
                      ),
                    const SizedBox(width: 11),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _NavigationSection { devices, tools, preferences }

enum _WorkspacePage {
  devices('全部设备', Icons.devices_rounded, _NavigationSection.devices),
  assist('远程协助', Icons.support_agent_rounded, _NavigationSection.tools),
  transfers('传输中心', Icons.swap_vert_rounded, _NavigationSection.tools),
  gaming('游戏与键位', Icons.sports_esports_outlined, _NavigationSection.tools),
  settings('系统设置', Icons.tune_rounded, _NavigationSection.preferences),
  ports('端口映射', Icons.device_hub_outlined, _NavigationSection.tools),
  peripherals('外设管理', Icons.usb_rounded, _NavigationSection.tools),
  terminal('远程终端', Icons.terminal, _NavigationSection.tools),
  seamless('融合桌面', Icons.filter_none, _NavigationSection.tools);

  const _WorkspacePage(this.label, this.icon, this.section);
  final String label;
  final IconData icon;
  final _NavigationSection section;
}
