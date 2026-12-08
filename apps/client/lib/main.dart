import 'dart:async';
import 'dart:io' show Platform, exit;
import 'dart:ui' show AppExitResponse, FlutterView;

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'state/desk_controller.dart';
import 'state/session_diagnostics.dart';
import 'state/tray_bridge.dart';
import 'state/update_checker.dart';
import 'state/mac_update.dart';
import 'state/windows_gamepad_driver.dart';
import 'ui/update_dialog.dart';
import 'rpc/input_diagnostic.dart';

import 'ui/design.dart';
import 'ui/devices.dart';
import 'ui/device_session_tools.dart';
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
  final app = DeskApp(
    permissionOnboarding: true,
    separateWindow: Platform.isMacOS,
    ensureWindowsGamepadDriver: Platform.isWindows
        ? WindowsGamepadDriver.local.ensure
        : null,
  );
  const enableWindowsUia = bool.fromEnvironment('KITECLEF_QA_WINDOWS_UIA');
  runApp(
    Platform.isWindows && enableWindowsUia
        ? WindowsUiaTestScope(child: app)
        : app,
  );
}

/// Keeps Flutter's semantics tree available in a deliberate Windows QA build.
/// Production builds do not construct this scope unless explicitly enabled.
class WindowsUiaTestScope extends StatefulWidget {
  const WindowsUiaTestScope({super.key, required this.child});

  final Widget child;

  @override
  State<WindowsUiaTestScope> createState() => _WindowsUiaTestScopeState();
}

class _WindowsUiaTestScopeState extends State<WindowsUiaTestScope> {
  late final SemanticsHandle _handle;

  @override
  void initState() {
    super.initState();
    _handle = SemanticsBinding.instance.ensureSemantics();
  }

  @override
  void dispose() {
    _handle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class DeskApp extends StatefulWidget {
  const DeskApp({
    super.key,
    this.controller,
    this.permissionOnboarding = false,
    this.restoreOnStart,
    this.autoCheckUpdates,
    this.updateChecker,
    this.separateWindow = false,
    this.ensureWindowsGamepadDriver,
  });
  final DeskController? controller;
  final bool? restoreOnStart, autoCheckUpdates;
  final UpdateChecker? updateChecker;
  final Future<String> Function()? ensureWindowsGamepadDriver;

  /// Offer the first-launch permission guide. Off by default so embedding
  /// and widget tests never see a system-dependent dialog.
  final bool permissionOnboarding, separateWindow;
  @override
  State<DeskApp> createState() => _DeskAppState();
}

class _DeskAppState extends State<DeskApp> with WidgetsBindingObserver {
  late final d = widget.controller ?? DeskController();
  final tray = TrayBridge();
  late final updater = widget.updateChecker ?? UpdateChecker();
  late final MacUpdate? macUpdate = updater.platform.startsWith('macos_')
      ? MacUpdate()
      : null;
  DesktopRelease? available;
  (String, String)? availableSource;
  Future<UpdateResult>? checking;
  (String, String)? checkingSource;
  bool updateDialogOpen = false, showCheckResult = false;

  Future<void> checkUpdates({bool silent = false}) async {
    final server = d.config.server, ca = d.config.ca;
    final source = (server, ca);
    final pending = macUpdate?.pending;
    if (!silent && pending != null) {
      await openUpdate(pending);
      return;
    }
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
    if (result.status != UpdateStatus.unavailable) {
      setState(() {
        available = release;
        availableSource = source;
      });
    }
    if (release == null) {
      if (showCheckResult) {
        final current = result.status == UpdateStatus.current;
        message(
          ctx,
          current ? '已是最新版本' : '暂时无法检查更新，请稍后再试。',
          kind: current ? NoticeKind.success : NoticeKind.warning,
        );
      }
      return;
    }
    if (showCheckResult) await openUpdate(release);
  }

  Future<void> openUpdate(DesktopRelease release) async {
    final ctx = nav.currentState?.overlay?.context;
    if (ctx == null || !ctx.mounted || exiting || updateDialogOpen) return;
    updateDialogOpen = true;
    try {
      await showDialog<void>(
        context: ctx,
        builder: (dialog) => UpdateDialog(
          release: release,
          currentVersion: updater.currentVersion,
          mac: release.supportsMacInstallation ? macUpdate : null,
          sessions: d,
          hasSession: () => [d, ...d.toolSessions, ...d.viewerWorkspaces].any(
            (session) =>
                session.sid != null ||
                session.invite != null ||
                session.connecting,
          ),
          openLink: (uri) => action(dialog, () => tray.openLink(uri)),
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
  final viewerNav = GlobalKey<NavigatorState>();
  late final StreamSubscription<DeskNotice> notes;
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

  static const windows = MethodChannel('dev.remotedesktop/session-window');
  String? childSession, failedWindow;
  int? childViewId;
  bool _windowDirty = false, _windowSyncing = false, _focusRequested = false;
  Timer? _viewDeadline, _openRetry;
  bool _retriedOpen = false;
  (int, int)? _lastFit, _decodedSize;
  String? _decodedSid;

  String? get outboundSid =>
      d.isSessionHost || d.sessionCapability != null ? null : d.sid;

  FlutterView? get childView => WidgetsBinding.instance.platformDispatcher.views
      .where((v) => v.viewId == childViewId)
      .firstOrNull;

  (int, int)? _dimensions(Object? w, Object? h) {
    if (w is int && h is int && w > 0 && h > 0) return (w, h);
    return null;
  }

  (int, int)? _pictureSize(String id) {
    if (!d.ready || outboundSid != id) return null;
    if (_decodedSid == id &&
        d.nativeVideoActive != false &&
        _decodedSize != null) {
      return _decodedSize;
    }
    final preview = d.preview.value;
    for (final source in [d.stats['hud'], d.stats['video'], d.stats]) {
      if (source is Map) {
        final size = _dimensions(source['width'], source['height']);
        if (size != null) return size;
      }
    }
    return preview?.sid == id
        ? _dimensions(preview?.width, preview?.height)
        : null;
  }

  void _decoded(String id, int width, int height) {
    if (outboundSid != id || childSession != id) return;
    final size = _dimensions(width, height);
    if (_decodedSid == id && _decodedSize == size) return;
    _decodedSid = id;
    _decodedSize = size;
    scheduleWindow();
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    if (childViewId != null) _watchView(childSession!, childViewId!);
    if (childViewId != null || NativeDeviceToolWindows.views.value.isNotEmpty) {
      setState(() {});
    }
  }

  void _watchView(String id, int viewId) {
    if (childView != null) {
      _viewDeadline?.cancel();
      _viewDeadline = null;
      return;
    }
    // AppKit can return the new view ID before Flutter registers it. If
    // registration never arrives, keep the live stream usable in the workspace.
    _viewDeadline ??= Timer(const Duration(seconds: 3), () {
      _viewDeadline = null;
      if (!mounted || outboundSid != id || childViewId != viewId) return;
      if (childView == null) {
        _inlineFallback(id);
      } else {
        setState(() {});
      }
    });
  }

  Future<void> _closeWindow(String id) async {
    try {
      await windows
          .invokeMethod<void>('close', {'sid': id})
          .timeout(const Duration(seconds: 3));
    } on TimeoutException {
      // A lost native reply must not block opening the next session.
    } on MissingPluginException {
      // The workspace remains usable when the native window bridge is absent.
    } on PlatformException {
      // A disconnect or application teardown may already have closed this ID.
    }
  }

  void _inlineFallback(String id) {
    if (!mounted || childSession != id || outboundSid != id) return;
    SessionDiagnostics.local.add(SessionTrace.nativeFallback);
    setState(() {
      failedWindow = id;
      childViewId = null;
      backgroundSession = null;
    });
    _viewDeadline?.cancel();
    _viewDeadline = null;
    unawaited(_closeWindow(id));
    if (!_retriedOpen) {
      _retriedOpen = true;
      _openRetry = Timer(const Duration(milliseconds: 350), () {
        if (mounted &&
            outboundSid == id &&
            failedWindow == id &&
            backgroundSession != id) {
          scheduleWindow(focus: true);
        }
      });
    }
  }

  void scheduleWindow({bool focus = false}) {
    if (!widget.separateWindow || !mounted) return;
    _windowDirty = true;
    _focusRequested |= focus;
    if (_windowSyncing) return;
    _windowSyncing = true;
    // A hidden/minimized Flutter workspace can have frames disabled. Opening
    // its native viewer window must itself be able to wake up rendering.
    scheduleMicrotask(() async {
      try {
        while (mounted && _windowDirty) {
          _windowDirty = false;
          final raise = _focusRequested;
          _focusRequested = false;
          await _syncWindow(raise);
        }
      } finally {
        _windowSyncing = false;
      }
    });
  }

  Future<void> _syncWindow(bool focus) async {
    final id = outboundSid, prior = childSession;
    final changed = id != prior;
    if (changed) {
      _openRetry?.cancel();
      _retriedOpen = false;
      _viewDeadline?.cancel();
      _viewDeadline = null;
      setState(() {
        childSession = id;
        childViewId = null;
        failedWindow = null;
        _lastFit = null;
        _decodedSize = null;
        _decodedSid = null;
      });
      if (prior != null) await _closeWindow(prior);
    }
    if (!mounted || id == null || outboundSid != id) return;
    final size = _pictureSize(id);
    if (!changed && !focus) {
      final old = _lastFit;
      if (childViewId != null &&
          size != null &&
          (old == null || old.$1 * size.$2 != size.$1 * old.$2)) {
        _lastFit = size;
        try {
          await windows
              .invokeMethod<void>('fit', {
                'sid': id,
                'width': size.$1,
                'height': size.$2,
              })
              .timeout(const Duration(seconds: 3));
        } on TimeoutException {
          // A resize reply must not hold up the next open or disconnect.
        } on PlatformException {
          // Failure to resize does not invalidate a working canvas.
        } on MissingPluginException {
          // Older runners still display the live picture at their current size.
        }
      }
      return;
    }
    final trace = SessionDiagnostics.local;
    final started = trace.elapsedMs();
    trace.add(SessionTrace.nativeOpen, attempt: d.sessionAttempt);
    try {
      final view = await windows
          .invokeMethod<int>('open', {
            'sid': id,
            'title':
                '${d.viewingMobile ? '观看共享画面' : '远程控制'} · ${d.visitorName}',
            if (size != null) 'width': size.$1,
            if (size != null) 'height': size.$2,
          })
          .timeout(const Duration(seconds: 3));
      if (!mounted || outboundSid != id) return;
      if (view == null || view <= 0) {
        trace.add(SessionTrace.nativeOpenFailed, reason: 'no_view');
        _inlineFallback(id);
        return;
      }
      if (childViewId != view) {
        _viewDeadline?.cancel();
        _viewDeadline = null;
      }
      setState(() {
        childViewId = view;
        failedWindow = null;
        _lastFit = size;
      });
      trace.add(SessionTrace.nativeOpened, elapsed: trace.elapsedMs() - started);
      _watchView(id, view);
    } on PlatformException {
      trace.add(SessionTrace.nativeOpenFailed, reason: 'platform_error');
      _inlineFallback(id);
    } on MissingPluginException {
      trace.add(SessionTrace.nativeOpenFailed, reason: 'missing_plugin');
      _inlineFallback(id);
    } on TimeoutException {
      trace.add(SessionTrace.nativeOpenFailed, reason: 'timeout');
      _inlineFallback(id);
    }
  }

  void showCanvas() {
    if (widget.separateWindow && outboundSid != null) {
      _openRetry?.cancel();
      if (failedWindow == outboundSid) setState(() => backgroundSession = null);
      scheduleWindow(focus: true);
    } else {
      setState(() => backgroundSession = null);
    }
  }

  Future<void> accountMenu(BuildContext ctx) async {
    if (!d.signedIn) {
      await showAccountLogin(ctx, d);
      return;
    }
    final who = d.identity;
    final choice = await showDialog<String>(
      context: ctx,
      builder: (dialog) => AlertDialog(
        key: const Key('account-profile-dialog'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        titlePadding: const EdgeInsets.fromLTRB(22, 22, 18, 8),
        contentPadding: const EdgeInsets.fromLTRB(22, 8, 22, 12),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
        title: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: const Color(0xffc23e2e).withValues(alpha: .09),
                borderRadius: BorderRadius.circular(14),
              ),
              alignment: Alignment.center,
              child: const Icon(Icons.person_outline_rounded, color: primary),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('筝序账号', style: TextStyle(fontSize: 17)),
                  const SizedBox(height: 3),
                  Text(
                    d.config.email.isEmpty ? '已登录' : d.config.email,
                    style: const TextStyle(fontSize: 12, color: muted),
                  ),
                ],
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Divider(height: 18),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.devices_other_rounded, color: muted),
              title: const Text('本机信息'),
              subtitle: Text(d.config.name.isEmpty ? '这台设备' : d.config.name),
              trailing: const Icon(Icons.chevron_right_rounded, color: muted),
              onTap: () => Navigator.pop(dialog, 'identity'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('完成'),
          ),
          FilledButton.tonalIcon(
            key: const Key('account-logout'),
            onPressed: () => Navigator.pop(dialog, 'logout'),
            icon: const Icon(Icons.logout_rounded, size: 17),
            label: const Text('退出登录'),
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
    if (widget.restoreOnStart ?? (widget.controller == null)) {
      d.prepareAccountRestore();
    }
    if (widget.separateWindow) {
      WidgetsBinding.instance.addObserver(this);
      NativeDeviceToolWindows.start();
      windows.setMethodCallHandler((call) async {
        if (call.method == 'closeRequested' &&
            call.arguments == d.sid &&
            d.sid != null &&
            !d.isSessionHost) {
          SessionDiagnostics.local.add(
            SessionTrace.nativeCloseRequested, attempt: d.sessionAttempt,
          );
          await d.disconnect();
        }
      });
      d.addListener(scheduleWindow);
      d.preview.addListener(scheduleWindow);
      scheduleWindow();
    }
    lifecycle = AppLifecycleListener(
      onResume: bootGuest,
      onExitRequested: () async {
        exiting = true;
        await d.disconnectIdentity();
        return AppExitResponse.exit;
      },
    );
    notes = d.notices.stream.listen((notice) {
      final detached =
          notice.sessionId != null && notice.sessionId == childSession;
      final overlay =
          (detached ? viewerNav.currentState?.overlay : null) ??
          nav.currentState?.overlay;
      if (overlay != null) showDeskNotice(overlay, notice);
    });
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
      final ensureDriver = widget.ensureWindowsGamepadDriver;
      if (ensureDriver != null) unawaited(ensureDriver());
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
    final pending = [d, ...d.toolSessions].where((node) => node.invite != null);
    final participant =
        pending.where((node) => node.invite?['sid'] == offered).firstOrNull ??
        pending.firstOrNull;
    final invite = participant?.invite;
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
      if (context == null || !identical(participant?.invite, invite)) return;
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
        builder: (_) => PairDialog(participant!, device, invite: invite),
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
    if (widget.separateWindow) {
      WidgetsBinding.instance.removeObserver(this);
      NativeDeviceToolWindows.stop();
      _viewDeadline?.cancel();
      _openRetry?.cancel();
      d.removeListener(scheduleWindow);
      d.preview.removeListener(scheduleWindow);
      windows.setMethodCallHandler(null);
      final id = childSession;
      if (id != null && failedWindow == null) {
        unawaited(_closeWindow(id));
      }
    }
    macUpdate?.dispose();
    lifecycle.dispose();
    notes.cancel();
    d.removeListener(prompt);
    d.removeListener(syncTray);
    tray.dispose();
    if (widget.controller == null) d.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final view = childSession == outboundSid ? childView : null;
    return ValueListenableBuilder<Map<int, (int, WidgetBuilder)>>(
      valueListenable: NativeDeviceToolWindows.views,
      child: workspace(),
      builder: (_, tools, workspace) {
        final extra = <Widget>[
          for (final flutterView
              in WidgetsBinding.instance.platformDispatcher.views)
            if (tools[flutterView.viewId] case final entry?)
              View(
                key: ValueKey(flutterView.viewId),
                view: flutterView,
                child: MaterialApp(
                  theme: deskTheme(),
                  debugShowCheckedModeBanner: false,
                  home: Scaffold(body: Builder(builder: entry.$2)),
                ),
              ),
          if (view != null)
            View(
              key: ValueKey(view.viewId),
              view: view,
              child: MaterialApp(
                navigatorKey: viewerNav,
                theme: deskTheme(),
                debugShowCheckedModeBanner: false,
                home: Scaffold(
                  body: SafeArea(
                    child: ListenableBuilder(
                      listenable: d,
                      builder: (ctx, _) => SessionPage(
                        d,
                        key: ValueKey(childSession),
                        onWorkspace: () {
                          unawaited(
                            windows.invokeMethod<void>('workspace', {
                              'sid': childSession,
                            }),
                          );
                        },
                        detached: true,
                        onDecodedSize: _decoded,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ];
        return ViewAnchor(
          view: ViewCollection(views: extra),
          child: workspace!,
        );
      },
    );
  }

  Widget workspace() => MaterialApp(
    title: '筝序 · Kiteclef',
    theme: deskTheme(),
    builder: (_, child) => DesktopPolicyScope(d: d, child: child!),
    debugShowCheckedModeBanner: false,
    navigatorKey: nav,
    home: ListenableBuilder(
      listenable: d,
      builder: (context, _) {
        final outbound =
            d.sessionCapability == null &&
            !d.isSessionHost &&
            (d.connecting || d.sid != null);
        if (outbound &&
            (!widget.separateWindow ||
                failedWindow != null ||
                (d.viewingMobile && d.sid == null)) &&
            (d.sid == null || backgroundSession != d.sid)) {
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
        final tools = WorkspaceToolbar(onSettings: settings);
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
                    onLocal: () => showIdentity(context, d),
                    onAll: () => allDevices(context),
                    onAssist: assist,
                    onAccount: account,
                    onIncoming: incoming,
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        if (available != null &&
                            availableSource == (d.config.server, d.config.ca))
                          Align(
                            alignment: Alignment.centerRight,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              child: UpdateBadge(
                                release: available!,
                                mac: macUpdate,
                                open: openUpdate,
                              ),
                            ),
                          ),
                        if (d.viewerWorkspaces.any((s) => s.sid != null))
                          SizedBox(
                            height: 48,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                for (final session in d.viewerWorkspaces)
                                  if (session.sid != null)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                      ),
                                      child: Row(
                                        children: [
                                          TextButton.icon(
                                            icon: const Icon(
                                              Icons.desktop_windows,
                                              size: 16,
                                            ),
                                            label: Text(session.visitorName),
                                            onPressed: () => unawaited(
                                              openViewerWorkspace(
                                                context,
                                                session,
                                              ),
                                            ),
                                          ),
                                          if (Platform.isWindows)
                                            TextButton(
                                              onPressed: () => unawaited(
                                                openViewerWorkspace(
                                                  context,
                                                  session,
                                                  inApp: true,
                                                ),
                                              ),
                                              child: const Text('在应用内打开'),
                                            ),
                                        ],
                                      ),
                                    ),
                              ],
                            ),
                          ),
                        if (d.toolSessions.any(
                          (s) => s.peer != null && (s.connecting || s.ready),
                        ))
                          SizedBox(
                            height: 54,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                for (final session in d.toolSessions.where(
                                  (s) =>
                                      s.peer != null &&
                                      (s.connecting || s.ready),
                                ))
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    child: Row(
                                      children: [
                                        TextButton.icon(
                                          icon: const Icon(
                                            Icons.devices,
                                            size: 16,
                                          ),
                                          label: Text(
                                            '${capabilityLabels[session.sessionCapability]} · ${session.visitorName} · ${!session.ready
                                                ? '连接中'
                                                : session.isSessionHost
                                                ? '正在访问本机'
                                                : '打开工具'}',
                                          ),
                                          onPressed: () {
                                            final cap =
                                                    session.sessionCapability,
                                                peer = session.peer;
                                            if (cap != null && peer != null) {
                                              openDedicatedTool(
                                                context,
                                                session,
                                                peer,
                                                cap,
                                              );
                                            }
                                          },
                                        ),
                                        IconButton(
                                          tooltip:
                                              session.sessionCapability ==
                                                  'seamless'
                                              ? '结束与此设备的屏幕共享'
                                              : '断开工具连接',
                                          onPressed:
                                              session.sid == null &&
                                                  !session.connecting
                                              ? null
                                              : () => action(
                                                  context,
                                                  session.sessionCapability ==
                                                          'seamless'
                                                      ? () => d.stopSharingWith(
                                                          session.peer!,
                                                        )
                                                      : session.disconnect,
                                                ),
                                          icon: const Icon(
                                            Icons.link_off,
                                            size: 17,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        if (outbound &&
                            (tab != _WorkspacePage.devices ||
                                selected?['device_id'] != d.peer))
                          Material(
                            color: selectedSurface,
                            child: ListTile(
                              dense: true,
                              leading: const Icon(Icons.cast_connected_rounded),
                              title: Text(
                                d.viewingMobile
                                    ? '正在观看 ${d.visitorName} 的共享画面'
                                    : '正在控制 ${d.visitorName}',
                              ),
                              trailing: TextButton(
                                onPressed: showCanvas,
                                child: Text(
                                  d.viewingMobile ? '显示观看窗口' : '显示远控窗口',
                                ),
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
