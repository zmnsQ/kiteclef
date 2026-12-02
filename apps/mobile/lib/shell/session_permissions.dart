import 'package:material_ui/material_ui.dart';

import '../session/rtc_session.dart';
import 'account.dart';

class SessionPermissionSheet extends StatefulWidget {
  const SessionPermissionSheet(this.room, {super.key});
  final RtcSession room;

  @override
  State<SessionPermissionSheet> createState() => _PermissionSheetState();
}

class _PermissionSheetState extends State<SessionPermissionSheet> {
  bool saving = false;
  String? error;

  Future<void> _change(String group, bool enabled) async {
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final room = widget.room;
      await room.setHostPermissions(
        input: group == 'input' ? enabled : null,
        clipboard: group == 'clipboard' ? enabled : null,
        file: group == 'file' ? enabled : null,
      );
    } catch (e) {
      if (mounted) setState(() => error = friendly(e));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final room = widget.room;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        child: ListenableBuilder(
          listenable: room,
          builder: (context, _) {
            final groups = [
              ('input', '键鼠与手柄', Icons.gamepad_outlined),
              ('clipboard', '剪贴板', Icons.content_paste_rounded),
              ('file', '文件传输', Icons.folder_open_rounded),
            ];
            bool belongs(String scope, String group) =>
                scope == group || scope.startsWith('$group.');
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('共享权限', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(
                  room.ended
                      ? '共享已结束'
                      : room.livePermissions
                      ? room.peerName
                      : '对端需要重新连接才能应用权限变更。关闭权限会立即结束本次共享。',
                ),
                for (final (group, title, icon) in groups)
                  if (room.approvedScopes.any((s) => belongs(s, group)))
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      secondary: Icon(icon),
                      title: Text(title),
                      value: room.grants.any((s) => belongs(s, group)),
                      onChanged: room.ended || saving
                          ? null
                          : (enabled) => _change(group, enabled),
                    ),
                if (!room.ended &&
                    !groups.any(
                      (g) => room.approvedScopes.any((s) => belongs(s, g.$1)),
                    ))
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text('本次共享仅允许观看或收听。'),
                  ),
                if (error != null)
                  Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
