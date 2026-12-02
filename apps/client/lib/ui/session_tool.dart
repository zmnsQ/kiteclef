import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';

/// Modal tools stay bound to the peer whose canvas opened the dialog.
Future<void> showSessionTool(
  BuildContext context,
  DeskController d,
  String title,
  WidgetBuilder builder,
) async {
  final sid = d.sid;
  if (sid == null || !d.ready) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      child: SizedBox(
        width: 900,
        height: 640,
        child: Column(
          children: [
            Row(
              children: [
                const SizedBox(width: 20),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: d,
                builder: (_, _) {
                  if (d.sid != sid || !d.ready) {
                    return const Center(child: Text('本次连接已结束'));
                  }
                  return builder(ctx);
                },
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
