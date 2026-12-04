part of 'devices.dart';

class _LocalDetails extends StatefulWidget {
  const _LocalDetails(this.d);
  final DeskController d;
  @override
  State<_LocalDetails> createState() => _LocalDetailsState();
}

class _LocalDetailsState extends State<_LocalDetails> {
  bool copying = false;
  Future<void> copy() async {
    setState(() => copying = true);
    try {
      await AssistanceState.of(widget.d).copy();
      if (mounted) message(context, '8 位协助码已复制', kind: NoticeKind.success);
    } catch (e) {
      if (mounted) {
        message(context, connectionMessage(e), kind: NoticeKind.error);
      }
    } finally {
      if (mounted) setState(() => copying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.d;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          IdentityCard(d, detail: true),
          if (!d.signedIn && !d.recoveringAccount)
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
          const SizedBox(height: 12),
          TextButton.icon(
            key: const Key('home-copy-code'),
            onPressed: !d.allowIncoming || !d.signalingOnline || copying
                ? null
                : copy,
            icon: const Icon(Icons.content_copy_rounded, size: 16),
            label: const Text('复制协助码'),
          ),
        ],
      ),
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
    final os = item['platform'] as String?;
    final online = item['presence'] == 'online';
    final wake = d.wakeJobs[item['device_id']];
    final name = item['display_name']?.toString() ?? '设备';
    final open = widget.onDetails;
    void wakeDevice() => action(context, () => d.wake(item['device_id']));
    final mobile = isMobileShareHost(os);
    final label = online
        ? shareActionLabel(os)
        : mobile
        ? '设备离线'
        : '远程开机';
    return MouseRegion(
      onEnter: (_) => setState(() => hover = true),
      onExit: (_) => setState(() => hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 130),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: hover ? const Color(0xffd0d5dd) : line),
          boxShadow: hover
              ? const [
                  BoxShadow(
                    color: Color(0x0d101828),
                    offset: Offset(0, 6),
                    blurRadius: 18,
                  ),
                ]
              : null,
        ),
        child: Material(
          color: panel,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 118,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    DeviceCoverSurface(platform: os),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          DeviceStatusPill(online: online),
                          const Spacer(),
                          Row(
                            children: [
                              Container(
                                width: 26,
                                height: 26,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: panel,
                                  borderRadius: BorderRadius.circular(7),
                                  border: Border.all(color: hairline),
                                ),
                                child: Icon(
                                  platformIcon(os),
                                  color: online ? primary : faint,
                                  size: 15,
                                ),
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -.2,
                                    color: ink,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            wake == null || mobile
                                ? osName(os)
                                : '${osName(os)} · ${wakeLabel(wake)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: muted,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: '打开$name的设备详情',
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: open,
                          mouseCursor: SystemMouseCursors.click,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 4, 4, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          style: TextButton.styleFrom(
                            foregroundColor: online ? primary : muted,
                            minimumSize: const Size(40, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            textStyle: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: online
                              ? () => showPair(context, d, item)
                              : mobile
                              ? null
                              : wakeDevice,
                          icon: Icon(
                            online
                                ? Icons.cast_rounded
                                : mobile
                                ? Icons.smartphone
                                : Icons.power_settings_new_rounded,
                            size: 15,
                          ),
                          label: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                    if (online && !mobile)
                      IconButton(
                        tooltip: '传文件',
                        onPressed: () =>
                            showPair(context, d, item, forFile: true),
                        constraints: const BoxConstraints.tightFor(
                          width: 32,
                          height: 32,
                        ),
                        padding: EdgeInsets.zero,
                        icon: const Icon(
                          Icons.drive_folder_upload_outlined,
                          size: 17,
                        ),
                      ),
                    PopupMenuButton<String>(
                      tooltip: '更多操作',
                      icon: const Icon(Icons.more_horiz_rounded, size: 18),
                      style: IconButton.styleFrom(
                        minimumSize: const Size(30, 32),
                        maximumSize: const Size(32, 32),
                        padding: EdgeInsets.zero,
                      ),
                      onSelected: (value) =>
                          value == 'details' ? open() : wakeDevice(),
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: 'details',
                          child: Text('设备详情'),
                        ),
                        if (!mobile)
                          const PopupMenuItem(
                            value: 'wake',
                            child: Text('远程开机'),
                          ),
                      ],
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
