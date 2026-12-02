import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';

/// Called only after the user explicitly changes incoming access.
Future<bool> selectRole(
  BuildContext context,
  DeskController d,
  bool allow,
) async {
  if (d.allowIncoming == allow) return true;
  if (d.busy || d.changingIncoming) return false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(allow ? '允许访问这台设备？' : '关闭远程访问？'),
      content: Text(
        allow
            ? d.signedIn
                  ? '同账号设备将按你的访问偏好连接。使用协助码的人每次都需要你允许。'
                  : '对方需要你的协助码，并且每次访问都需你允许。'
            : d.isSessionHost && d.ready
            ? '当前访问本机的会话将断开，新的请求将被拒绝。'
            : '关闭后，本机将停止接受新的远程访问请求。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(allow ? '允许访问' : '关闭访问'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted || d.busy || d.changingIncoming) {
    return false;
  }
  await d.setAllowIncoming(allow);
  return d.allowIncoming == allow;
}
