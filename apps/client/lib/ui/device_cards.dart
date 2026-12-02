part of 'devices.dart';

class _LocalCard extends StatefulWidget {
  const _LocalCard(this.d, this.device, {required this.onDetails});
  final DeskController d;
  final Obj device;
  final VoidCallback onDetails;
  @override
  State<_LocalCard> createState() => _LocalCardState();
}

class _LocalCardState extends State<_LocalCard> {
  bool copying = false;
  Future<void> copy() async {
    setState(() => copying = true);
    try {
      await AssistanceState.of(widget.d).copy();
      if (mounted) message(context, '8 位协助码已复制');
    } catch (e) {
      if (mounted) message(context, connectionMessage(e));
    } finally {
      if (mounted) setState(() => copying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.d;
    final os = widget.device['platform'] as String?;
    return Surface(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _DeviceMark(os, large: false),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '本机',
                      style: TextStyle(
                        fontSize: 11,
                        color: muted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      widget.device['display_name'] as String? ?? '这台设备',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.4,
                      ),
                    ),
                  ],
                ),
              ),
              ChipLabel(osName(os), color: muted),
              IconButton(
                tooltip: '本机详情',
                onPressed: widget.onDetails,
                icon: const Icon(Icons.chevron_right_rounded, size: 17),
              ),
            ],
          ),
          if (!d.signedIn)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Icon(
                    Icons.circle,
                    size: 7,
                    color: d.signalingOnline ? onlineDot : muted,
                  ),
                  Text(
                    d.guestStarting
                        ? '正在连接协助服务…'
                        : d.guestReconnecting
                        ? '协助服务正在重连…'
                        : d.authenticated
                        ? '访客在线 · 每次访问都需你允许'
                        : '协助服务未连接',
                    style: const TextStyle(color: muted, fontSize: 12),
                  ),
                  if (!d.authenticated &&
                      !d.guestStarting &&
                      d.config.bidirectional)
                    TextButton(
                      key: const Key('guest-retry'),
                      onPressed: () => d.startGuest(force: true),
                      child: const Text('重试'),
                    ),
                  if (!d.authenticated && !d.guestStarting)
                    TextButton(
                      key: const Key('guest-settings'),
                      onPressed: () => showConnectionSettings(context, d),
                      child: const Text('连接设置'),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 14),
          const Divider(height: 1, color: line),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (ctx, b) {
              final access = Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Transform.scale(
                    scale: .79,
                    alignment: Alignment.centerLeft,
                    child: Switch(
                      key: const Key('home-incoming'),
                      value: d.allowIncoming,
                      onChanged: !d.authenticated || d.changingIncoming
                          ? null
                          : (v) => action(context, () async {
                              await selectRole(context, d, v);
                            }),
                    ),
                  ),
                  const Text(
                    '允许本机被访问',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                ],
              );
              final share = TextButton.icon(
                key: const Key('home-copy-code'),
                onPressed: !d.allowIncoming || !d.signalingOnline || copying
                    ? null
                    : copy,
                icon: const Icon(Icons.content_copy_rounded, size: 14),
                label: const Text('复制协助码'),
              );
              if (b.maxWidth < 330) {
                return Wrap(
                  spacing: 12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [access, share],
                );
              }
              return Row(
                children: [
                  Expanded(child: access),
                  share,
                ],
              );
            },
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(18, 14, 14, 8),
    );
  }
}

class _RemoteCard extends StatefulWidget {
  const _RemoteCard(this.d, this.device, {required this.onDetails});
  final DeskController d;
  final Obj device;
  final VoidCallback onDetails;
  @override
  State<_RemoteCard> createState() => _RemoteCardState();
}

class _RemoteCardState extends State<_RemoteCard> {
  bool hover = false;
  @override
  Widget build(BuildContext context) {
    final item = widget.device, d = widget.d;
    final os = item['platform'] as String?,
        online = item['presence'] == 'online';
    final wake = d.wakeJobs[item['device_id']];
    return MouseRegion(
      onEnter: (_) => setState(() => hover = true),
      onExit: (_) => setState(() => hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        decoration: cardDecoration(hover: hover),
        child: Material(
          color: Colors.transparent,
          clipBehavior: Clip.antiAlias,
          borderRadius: BorderRadius.circular(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: widget.onDetails,
                child: Stack(
                  children: [
                    SizedBox(
                      height: 117,
                      width: double.infinity,
                      child: Image.asset(
                        'assets/studio/cover_${switch (os) {
                          'windows' => 'windows',
                          'linux' || 'android' => 'linux',
                          _ => 'macos',
                        }}.png',
                        fit: BoxFit.cover,
                        excludeFromSemantics: true,
                        errorBuilder: (_, _, _) => ColoredBox(
                          color: selectedSurface,
                          child: Center(
                            child: Icon(
                              platformIcon(os),
                              color: primary,
                              size: 29,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 10,
                      left: 11,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: panel.withValues(alpha: .94),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.circle,
                                size: 6,
                                color: online ? onlineDot : faint,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                online ? '在线' : '离线',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 9, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: widget.onDetails,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item['display_name'] as String? ?? '设备',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -.3,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Row(
                              children: [
                                Icon(platformIcon(os), size: 13, color: muted),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    wake == null
                                        ? osName(os)
                                        : '${osName(os)} · ${wakeLabel(wake)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: muted,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: '更多操作',
                      icon: const Icon(Icons.more_horiz_rounded, size: 18),
                      onSelected: (choice) {
                        if (choice == 'details') {
                          widget.onDetails();
                        } else {
                          action(context, () => d.wake(item['device_id']));
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'details', child: Text('设备详情')),
                        PopupMenuItem(value: 'wake', child: Text('远程开机')),
                      ],
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 8, 9),
                child: Row(
                  children: [
                    Flexible(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: online ? selectedSurface : panel2,
                          foregroundColor: online ? primary : muted,
                          minimumSize: const Size(48, 31),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: online
                            ? () => showPair(context, d, item)
                            : () => action(
                                context,
                                () => d.wake(item['device_id']),
                              ),
                        icon: Icon(
                          online
                              ? Icons.open_in_new_rounded
                              : Icons.power_settings_new_rounded,
                          size: 14,
                        ),
                        label: Text(
                          online ? '远程控制' : '远程开机',
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (online)
                      IconButton(
                        tooltip: '传文件',
                        onPressed: () =>
                            showPair(context, d, item, forFile: true),
                        icon: const Icon(
                          Icons.drive_folder_upload_outlined,
                          size: 17,
                        ),
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
