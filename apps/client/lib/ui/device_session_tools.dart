import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';
import 'avinput.dart';
import 'design.dart';
import 'desktop_tools.dart';
import 'gaming.dart';
import 'peripherals.dart';
import 'ports.dart';
import 'session_tool.dart';
import 'transfers.dart';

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
/// signaling server returns a sid. Reconnecting can never reuse this dialog.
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
  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.all(18),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1060, maxHeight: 680),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${capabilityLabels[tool]} · $name',
                      style: Theme.of(ctx).textTheme.titleLarge,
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
                          if (ctx.mounted) Navigator.pop(ctx);
                        });
                      },
                    ),
                  IconButton(
                    tooltip: '返回设备',
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 12),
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
                          return const Center(child: Text('本次工具连接已结束'));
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
                          'files'
                              when d.canSend('file') || d.canReceive('file') =>
                            sessionFileBrowser(d, sid),
                          'ports' when d.scopes.contains('ports') => PortsPage(
                            d,
                          ),
                          'terminal' || 'seamless'
                              when d.scopes.contains(tool) =>
                            desktopToolBody(d, sid, tool),
                          _ => const Center(child: Text('本次访问未获授权')),
                        };
                      },
                    );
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
