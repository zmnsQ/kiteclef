import 'package:material_ui/material_ui.dart';

import '../state/mac_update.dart';
import '../state/update_checker.dart';

class UpdateBadge extends StatelessWidget {
  const UpdateBadge({
    super.key,
    required this.release,
    required this.mac,
    required this.open,
  });
  final DesktopRelease release;
  final MacUpdate? mac;
  final Future<void> Function(DesktopRelease) open;

  Widget button() {
    final current = mac?.pending ?? release;
    final label = switch (mac?.phase) {
      MacUpdatePhase.ready => '更新已就绪 · ${current.version}',
      MacUpdatePhase.downloading => '正在下载 ${current.version}',
      _ => '可更新至 ${current.version}',
    };
    return TextButton.icon(
      onPressed: () => open(current),
      icon: const Icon(Icons.system_update_alt, size: 16),
      label: Text(label),
    );
  }

  @override
  Widget build(BuildContext context) => mac == null
      ? button()
      : ListenableBuilder(listenable: mac!, builder: (_, _) => button());
}

class UpdateDialog extends StatelessWidget {
  const UpdateDialog({
    super.key,
    required this.release,
    required this.currentVersion,
    required this.mac,
    required this.sessions,
    required this.hasSession,
    required this.openLink,
  });

  final DesktopRelease release;
  final String currentVersion;
  final MacUpdate? mac;
  final Listenable sessions;
  final bool Function() hasSession;
  final Future<void> Function(Uri) openLink;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([mac, sessions]),
    builder: (context, _) {
      final updater = mac;
      final phase = updater?.phase ?? MacUpdatePhase.idle;
      final progress = updater != null && updater.total > 0
          ? (updater.received / updater.total).clamp(0.0, 1.0)
          : null;
      final blocked = hasSession() && phase == MacUpdatePhase.ready;
      final link = release.download ?? release.page;
      return AlertDialog(
        title: Text(switch (phase) {
          MacUpdatePhase.downloading => '正在下载更新',
          MacUpdatePhase.ready => '更新已准备好',
          MacUpdatePhase.restarting => '正在重启筝序',
          _ => '发现新版本',
        }),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('$currentVersion → ${release.version}'),
              if (release.notes.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  release.notes,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              if (updater != null && phase == MacUpdatePhase.downloading) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(value: progress),
                const SizedBox(height: 6),
                Text(
                  progress == null
                      ? '已接收 ${(updater.received / 1048576).toStringAsFixed(1)} MB'
                      : '已下载 ${(progress * 100).floor()}%',
                ),
              ],
              if (blocked) const Text('请在当前远控会话结束后重启更新。'),
              if (updater?.error case final error?) Text(error),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(phase == MacUpdatePhase.downloading ? '后台下载' : '关闭'),
          ),
          if (updater != null && release.download != null)
            FilledButton(
              onPressed: switch (phase) {
                MacUpdatePhase.idle => () => updater.prepare(release),
                MacUpdatePhase.ready when !blocked => updater.install,
                _ => null,
              },
              child: Text(switch (phase) {
                MacUpdatePhase.ready => '重启并更新',
                MacUpdatePhase.downloading => '下载中',
                MacUpdatePhase.restarting => '正在重启',
                _ => '下载更新',
              }),
            )
          else ...[
            if (release.sums case final uri?)
              TextButton(
                onPressed: () => openLink(uri),
                child: const Text('SHA256SUMS.txt'),
              ),
            if (link != null)
              FilledButton(
                onPressed: () => openLink(link),
                child: Text(release.download != null ? '下载安装包' : '查看发布页'),
              ),
          ],
        ],
      );
    },
  );
}
