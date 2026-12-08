import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart' show userActionError;
import '../state/desk_controller.dart';
import 'avinput.dart';
import 'design.dart';
import 'desktop_tools.dart';
import 'gaming.dart';
import 'peripherals.dart';
import 'ports.dart';
import 'session_tool.dart';
import 'session.dart';
import 'transfers.dart';
import 'windows_seamless_picker.dart';
import 'windows_usb_tool_window.dart';
import 'windows_viewer_window.dart';

/// Native tool content is registered by Flutter view ID, not by the main
/// window's selected device or remote-desktop session.
class NativeDeviceToolWindows {
  static const _channel = MethodChannel('dev.remotedesktop/tool-window');
  static final views = ValueNotifier<Map<int, (int, WidgetBuilder)>>({});
  static final _onClosed = <int, VoidCallback>{};
  static final _viewDeadlines = <int, Timer>{};
  static bool _active = false;
  static int _lifecycle = 0;

  static void start() {
    _active = true;
    _lifecycle++;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'closed' && call.arguments is int) {
        final view = call.arguments as int;
        _viewDeadlines.remove(view)?.cancel();
        final callback = _onClosed.remove(view);
        views.value = {...views.value}..remove(view);
        callback?.call();
      }
    });
  }

  static void stop() {
    _active = false;
    _lifecycle++;
    _channel.setMethodCallHandler(null);
    _onClosed.clear();
    for (final deadline in _viewDeadlines.values) {
      deadline.cancel();
    }
    _viewDeadlines.clear();
    views.value = {};
  }

  static Future<bool> open({
    required String peer,
    required String tool,
    required int attempt,
    required String title,
    required Widget Function(BuildContext, VoidCallback) build,
    VoidCallback? onClosed,
    VoidCallback? onUnavailable,
  }) async {
    if (!_active ||
        (!capabilityScopes.containsKey(tool) &&
            tool != 'remote-desktop-view')) {
      return false;
    }
    final lifecycle = _lifecycle;
    final key = jsonEncode([peer, tool]);
    final int? view;
    try {
      view = await _channel.invokeMethod<int>('open', {
        'key': key,
        'title': title,
      });
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
    if (view == null || view == 0) return false;
    Future<void> close() =>
        _channel.invokeMethod<void>('close', {'key': key, 'view_id': view});
    if (!_active || lifecycle != _lifecycle) {
      await close();
      return true;
    }
    final prior = views.value[view];
    if (prior == null || attempt > prior.$1) {
      if (onClosed == null) {
        _onClosed.remove(view);
      } else {
        _onClosed[view] = onClosed;
      }
      views.value = {
        ...views.value,
        view: (attempt, (context) => build(context, () => unawaited(close()))),
      };
      _viewDeadlines.remove(view)?.cancel();
      if (onUnavailable != null) {
        _viewDeadlines[view] = Timer(const Duration(seconds: 3), () {
          _viewDeadlines.remove(view);
          if (!_active ||
              views.value[view]?.$1 != attempt ||
              WidgetsBinding.instance.platformDispatcher.views.any(
                (candidate) => candidate.viewId == view,
              )) {
            return;
          }
          _onClosed.remove(view);
          views.value = {...views.value}..remove(view);
          onUnavailable();
          unawaited(close().catchError((Object _) {}));
        });
      }
    }
    return true;
  }
}

/// Display a secondary viewer by its own attempt and session. On platforms
/// without the native multi-view bridge this is an in-app workspace, not an
/// OS window. Leaving an in-app view does not close its signed session.
Future<void> openViewerWorkspace(
  BuildContext context,
  DeskController d, {
  bool inApp = false,
}) async {
  final sid = d.sid, peer = d.peer, attempt = d.sessionAttempt;
  if (sid == null || peer == null || d.isSessionHost) return;
  bool current() => d.sid == sid && d.sessionAttempt == attempt;
  final title = '远程会话 · ${d.visitorName}';
  Future<void> inline() async {
    if (!context.mounted || !current()) return;
    await showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        insetPadding: const EdgeInsets.all(12),
        child: ListenableBuilder(
          listenable: d,
          builder: (context, _) => current()
              ? SizedBox.expand(
                  child: SessionPage(
                    d,
                    key: ValueKey(sid),
                    onWorkspace: () => Navigator.pop(context),
                  ),
                )
              : SizedBox(
                  width: 300,
                  child: ListTile(
                    title: const Text('远程会话已结束'),
                    trailing: TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('返回'),
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  if (inApp) {
    await WindowsViewerWindow.hide(d);
    await inline();
    return;
  }
  if (await WindowsViewerWindow.open(d, title, () => unawaited(inline()))) {
    return;
  }
  if (await NativeDeviceToolWindows.open(
    // A replacement session must never inherit delayed close callbacks from
    // another attempt, even when it controls the same remote machine.
    peer: sid,
    tool: 'remote-desktop-view',
    attempt: attempt,
    title: title,
    build: (context, close) => ListenableBuilder(
      listenable: d,
      builder: (context, _) => current()
          ? SessionPage(d, key: ValueKey(sid), detached: true)
          : Center(
              child: TextButton(onPressed: close, child: const Text('返回工作区')),
            ),
    ),
    onClosed: () {
      if (current()) unawaited(d.disconnect().catchError((Object _) {}));
    },
    onUnavailable: () => unawaited(inline()),
  )) {
    return;
  }
  await inline();
}

/// Only display operations for the session that belongs to the selected peer.
Future<void> openDeviceSessionTool(
  BuildContext context,
  DeskController d,
  String peer,
  String tool,
) async {
  if (!d.ready || d.sid == null || d.peer != peer) return;
  switch (tool) {
    case 'terminal' || 'seamless':
      return openDesktopTool(context, d, tool);
    case 'files':
      if (!d.canReceive('file') && !d.canSend('file')) {
        message(context, '对方未批准文件访问', kind: NoticeKind.warning);
        return;
      }
      return showFileBrowser(context, d);
    case 'ports':
      if (!d.sessionExtensions.contains('ports')) {
        message(context, '对方未开放端口映射', kind: NoticeKind.warning);
        return;
      }
      return showSessionTool(
        context,
        d,
        '端口映射 · ${d.visitorName}',
        (_) => PortsPage(d),
      );
    case 'usb':
      return showSessionTool(
        context,
        d,
        '外设与 USB/IP · ${d.visitorName}',
        (_) => PeripheralsPage(d),
      );
    case 'avinput':
      return showSessionTool(
        context,
        d,
        '麦克风与手柄 · ${d.visitorName}',
        (_) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            MicControls(d),
            const SizedBox(height: 12),
            GamepadControls(d),
          ],
        ),
      );
    case 'gaming':
      return showSessionTool(
        context,
        d,
        '游戏键位工作室 · ${d.visitorName}',
        (_) => GamingPage(d),
      );
  }
}

/// A device tool stays bound to the original session attempt even before the
/// signaling server returns a sid. Reconnecting can never reuse this workspace.
Future<void> openDedicatedTool(
  BuildContext context,
  DeskController d,
  String peer,
  String tool, {
  Future<String?>? connectionError,
}) async {
  final attempt = d.sessionAttempt;
  final name = d.visitorName;
  final extension = tool == 'seamless' || tool == 'terminal'
      ? extensionFor(tool)
      : tool;
  bool current() =>
      d.sessionAttempt == attempt &&
      d.sessionCapability == tool &&
      d.peer == peer;
  if (!current()) return;
  Future<void> closeDedicatedSession() async {
    if (!current()) return;
    try {
      // The captured controller belongs to this peer and capability. It also
      // closes a late connect response if the window closed before its SID.
      await d.disconnect();
    } catch (e) {
      if (current()) {
        d.alert(userActionError(e), kind: NoticeKind.error);
      }
    }
  }

  Widget content(
    BuildContext ctx,
    VoidCallback close, {
    required bool native,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      // The platform title bar already names the tool and owns window close.
      // Only a meaningful session action belongs in the independent workspace.
      if (!native || tool == 'seamless')
        Padding(
          padding: native
              ? const EdgeInsets.symmetric(horizontal: 12, vertical: 3)
              : EdgeInsets.zero,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (!native)
                Expanded(
                  child: Text(
                    '${capabilityLabels[tool]} · $name',
                    style: Theme.of(ctx).textTheme.titleLarge,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (tool == 'seamless')
                TextButton.icon(
                  icon: const Icon(Icons.stop_screen_share_outlined),
                  label: const Text('结束融合桌面'),
                  onPressed: () async {
                    if (!current()) return;
                    await action(ctx, () async {
                      await d.disconnect();
                      if (ctx.mounted) close();
                    });
                  },
                ),
              if (!native)
                IconButton(
                  tooltip: '返回设备',
                  onPressed: close,
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
        ),
      if (!native) const SizedBox(height: 12),
      Expanded(
        child: FutureBuilder<String?>(
          future: connectionError,
          builder: (_, outcome) {
            if (outcome.data case final String message) {
              return Center(child: Text(message));
            }
            return ListenableBuilder(
              listenable: d,
              builder: (_, _) {
                if (!current()) {
                  return Center(
                    child: Text(
                      d.toolEndMessage(attempt, peer, tool) ?? '本次工具连接已结束',
                    ),
                  );
                }
                if (!d.ready || d.sid == null) {
                  return Center(
                    child: Text('正在连接$name的${capabilityLabels[tool]}…'),
                  );
                }
                final sid = d.sid!;
                if (!d.sessionExtensions.contains(extension)) {
                  return const Center(child: Text('对方节点不支持此工具'));
                }
                return switch (tool) {
                  'files' when d.canSend('file') || d.canReceive('file') =>
                    sessionFileBrowser(d, sid),
                  'ports' when d.scopes.contains('ports') => PortsPage(d),
                  'usb' when d.scopes.contains('usb') => PeripheralsPage(d),
                  'terminal' || 'seamless' when d.scopes.contains(tool) =>
                    desktopToolBody(d, sid, tool),
                  _ => const Center(child: Text('本次访问未获授权')),
                };
              },
            );
          },
        ),
      ),
    ],
  );

  Future<void> nativeUnavailable() async {
    if (!current()) return;
    d.alert('无法打开独立工具窗口。请回到设备页重试。', kind: NoticeKind.warning);
    await closeDedicatedSession();
  }

  if (tool == 'seamless' && Platform.isWindows) {
    final opened = await WindowsSeamlessPicker.open(
      d,
      peer: peer,
      title: '${capabilityLabels[tool]} · $name',
    );
    if (!opened) await nativeUnavailable();
    return;
  }
  if (tool == 'usb' &&
      Platform.isWindows &&
      await WindowsUsbToolWindow.open(
        peer: peer,
        title: '${capabilityLabels[tool]} · $name',
        controller: d,
        current: current,
        onClose: closeDedicatedSession,
      )) {
    return;
  }
  final nativeExpected = NativeDeviceToolWindows._active;
  if (await NativeDeviceToolWindows.open(
    peer: peer,
    tool: tool,
    attempt: attempt,
    title: '${capabilityLabels[tool]} · $name',
    build: (ctx, close) => SizedBox.expand(
      key: const Key('native-device-tool-content'),
      child: content(ctx, close, native: true),
    ),
    onClosed: () => unawaited(closeDedicatedSession()),
    onUnavailable: () => unawaited(nativeUnavailable()),
  )) {
    return;
  }
  if (nativeExpected) {
    // Do not block the workspace with a modal if the supported native
    // platform failed to create its window. Release only this tool attempt.
    await nativeUnavailable();
    return;
  }
  if (!context.mounted || !current()) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.all(18),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1060, maxHeight: 680),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: content(ctx, () => Navigator.pop(ctx), native: false),
        ),
      ),
    ),
  );
  if (tool == 'usb') await closeDedicatedSession();
}
