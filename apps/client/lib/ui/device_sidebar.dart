import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';
import '../rpc/node_rpc_client.dart';
import 'design.dart';
import 'devices.dart' show platformIcon, osName;

class WorkspaceToolbar extends StatelessWidget {
  const WorkspaceToolbar({super.key, required this.onSettings});
  final VoidCallback onSettings;
  @override
  Widget build(BuildContext context) => IconButton(
    key: const Key('nav-settings'),
    tooltip: '系统设置',
    icon: const Icon(Icons.tune_rounded, size: 18),
    onPressed: onSettings,
  );
}

class DeviceSidebar extends StatefulWidget {
  const DeviceSidebar({
    super.key,
    required this.d,
    required this.devices,
    required this.selectedId,
    required this.overview,
    required this.assisting,
    required this.onSelect,
    required this.onLocal,
    required this.onAll,
    required this.onAssist,
    required this.onAccount,
    required this.onIncoming,
  });
  final DeskController d;
  final List<Obj> devices;
  final String? selectedId;
  final bool overview, assisting;
  final ValueChanged<String> onSelect;
  final VoidCallback onLocal, onAll, onAssist, onAccount, onIncoming;
  @override
  State<DeviceSidebar> createState() => _SidebarState();
}

class _SidebarState extends State<DeviceSidebar> {
  bool expanded = true;
  @override
  Widget build(BuildContext context) {
    final d = widget.d, w = MediaQuery.sizeOf(context).width;
    final rail = w < 635;
    final width = rail
        ? 68.0
        : w < 890
        ? 180.0
        : 216.0;
    final id = d.identity?['device_id'];
    final peers = widget.devices.where((e) => e['device_id'] != id);
    final local = widget.devices.where((e) => e['device_id'] == id).firstOrNull;
    final localName = local?['display_name'] as String? ?? d.config.name;
    final localOs = local?['platform'] as String? ?? Platform.operatingSystem;
    Widget item(
      Key key,
      String text,
      Widget icon,
      VoidCallback tap, {
      bool selected = false,
      Widget? trailing,
    }) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Tooltip(
          message: text,
          child: Material(
            color: selected ? panel : Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(9),
              side: selected ? const BorderSide(color: line) : BorderSide.none,
            ),
            child: InkWell(
              key: key,
              onTap: tap,
              borderRadius: BorderRadius.circular(9),
              child: Container(
                height: 38,
                padding: EdgeInsets.symmetric(horizontal: rail ? 3 : 10),
                child: Row(
                  mainAxisAlignment: rail
                      ? MainAxisAlignment.center
                      : MainAxisAlignment.start,
                  children: [
                    IconTheme.merge(
                      data: IconThemeData(color: selected ? primary : muted),
                      child: icon,
                    ),
                    if (!rail) ...[
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: selected
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: selected ? ink : const Color(0xff344054),
                          ),
                        ),
                      ),
                      ?trailing,
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      width: width,
      decoration: const BoxDecoration(
        color: panel2,
        border: Border(right: BorderSide(color: line)),
      ),
      padding: EdgeInsets.fromLTRB(
        rail ? 6 : 12,
        Platform.isMacOS ? 42 : 18,
        rail ? 6 : 12,
        12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(rail ? 7 : 8, 4, 0, 17),
            child: Brand(compact: rail),
          ),
          item(
            const Key('toggle-my-devices'),
            '我的设备',
            const Icon(Icons.devices_rounded, size: 18),
            () => setState(() => expanded = !expanded),
            trailing: Icon(
              expanded ? Icons.expand_less : Icons.expand_more,
              size: 16,
              color: muted,
            ),
          ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                if (expanded)
                  for (final device in peers)
                    item(
                      ValueKey("sidebar-device-${device['device_id']}"),
                      device['display_name'] ?? '设备',
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Icon(platformIcon(device['platform']), size: 19),
                          Positioned(
                            right: -3,
                            bottom: 0,
                            child: Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: device['presence'] == 'online'
                                    ? onlineDot
                                    : faint,
                                border: Border.all(color: panel2, width: 1.5),
                              ),
                            ),
                          ),
                        ],
                      ),
                      () => widget.onSelect(device['device_id']),
                      selected: widget.selectedId == device['device_id'],
                      trailing: d.peer == device['device_id'] && d.sid != null
                          ? const ChipLabel('1', color: primary)
                          : null,
                    ),
              ],
            ),
          ),
          const Divider(height: 18),
          item(
            const Key('nav-all-devices'),
            '全部设备',
            const StudioGraphic(
              'devices',
              size: 22,
              fallback: Icons.grid_view_rounded,
            ),
            widget.onAll,
            selected: widget.overview && d.signedIn,
          ),
          item(
            const Key('open-assist'),
            '远程协助',
            const StudioGraphic(
              'assist',
              size: 22,
              fallback: Icons.support_agent,
            ),
            widget.onAssist,
            selected: widget.assisting,
          ),
          const Divider(height: 20),
          Tooltip(
            message:
                '本机信息 · ${localName.isEmpty ? osName(localOs) : localName}',
            child: InkWell(
              key: const Key('sidebar-local-device'),
              onTap: widget.onLocal,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: rail ? 0 : 7,
                  vertical: 5,
                ),
                child: Row(
                  mainAxisAlignment: rail
                      ? MainAxisAlignment.center
                      : MainAxisAlignment.start,
                  children: [
                    Icon(platformIcon(localOs), size: 18, color: muted),
                    if (!rail) ...[
                      const SizedBox(width: 9),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              localName.isEmpty ? '这台电脑' : localName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              '本机 · ${osName(localOs)}',
                              style: const TextStyle(
                                fontSize: 11,
                                color: muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (rail)
            IconButton(
              key: const Key('host-mode-toggle'),
              tooltip: d.allowIncoming ? '关闭本机被控' : '允许本机被控',
              onPressed: d.authenticated && !d.busy && !d.changingIncoming
                  ? widget.onIncoming
                  : null,
              icon: Icon(
                d.allowIncoming ? Icons.toggle_on : Icons.toggle_off,
                color: d.allowIncoming ? primary : muted,
              ),
            )
          else
            Row(
              children: [
                const SizedBox(width: 7),
                const Expanded(
                  child: Text(
                    '允许本机被控',
                    style: TextStyle(color: muted, fontSize: 12),
                  ),
                ),
                Transform.scale(
                  scale: .76,
                  child: Switch(
                    key: const Key('host-mode-toggle'),
                    value: d.allowIncoming,
                    onChanged: d.authenticated && !d.busy && !d.changingIncoming
                        ? (_) => widget.onIncoming()
                        : null,
                  ),
                ),
              ],
            ),
          Material(
            color: panel,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: line),
            ),
            child: item(
              Key(
                d.recoveringAccount
                    ? 'account-recovery'
                    : d.signedIn
                    ? 'account-menu'
                    : 'account-login',
              ),
              d.signedIn ? d.config.email.split('@').first : d.accountStatus,
              const Icon(
                Icons.account_circle_outlined,
                size: 21,
                color: primary,
              ),
              widget.onAccount,
              trailing: const Icon(
                Icons.chevron_right_rounded,
                size: 15,
                color: muted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
