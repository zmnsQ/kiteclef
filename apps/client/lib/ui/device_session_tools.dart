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
        message(context, '对方未批准文件访问');
        return;
      }
      return showFileBrowser(context, d);
    case 'ports':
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
