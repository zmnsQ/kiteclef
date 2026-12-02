import 'dart:async';
import 'dart:io' show exit;
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';

import 'state/desk_controller.dart';
import 'state/tray_bridge.dart';
import 'state/update_checker.dart';
import 'rpc/input_diagnostic.dart';

import 'ui/design.dart';
import 'ui/devices.dart';
import 'ui/device_sidebar.dart';
import 'ui/session_tool.dart';
import 'ui/login.dart';
import 'ui/assist.dart';
import 'ui/local_role.dart';
import 'ui/product_pages.dart';

import 'ui/session.dart';
import 'ui/inbound_panel.dart';
import 'ui/permission_onboarding.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (await inputDiagnostic()) exit(0);
  runApp(const DeskApp(permissionOnboarding: true));
}

class DeskApp extends StatefulWidget {
  const DeskApp({
    super.key,
    this.controller,
    this.permissionOnboarding = false,
    this.restoreOnStart,
    this.autoCheckUpdates,
    this.updateChecker,
  });
  final DeskController? controller;
  final bool? restoreOnStart, autoCheckUpdates;
  final UpdateChecker? updateChecker;

  /// Offer the first-launch permission guide. Off by default so embedding
  /// and widget tests never see a system-dependent dialog.
  final bool permissionOnboarding;
  @override
  State<DeskApp> createState() => _DeskAppState();
}

class _DeskAppState extends State<DeskApp> {
  late final d = widget.controller ?? DeskController();
  final tray = TrayBridge();
  late final updater = widget.updateChecker ?? UpdateChecker();
  Future<UpdateResult>? checking;
  (String, String)? checkingSource;
  bool updateDialogOpen = false, showCheckResult = false;

  Future<void> checkUpdates({bool silent = false}) async {
    final server = d.config.server, ca = d.config.ca;
    final source = (server, ca);
    if (checking != null && checkingSource == source) {
      if (!silent) showCheckResult = true;
      return;
    }
    checkingSource = source;
    showCheckResult = !silent;
    final lookup = checking = updater.check(server, ca: ca);
    final result = await lookup;
    if (!identical(checking, lookup)) return;
    checking = null;
    final ctx = nav.currentState?.overlay?.context;
    if (!mounted ||
        exiting ||
        server != d.config.server ||
        ca != d.config.ca ||
        ctx == null ||
        !ctx.mounted ||
        updateDialogOpen) {
      return;
    }
    final release = result.release;
    if (release == null) {
      if (showCheckResult) {
        messages.currentState?.showSnackBar(
          SnackBar(
            content: Text(
              result.status == UpdateStatus.current
                  ? '已是最新版本'
                  : '暂时无法检查更新，请稍后再试。',
            ),
          ),
        );
      }
      return;
    }
    updateDialogOpen = true;
    try {
      await showDialog<void>(
        context: ctx,
        builder: (dialog) => AlertDialog(
          title: const Text('发现新版本'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${updater.currentVersion} → ${release.version}'),
                if (release.notes.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    release.notes,
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
            if (release.sums case final uri?)
              TextButton(
                onPressed: () => action(dialog, () => tray.openLink(uri)),
                child: const Text('SHA256SUMS.txt'),
              ),
            if ((release.download ?? release.page) case final uri?)
              FilledButton(
                onPressed: () => action(dialog, () => tray.openLink(uri)),
                child: Text(release.download != null ? '下载安装包' : '查看发布页'),
              ),
          ],
        ),
      );
    } finally {
      updateDialogOpen = false;
    }
  }

  void syncTray() {
    unawaited(
      tray.sync(
        online: d.signalingOnline,
        incoming: d.allowIncoming,
        canToggle: d.signalingOnline && !d.busy && !d.changingIncoming,
      ),
    );
  }

  final nav = GlobalKey<NavigatorState>();
  final messages = GlobalKey<ScaffoldMessengerState>();
  late final StreamSubscription<String> notes;
  late final AppLifecycleListener lifecycle;
  String? offered, selectedDeviceId;
  DialogRoute<void>? approvalRoute;
  var tab = _WorkspacePage.devices;
  bool assistVisited = false;
  String? backgroundSession;

  void showPage(_WorkspacePage page) => setState(() {
    tab = page;
    if (page == _WorkspacePage.devices) selectedDeviceId = null;
  });

  Future<void> allDevices(BuildContext ctx) async {
    if (!d.signedIn && !await showAccountLogin(ctx, d)) return;
    if (mounted && d.signedIn) showPage(_WorkspacePage.devices);
  }

  void showCanvas() => setState(() => backgroundSession = null);

  Future<void> accountMenu(BuildContext ctx) async {
    if (!d.signedIn) {
      await showAccountLogin(ctx, d);
      return;
    }
    final who = d.identity;
    final choice = await showDialog<String>(
      context: ctx,
      builder: (dialog) => SimpleDialog(
        title: Text(d.config.email.isEmpty ? '我的账号' : d.config.email),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialog, 'identity'),
            child: const Text('本机信息'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialog, 'logout'),
            child: const Text('退出登录'),
          ),
        ],
      ),
    );
    if (!ctx.mounted || !identical(who, d.identity)) return;
    if (choice == 'identity') {
      await showIdentity(ctx, d);
    } else if (choice == 'logout') {
      d.config.password = '';
      setState(() {
        tab = _WorkspacePage.devices;
        assistVisited = false;
        selectedDeviceId = null;
        backgroundSession = null;
      });
      await action(ctx, d.logout);
      if (mounted && !exiting && d.config.bidirectional) await d.startGuest();
    }
  }

  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(
      onResume: bootGuest,
      onExitRequested: () async {
        exiting = true;
        await d.disconnectIdentity();
        return AppExitResponse.exit;
      },
    );
    notes = d.notices.stream.listen(
      (s) => messages.currentState?.showSnackBar(SnackBar(content: Text(s))),
    );
    d.addListener(prompt);
    d.addListener(syncTray);
    unawaited(
      tray
          .initialize(
            toggleIncoming: () async {
              final ctx = nav.currentState?.overlay?.context;
              if (ctx != null &&
                  d.signalingOnline &&
                  !d.busy &&
                  !d.changingIncoming) {
                await action(ctx, () async {
                  await selectRole(ctx, d, !d.allowIncoming);
                });
              }
            },
            checkUpdates: checkUpdates,
          )
          .then((_) {
            if (mounted) syncTray();
          }),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      bootGuest();
      if (widget.autoCheckUpdates ?? (widget.controller == null)) {
        unawaited(checkUpdates(silent: true));
      }
    });
    if (widget.permissionOnboarding) {
      // Let the workspace settle (and the Windows node start) before probing.
      Timer(const Duration(milliseconds: 1200), offerPermissionGuide);
    }
  }

  Future<void> offerPermissionGuide() async {
    if (!mounted || exiting || !d.config.bidirectional) return;
    try {
      await maybeShowPermissionOnboarding(
        () => nav.currentState?.overlay?.context,
        probe: SystemPermissionProbe(d),
        store: OnboardingStore.forConfig(d.config),
      );
    } catch (_) {
      // A guide that cannot be shown must never break startup.
    }
  }

  bool exiting = false;
  void bootGuest() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        exiting ||
        d.signedIn ||
        (d.authenticated && !d.awaitingRestore) ||
        d.guestStarting ||
        (d.guestError != null && !d.awaitingRestore) ||
        !d.config.bidirectional ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      return;
    }
    unawaited(
      (widget.restoreOnStart ?? (widget.controller == null))
          ? d.restoreOrStartGuest()
          : d.startGuest(),
    );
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
    d.removeListener(syncTray);
    tray.dispose();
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
        final outbound = !d.isSessionHost && (d.connecting || d.sid != null);
        if (outbound && (d.sid == null || backgroundSession != d.sid)) {
          return Scaffold(
            body: SafeArea(
              child: SessionPage(
                d,
                onWorkspace: () {
                  if (d.sid == null) return;
                  setState(() {
                    backgroundSession = d.sid;
                    tab = _WorkspacePage.devices;
                    selectedDeviceId = d.peer;
                  });
                },
              ),
            ),
          );
        }
        final devices = d.signedIn
            ? d.directoryForDisplay
            : <Map<String, dynamic>>[];
        final selected = devices
            .where((device) => device['device_id'] == selectedDeviceId)
            .firstOrNull;
        void settings() => showPage(_WorkspacePage.settings);
        void assist() => showPage(_WorkspacePage.assist);
        void account() => unawaited(accountMenu(context));
        void incoming() => action(context, () async {
          await selectRole(context, d, !d.allowIncoming);
        });
        final tools = WorkspaceToolbar(
          onAssist: assist,
          onAccount: account,
          onSettings: settings,
          onIncoming: d.authenticated && !d.busy && !d.changingIncoming
              ? incoming
              : null,
          incoming: d.allowIncoming,
        );
        if (tab == _WorkspacePage.assist) assistVisited = true;
        return Scaffold(
          body: SafeArea(
            child: InboundWorkspace(
              d,
              onFiles: () =>
                  showSessionTool(context, d, '文件传输', (_) => TransfersPage(d)),
              child: Row(
                children: [
                  DeviceSidebar(
                    d: d,
                    devices: devices,
                    selectedId: tab == _WorkspacePage.devices
                        ? (selected?['device_id'])
                        : null,
                    overview: tab == _WorkspacePage.devices && selected == null,
                    assisting: tab == _WorkspacePage.assist,
                    onSelect: (id) => setState(() {
                      selectedDeviceId = id;
                      tab = _WorkspacePage.devices;
                    }),
                    onLocal: () => showPage(_WorkspacePage.devices),
                    onAll: () => allDevices(context),
                    onAssist: assist,
                    onAccount: account,
                    onIncoming: incoming,
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        if (outbound &&
                            (tab != _WorkspacePage.devices ||
                                selected?['device_id'] != d.peer))
                          Material(
                            color: selectedSurface,
                            child: ListTile(
                              dense: true,
                              leading: const Icon(Icons.cast_connected_rounded),
                              title: Text('正在控制 ${d.visitorName}'),
                              trailing: TextButton(
                                onPressed: showCanvas,
                                child: const Text('显示远控窗口'),
                              ),
                            ),
                          ),
                        if (tab != _WorkspacePage.devices || selected == null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 8, 20, 0),
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: tools,
                            ),
                          ),
                        Expanded(
                          child: IndexedStack(
                            index: tab.index,
                            children: [
                              if (tab == _WorkspacePage.devices)
                                DevicesPage(
                                  d,
                                  onAssist: assist,
                                  selectedDeviceId: selected?['device_id'],
                                  onSelectDevice: (id) =>
                                      setState(() => selectedDeviceId = id),
                                  onShowAll: () =>
                                      showPage(_WorkspacePage.devices),
                                  onCanvas: showCanvas,
                                  onSettings: settings,
                                  onAccount: account,
                                  onIncoming: incoming,
                                )
                              else
                                const SizedBox.shrink(),
                              if (assistVisited)
                                AssistPage(d)
                              else
                                const SizedBox.shrink(),
                              if (tab == _WorkspacePage.settings)
                                SettingsPage(
                                  d,
                                  tray: tray,
                                  checkUpdates: checkUpdates,
                                  version: updater.currentVersion,
                                )
                              else
                                const SizedBox.shrink(),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}

enum _WorkspacePage { devices, assist, settings }
