import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';
import '../rpc/node_rpc_client.dart';
import 'design.dart';
import 'devices.dart' show platformIcon;

class WorkspaceToolbar extends StatelessWidget {
  const WorkspaceToolbar({
    super.key,
    required this.onAssist,
    required this.onAccount,
    required this.onSettings,
    required this.onIncoming,
    required this.incoming,
  });
  final VoidCallback onAssist, onAccount, onSettings;
  final VoidCallback? onIncoming;
  final bool incoming;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: panel,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: line),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final item in [
            ('远程协助', Icons.support_agent_rounded, onAssist),
            (
              incoming ? '本机已允许被控' : '本机已关闭被控',
              Icons.phonelink_lock_outlined,
              onIncoming,
            ),
            ('账号', Icons.account_circle_outlined, onAccount),
            ('系统设置', Icons.tune_rounded, onSettings),
          ])
            IconButton(
              key: item.$1 == '系统设置' ? const Key('nav-settings') : null,
              tooltip: item.$1,
              icon: Icon(item.$2, size: 18),
              onPressed: item.$3,
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    ),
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
              side: selected
                  ? const BorderSide(color: line)
                  : BorderSide.none,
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
                if (expanded && !d.signedIn)
                  item(
                    const Key('sidebar-local-device'),
                    d.config.name.isEmpty ? '这台电脑' : d.config.name,
                    const Icon(Icons.computer_rounded, size: 19),
                    widget.onLocal,
                    selected: widget.overview,
                  ),
                if (expanded)
                  for (final device in widget.devices)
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
              Key(d.signedIn ? 'account-menu' : 'account-login'),
              d.signedIn ? d.config.email.split('@').first : '登录账号',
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
