import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'flat_art.dart';

/// A null callback keeps an unavailable action visible but disabled.
class DeviceStageAction {
  const DeviceStageAction(
    this.label,
    this.icon,
    this.onPressed, {
    this.key,
    this.destructive = false,
  });
  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final Key? key;
  final bool destructive;
}

class DeviceStageNotice {
  const DeviceStageNotice({
    required this.title,
    required this.message,
    this.icon = Icons.cast_connected_rounded,
    this.actionLabel,
    this.onAction,
  });
  final String title, message;
  final IconData icon;
  final String? actionLabel;
  final VoidCallback? onAction;
}

/// Selected device workspace. All operations belong to the caller's selection.
class DeviceStage extends StatelessWidget {
  const DeviceStage({
    super.key,
    required this.name,
    required this.platform,
    required this.online,
    required this.heroLabel,
    required this.primaryLabel,
    required this.heroIcon,
    this.onPrimary,
    required this.tools,
    required this.dock,
    this.moreActions = const [],
    this.deviceActions = const [],
    this.notice,
    this.below,
    this.coverAsset,
  });

  final String name, platform, heroLabel, primaryLabel;
  final bool online;
  final IconData heroIcon;
  final VoidCallback? onPrimary;
  final List<DeviceStageAction> tools, dock, moreActions, deviceActions;
  final DeviceStageNotice? notice;
  final Widget? below;
  final String? coverAsset;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, bounds) {
              final narrow = bounds.maxWidth < 465;
              final maxTools = bounds.maxWidth < 340
                  ? 0
                  : narrow
                  ? 1
                  : 4;
              final shown = tools.take(maxTools);
              final extra = tools.skip(maxTools).toList();
              return DecoratedBox(
                decoration: const BoxDecoration(
                  color: panel,
                  border: Border(bottom: BorderSide(color: line)),
                ),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    narrow ? 15 : 32,
                    8,
                    narrow ? 10 : 16,
                    8,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            DeviceStatusPill(online: online),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Tooltip(
                                message: name,
                                child: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    color: ink,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                            if (deviceActions.isNotEmpty)
                              _ActionsMenu(
                                tooltip: '设备选项',
                                icon: Icons.more_vert,
                                actions: deviceActions,
                              ),
                          ],
                        ),
                      ),
                      if (tools.isNotEmpty)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: bg,
                            border: Border.all(color: line),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (final action in shown)
                                  IconButton(
                                    key: action.key,
                                    onPressed: action.onPressed,
                                    tooltip: action.label,
                                    style: IconButton.styleFrom(
                                      fixedSize: const Size(40, 36),
                                      minimumSize: const Size(36, 36),
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    padding: EdgeInsets.zero,
                                    icon: Icon(action.icon, size: 19),
                                  ),
                                if (extra.isNotEmpty)
                                  _ActionsMenu(
                                    tooltip: '其他工具',
                                    icon: Icons.menu_rounded,
                                    actions: extra,
                                  ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, bounds) {
                final inset = bounds.maxWidth < 450
                    ? 14.0
                    : bounds.maxWidth < 640
                    ? 24.0
                    : 40.0;
                return ListView(
                  key: const PageStorageKey('selected-device-stage'),
                  padding: EdgeInsets.fromLTRB(
                    inset,
                    bounds.maxWidth < 450 ? 18 : 30,
                    inset,
                    28,
                  ),
                  children: [
                    Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1080),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (notice != null) ...[
                              _Notice(notice!),
                              const SizedBox(height: 15),
                            ],
                            Container(
                              clipBehavior: Clip.antiAlias,
                              decoration: BoxDecoration(
                                color: panel,
                                border: Border.all(color: line),
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _hero(),
                                  if (dock.isNotEmpty || moreActions.isNotEmpty)
                                    _DeviceDock(dock, moreActions),
                                ],
                              ),
                            ),
                            if (below != null) ...[
                              const SizedBox(height: 22),
                              below!,
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _hero() => LayoutBuilder(
    builder: (context, box) {
      final height = (box.maxWidth / 2.48).clamp(180.0, 360.0).toDouble();
      return SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            DeviceCoverSurface(platform: platform, asset: coverAsset),
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: height < 210 ? 58 : 70,
                    height: height < 210 ? 58 : 70,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: panel,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: hairline),
                      boxShadow: floatShadow,
                    ),
                    child: Icon(
                      heroIcon,
                      size: height < 210 ? 28 : 34,
                      color: primary,
                    ),
                  ),
                  if (heroLabel.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Text(
                        heroLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: ink,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -.1,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 15),
                  FilledButton(
                    key: const Key('device-stage-primary'),
                    onPressed: onPrimary,
                    style: FilledButton.styleFrom(
                      backgroundColor: primary,
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: panel,
                      disabledForegroundColor: faint,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(132, 38),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 8,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      textStyle: Theme.of(context).textTheme.labelLarge
                          ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    child: Text(primaryLabel),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    },
  );
}

/// Flat platform cover painted in vectors. A caller-supplied [asset] still
/// wins, e.g. a user-picked wallpaper.
class DeviceCoverSurface extends StatelessWidget {
  const DeviceCoverSurface({super.key, required this.platform, this.asset});
  final String? platform, asset;
  @override
  Widget build(BuildContext context) {
    final cover = FlatCover(platform: platform);
    final name = asset;
    return ExcludeSemantics(
      child: name == null
          ? cover
          : Image.asset(
              name,
              fit: BoxFit.cover,
              alignment: const Alignment(.1, -.05),
              errorBuilder: (_, _, _) => cover,
            ),
    );
  }
}

class DeviceStatusPill extends StatelessWidget {
  const DeviceStatusPill({super.key, required this.online});
  final bool online;
  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: online ? successSurface : panel,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(
        color: online ? const Color(0xffabefc6) : line,
        width: .8,
      ),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: online ? onlineDot : const Color(0xff98a2b3),
          ),
          child: const SizedBox.square(dimension: 6),
        ),
        const SizedBox(width: 5),
        Text(
          online ? '在线' : '离线',
          style: TextStyle(
            color: online ? success : muted,
            height: 1.3,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

class _Notice extends StatelessWidget {
  const _Notice(this.data);
  final DeviceStageNotice data;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final heading = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(data.icon, size: 19, color: primary),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              data.title,
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                color: ink,
                fontSize: 14,
              ),
            ),
          ),
        ],
      );
      final detail = Text(
        data.message,
        style: const TextStyle(
          fontSize: 12.5,
          color: muted,
          fontWeight: FontWeight.w500,
        ),
      );
      final action = data.actionLabel == null ? null : _NoticeButton(data);
      final compact = bounds.maxWidth < 540;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
        constraints: const BoxConstraints(minHeight: 54),
        decoration: BoxDecoration(
          color: panel,
          border: Border.all(color: line),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Expanded(
              child: compact
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        heading,
                        if (data.message.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          detail,
                        ],
                      ],
                    )
                  : Row(
                      children: [
                        Flexible(flex: 2, child: heading),
                        if (data.message.isNotEmpty) ...[
                          const SizedBox(width: 13),
                          const SizedBox(
                            width: 1,
                            height: 15,
                            child: ColoredBox(color: line),
                          ),
                          const SizedBox(width: 13),
                          Flexible(flex: 3, child: detail),
                        ],
                      ],
                    ),
            ),
            if (action != null) ...[const SizedBox(width: 8), action],
          ],
        ),
      );
    },
  );
}

class _NoticeButton extends StatelessWidget {
  const _NoticeButton(this.data);
  final DeviceStageNotice data;
  @override
  Widget build(BuildContext context) => TextButton(
    key: const Key('device-stage-notice-action'),
    onPressed: data.onAction,
    style: TextButton.styleFrom(
      backgroundColor: selectedSurface,
      foregroundColor: primaryInk,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: const Size(48, 30),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      textStyle: Theme.of(context).textTheme.labelLarge
          ?.copyWith(fontSize: 12, fontWeight: FontWeight.w600),
    ),
    child: Text(data.actionLabel!),
  );
}

class _DeviceDock extends StatelessWidget {
  const _DeviceDock(this.items, this.extra);
  final List<DeviceStageAction> items, extra;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final slots = bounds.maxWidth < 315
          ? 2
          : bounds.maxWidth < 460
          ? 3
          : 4;
      final shown = items.take(slots).toList();
      final more = [...items.skip(slots), ...extra];
      return Material(
        color: panel,
        shape: const Border(top: BorderSide(color: line)),
        child: Row(
          children: [
            for (final (index, action) in shown.indexed) ...[
              if (index > 0) const _DockDivider(),
              Expanded(
                child: Tooltip(
                  message: action.label,
                  child: InkWell(
                    key: action.key,
                    onTap: action.onPressed,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 54),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 3,
                          vertical: 5,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              action.icon,
                              size: 17,
                              color: action.onPressed == null
                                  ? const Color(0xff98a2b3)
                                  : primary,
                            ),
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                action.label,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: action.onPressed == null ? faint : ink,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
            if (more.isNotEmpty) ...[
              if (shown.isNotEmpty) const _DockDivider() else const Spacer(),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: _ActionsMenu(
                  tooltip: '更多设备功能',
                  icon: Icons.grid_view_rounded,
                  actions: more,
                ),
              ),
            ],
          ],
        ),
      );
    },
  );
}

class _DockDivider extends StatelessWidget {
  const _DockDivider();
  @override
  Widget build(BuildContext context) =>
      const SizedBox(width: 1, height: 22, child: ColoredBox(color: line));
}

class _ActionsMenu extends StatelessWidget {
  const _ActionsMenu({
    required this.tooltip,
    required this.icon,
    required this.actions,
  });
  final String tooltip;
  final IconData icon;
  final List<DeviceStageAction> actions;
  @override
  Widget build(BuildContext context) => PopupMenuButton<DeviceStageAction>(
    tooltip: tooltip,
    icon: Icon(icon, size: 18),
    position: PopupMenuPosition.under,
    constraints: const BoxConstraints(minWidth: 145, maxWidth: 245),
    padding: EdgeInsets.zero,
    iconSize: 18,
    style: IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: const Size(32, 34),
      maximumSize: const Size(36, 38),
      padding: EdgeInsets.zero,
    ),
    itemBuilder: (_) => [
      for (final action in actions)
        PopupMenuItem<DeviceStageAction>(
          key: action.key,
          value: action,
          enabled: action.onPressed != null,
          height: 36,
          child: Row(
            children: [
              Icon(
                action.icon,
                size: 17,
                color: action.destructive && action.onPressed != null
                    ? danger
                    : null,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  action.label,
                  style: TextStyle(
                    fontSize: 13,
                    color: action.destructive && action.onPressed != null
                        ? danger
                        : null,
                  ),
                ),
              ),
            ],
          ),
        ),
    ],
    onSelected: (action) => action.onPressed?.call(),
  );
}
