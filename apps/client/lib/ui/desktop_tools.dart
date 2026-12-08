import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'login.dart';
import 'devices.dart' show showPair, platformIcon;
import 'device_access.dart';
import 'session_tool.dart';
import 'terminal.dart';
import 'seamless.dart';
import 'windows_seamless_picker.dart';

String extensionFor(String tool) =>
    tool == 'terminal' ? 'rd.term.v1' : 'rd.seamless.v1';
String nameFor(String tool) => tool == 'terminal' ? '远程终端' : '融合桌面';

Future<void> openDesktopTool(
  BuildContext context,
  DeskController d,
  String tool,
) async {
  final sid = d.sid, peer = d.peer, name = nameFor(tool);
  if (!d.ready || sid == null) return;
  if (!d.scopes.contains(tool)) {
    final device = d.devices
        .where((x) => x['device_id'] == peer && x['presence'] == 'online')
        .firstOrNull;
    final canRequest = !d.isSessionHost && device != null;
    if ((tool == 'seamless' || tool == 'terminal') && canRequest) {
      await showPair(context, d, device, forTool: tool);
      return;
    }
    final nav = Navigator.of(context, rootNavigator: true);
    final again = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('申请$name权限'),
        content: Text(
          canRequest
              ? '此连接未获授权。重新连接后，对方可以批准本次申请。'
              : '本次授权未包含此项。使用远程协助时，请对方选择此权限并生成新的协助码。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('返回'),
          ),
          if (canRequest)
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('断开并重新申请'),
            ),
        ],
      ),
    );
    if (again == true && canRequest && d.sid == sid) {
      await d.disconnect();
      if (nav.mounted) {
        await showPair(nav.context, d, device, forTool: tool);
      }
    }
    return;
  }
  if (!d.sessionExtensions.contains(extensionFor(tool))) {
    message(context, '对方节点未提供$name', kind: NoticeKind.warning);
    return;
  }
  if (Platform.isWindows && tool == 'seamless' && !d.isSessionHost) {
    if (peer != null &&
        !await WindowsSeamlessPicker.open(d, peer: peer, title: name) &&
        context.mounted &&
        d.sid == sid) {
      message(context, '无法打开独立融合桌面窗口。', kind: NoticeKind.warning);
    }
    return;
  }
  await showSessionTool(context, d, name, (_) => desktopToolBody(d, sid, tool));
}

Widget desktopToolBody(DeskController d, String sid, String tool) {
  Future<Obj> rpc(String m, [Obj args = const {}]) async {
    if (d.sid != sid ||
        !d.ready ||
        !d.scopes.contains(tool) ||
        !d.sessionExtensions.contains(extensionFor(tool))) {
      throw const RpcFailure('FORBIDDEN', '本次访问已结束');
    }
    return d.active(m, args);
  }

  if (!d.scopes.contains(tool)) return const Center(child: Text('本次权限已关闭'));
  if (tool == 'terminal') {
    if (d.isSessionHost) {
      return Center(
        child: Text(
          '${d.terminalStatus['mode'] == 'demo' ? '回显演示' : '远程终端'} · ${d.terminalStatus['attached'] ?? 0} 个标签已连接',
        ),
      );
    }
    return TerminalConsole(
      key: ValueKey(sid),
      sid: sid,
      rpc: rpc,
      events: d.toolEvents.stream,
    );
  }
  return SeamlessWorkspace(
    key: ValueKey(sid),
    sid: sid,
    host: d.isSessionHost,
    mayRemember: d.isSessionHost && d.sessionCapability == 'seamless',
    editBackgroundAccess:
        d.isSessionHost && d.sessionCapability == 'seamless' && d.peer != null
        ? (ctx) => showDeviceAccess(ctx, d, d.peer!, d.visitorName)
        : null,
    mayControl: d.scopes.contains('input') && d.inputDegradedReason == null,
    events: d.toolEvents.stream,
    rpc: rpc,
    requestPermission: (kind) async {
      await d.config.permissions(request: kind);
    },
  );
}

class ToolDevices extends StatelessWidget {
  const ToolDevices(this.d, this.tool, {super.key});
  final DeskController d;
  final String tool;
  @override
  Widget build(BuildContext context) {
    final peers = d.devices
        .where(
          (e) =>
              e['device_id'] != d.identity?['device_id'] &&
              e['revoked'] != true &&
              e['presence'] == 'online',
        )
        .toList();
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        PageTitle(
          nameFor(tool),
          subtitle: tool == 'terminal'
              ? '选择设备，申请本次远程终端访问。'
              : '选择设备，请对方共享应用和窗口。',
        ),
        const SizedBox(height: 18),
        if (d.hasInbound && d.ready && d.scopes.contains(tool))
          ProductCard(
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(d.visitorName),
              subtitle: const Text('当前来访'),
              trailing: OutlinedButton(
                onPressed: () => openDesktopTool(context, d, tool),
                child: Text(tool == 'seamless' ? '选择窗口' : '查看状态'),
              ),
            ),
          ),
        if (d.recoveringAccount)
          ProductCard(Text(d.accountStatus))
        else if (!d.signedIn)
          ProductCard(
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('连接账号设备'),
              trailing: TextButton(
                onPressed: () => showAccountLogin(context, d),
                child: const Text('登录账号'),
              ),
            ),
          )
        else if (peers.isEmpty)
          const ProductCard(Text('暂无其他在线设备。')),
        for (final e in peers)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: ProductCard(
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: platformIcon(e['platform']),
                title: Text(toolTitle(e['display_name'], '远端设备')),
                trailing: OutlinedButton(
                  onPressed: d.sid == null
                      ? () => showPair(context, d, e, forTool: tool)
                      : null,
                  child: const Text('申请连接'),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
