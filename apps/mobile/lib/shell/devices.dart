import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../core/protocol/mobile_client.dart';
import 'account.dart';
import 'android_glass.dart';
import 'design.dart';

bool isDesktopTarget(Object? platform) =>
    const {'windows', 'macos', 'linux'}.contains(platform);
bool _mobileTarget(Object? platform) =>
    const {'android', 'ios'}.contains(platform);

Widget _deviceMark(Object? platform) {
  if (platform == 'windows') {
    return SizedBox.square(
      dimension: 17,
      child: Center(
        child: SizedBox.square(
          dimension: 15,
          child: Wrap(
            spacing: 1,
            runSpacing: 1,
            children: List.filled(
              4,
              const SizedBox.square(
                dimension: 7,
                child: ColoredBox(color: muted),
              ),
            ),
          ),
        ),
      ),
    );
  }
  return Icon(
    switch (platform) {
      'macos' => Icons.apple,
      'android' => Icons.android,
      'ios' => Icons.smartphone_outlined,
      _ => Icons.devices_outlined,
    },
    size: 17,
    color: muted,
  );
}

class DevicesPage extends StatefulWidget {
  const DevicesPage({
    super.key,
    required this.account,
    required this.assist,
    required this.openTerminal,
  });
  final Account account;
  final VoidCallback assist;
  final Future<void> Function(Json) openTerminal;
  @override
  State<DevicesPage> createState() => _DevicesState();
}

class _DevicesState extends State<DevicesPage> {
  bool onlyOnline = false;
  String? busy;
  Future<void> act(Json d, {bool terminal = false, String? share}) async {
    if (busy != null) return;
    setState(() => busy = d['device_id']);
    try {
      if (terminal) {
        await widget.openTerminal(d);
      } else if (share == 'files') {
        await widget.account.inviteFiles(d);
      } else if (share == 'clipboard') {
        await widget.account.inviteClipboard(d);
      } else if (d['presence'] == 'online') {
        await widget.account.invite(d);
      } else {
        await widget.account.wakeDevice(d['device_id']);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(friendly(e))));
      }
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  Widget _compactDevice(Json d, bool available) {
    final platform = d['platform'];
    final online = d['presence'] == 'online';
    final desktop = isDesktopTarget(platform);
    final mobile = _mobileTarget(platform);
    final primary = available && (desktop || mobile && online);
    final more = available && online && (desktop || mobile);
    final id = d['device_id'];
    final List<Widget> actions = [
      if (primary)
        TextButton(
          key: ValueKey('android-device-primary-$id'),
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 8),
          ),
          onPressed: busy != null ? null : () => act(d),
          child: Text(
            busy == id
                ? '处理中'
                : !online
                ? '唤醒设备'
                : mobile
                ? '观看屏幕'
                : '远程控制',
          ),
        ),
      if (more)
        PopupMenuButton<String>(
          tooltip: '更多操作',
          constraints: const BoxConstraints(minWidth: 150),
          enabled: busy == null,
          onSelected: (value) => value == 'terminal'
              ? act(d, terminal: true)
              : act(d, share: value),
          itemBuilder: (_) => [
            if (desktop)
              const PopupMenuItem(value: 'terminal', child: Text('终端')),
            const PopupMenuItem(value: 'files', child: Text('请求文件传输')),
            const PopupMenuItem(value: 'clipboard', child: Text('请求共享剪贴板')),
          ],
        ),
    ];
    final info = Row(
      children: [
        _deviceMark(platform),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                d['display_name'],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '${platformName(platform)}  ·  ${online ? '在线' : '离线'}',
                style: const TextStyle(fontSize: 12, color: glassMuted),
              ),
            ],
          ),
        ),
      ],
    );
    return LayoutBuilder(
      key: ValueKey('android-device-row-$id'),
      builder: (context, constraints) {
        final stacked =
            actions.isNotEmpty &&
            (constraints.maxWidth < 300 ||
                MediaQuery.textScalerOf(context).scale(14) > 18);
        return ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 60),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
            child: stacked
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      info,
                      Wrap(alignment: WrapAlignment.end, children: actions),
                    ],
                  )
                : Row(
                    children: [
                      Expanded(child: info),
                      ...actions,
                    ],
                  ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.account,
        all = a.devices
            .where(
              (d) =>
                  d['revoked'] == false && d['account_id'] == a.api?.accountId,
            )
            .toList(),
        remote = all.where((d) => d['device_id'] != a.identity?.id).toList();
    final available = a.online && (a.session == null || a.session!.ended);
    final online = remote.where((d) => d['presence'] == 'online').length;
    final rows =
        remote.where((d) => !onlyOnline || d['presence'] == 'online').toList()
          ..sort((a, b) => '${b['presence']}'.compareTo('${a['presence']}'));
    return RefreshIndicator(
      onRefresh: () async {
        await a.reconnect();
        await a.refresh();
      },
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: androidGlassEnabled
            ? const EdgeInsets.fromLTRB(16, 0, 16, 16)
            : const EdgeInsets.fromLTRB(20, 4, 20, 24),
        children: [
          Panel(
            padding: androidGlassEnabled
                ? const EdgeInsets.symmetric(vertical: 4)
                : const EdgeInsets.all(18),
            Row(
              children: [
                BrandArtwork(
                  'nav_devices',
                  size: androidGlassEnabled ? 30 : 48,
                ),
                SizedBox(width: androidGlassEnabled ? 8 : 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        a.name,
                        style: TextStyle(
                          fontSize: androidGlassEnabled ? 15 : 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '本机  ·  ${Uri.tryParse(a.server)?.host ?? ''}',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                StatusPill(a.online ? '已上线' : '离线', online: a.online),
              ],
            ),
          ),
          section('我的设备', detail: '$online 台在线'),
          if (androidGlassEnabled)
            Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: 184,
                child: AndroidGlassTabs(
                  key: const Key('android-device-filter'),
                  labels: ['全部  ${remote.length}', '在线'],
                  selected: onlyOnline ? 1 : 0,
                  onSelected: (i) => setState(() => onlyOnline = i == 1),
                ),
              ),
            )
          else
            Row(
              children: [
                ChoiceChip(
                  label: Text('全部  ${remote.length}'),
                  selected: !onlyOnline,
                  showCheckmark: false,
                  onSelected: (_) => setState(() => onlyOnline = false),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text('在线'),
                  selected: onlyOnline,
                  showCheckmark: false,
                  onSelected: (_) => setState(() => onlyOnline = true),
                ),
              ],
            ),
          SizedBox(height: androidGlassEnabled ? 3 : 12),
          if (rows.isEmpty)
            DeviceCover(
              art: 'empty',
              height: 185,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      remote.isEmpty ? '连接第一台远程设备' : '暂无在线设备',
                      style: const TextStyle(
                        color: ink,
                        fontSize: 21,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      remote.isEmpty ? '在电脑上登录同一账号，或使用协助码。' : '打开远端客户端后，下拉刷新。',
                      style: const TextStyle(color: muted, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
          for (final d in rows)
            if (androidGlassEnabled) ...[
              _compactDevice(d, available),
              const Divider(height: 1),
            ] else
              Padding(
                padding: EdgeInsets.only(bottom: androidGlassEnabled ? 6 : 14),
                child: Panel(
                  padding: const EdgeInsets.all(8),
                  Column(
                    children: [
                      DeviceCover(
                        platform: d['platform'],
                        height: 130,
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              StatusPill(
                                d['presence'] == 'online' ? '在线' : '离线',
                                online: d['presence'] == 'online',
                              ),
                              Text(
                                d['display_name'],
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: -.4,
                                  color: ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 9, 4, 2),
                        child: SizedBox(
                          width: androidGlassEnabled ? double.infinity : null,
                          child: Wrap(
                            alignment: androidGlassEnabled
                                ? WrapAlignment.start
                                : WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 8,
                            runSpacing: androidGlassEnabled ? 6 : 2,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _deviceMark(d['platform']),
                                  const SizedBox(width: 6),
                                  Text(
                                    platformName(d['platform']),
                                    style: const TextStyle(
                                      color: muted,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                              if (available &&
                                  d['presence'] == 'online' &&
                                  (isDesktopTarget(d['platform']) ||
                                      _mobileTarget(d['platform'])))
                                PopupMenuButton<String>(
                                  tooltip: '更多共享方式',
                                  enabled: busy == null,
                                  onSelected: (value) => act(d, share: value),
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(
                                      value: 'files',
                                      child: Text('请求文件传输'),
                                    ),
                                    PopupMenuItem(
                                      value: 'clipboard',
                                      child: Text('请求共享剪贴板'),
                                    ),
                                  ],
                                ),
                              if (available &&
                                  d['presence'] == 'online' &&
                                  isDesktopTarget(d['platform']))
                                TextButton.icon(
                                  onPressed: busy != null
                                      ? null
                                      : () => act(d, terminal: true),
                                  icon: const BrandArtwork(
                                    'nav_terminal',
                                    size: 20,
                                  ),
                                  label: const Text('终端'),
                                ),
                              if (available &&
                                  (isDesktopTarget(d['platform']) ||
                                      _mobileTarget(d['platform']) &&
                                          d['presence'] == 'online'))
                                FilledButton.icon(
                                  onPressed: busy != null ? null : () => act(d),
                                  icon: Icon(
                                    d['presence'] == 'online'
                                        ? Icons.arrow_outward_rounded
                                        : Icons.power_settings_new_rounded,
                                    size: 15,
                                  ),
                                  label: Text(
                                    busy == d['device_id']
                                        ? '处理中'
                                        : d['presence'] == 'online'
                                        ? (_mobileTarget(d['platform'])
                                              ? '观看屏幕'
                                              : '远程控制')
                                        : '唤醒设备',
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          if (a.wake != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                '唤醒状态 · ${const {'queued': '排队中', 'sent': '已发送', 'online': '已上线', 'failed': '失败', 'expired': '已过期'}[a.wake!['state']] ?? ''}',
              ),
            ),
          const SizedBox(height: 8),
          Panel(
            padding: EdgeInsets.symmetric(
              horizontal: androidGlassEnabled ? 0 : 10,
              vertical: 4,
            ),
            ListTile(
              contentPadding: androidGlassEnabled ? EdgeInsets.zero : null,
              leading: BrandArtwork(
                'nav_assist',
                size: androidGlassEnabled ? 26 : 42,
              ),
              title: const Text('协助其他账号'),
              subtitle: const Text('使用对方的 8 位协助码'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: widget.assist,
            ),
          ),
        ],
      ),
    );
  }
}

class AssistancePage extends StatefulWidget {
  const AssistancePage({super.key, required this.account});
  final Account account;
  @override
  State<AssistancePage> createState() => _AssistanceState();
}

class _AssistanceState extends State<AssistancePage> {
  final input = TextEditingController();
  bool busy = false;
  String err = '';
  Timer? clock;
  @override
  void initState() {
    super.initState();
    clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (widget.account.code != null) setState(() {});
    });
  }

  @override
  void dispose() {
    clock?.cancel();
    input.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() op) async {
    if (busy) return;
    setState(() {
      busy = true;
      err = '';
    });
    try {
      await op();
    } catch (e) {
      if (mounted) setState(() => err = friendly(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.account,
        c = a.code,
        until = c == null
            ? 0
            : DateTime.parse(
                c['expires_at'],
              ).difference(DateTime.now()).inSeconds,
        valid = until > 0,
        raw = valid ? c!['code'] as String : '';
    return ListView(
      padding: androidGlassEnabled
          ? const EdgeInsets.fromLTRB(16, 0, 16, 16)
          : const EdgeInsets.fromLTRB(20, 4, 20, 24),
      children: [
        if (androidGlassEnabled)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  valid
                      ? '${raw.substring(0, 4)}  ${raw.substring(4)}'
                      : '分享本机屏幕',
                  style: TextStyle(
                    color: ink,
                    fontSize: valid ? 21 : 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  valid
                      ? '有效期 ${until ~/ 60} 分 ${until % 60} 秒'
                      : '对方输入协助码后，你可以允许或拒绝。',
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
              ],
            ),
          )
        else
          DeviceCover(
            art: 'assist',
            height: 168,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Icon(Icons.key_outlined, color: muted, size: 20),
                  Text(
                    valid
                        ? '${raw.substring(0, 4)}  ${raw.substring(4)}'
                        : '分享本机屏幕',
                    style: const TextStyle(
                      color: ink,
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    valid
                        ? '有效期 ${until ~/ 60} 分 ${until % 60} 秒'
                        : '对方输入协助码后，你可以允许或拒绝。',
                    style: const TextStyle(color: muted, fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: busy || !a.online ? null : () => run(a.issue),
                icon: const Icon(Icons.key_rounded),
                label: Text(valid ? '更新协助码' : '生成协助码'),
              ),
            ),
            if (valid) ...[
              const SizedBox(width: 10),
              IconButton.filledTonal(
                tooltip: '复制协助码',
                onPressed: () => Clipboard.setData(ClipboardData(text: raw)),
                icon: const Icon(Icons.copy_rounded),
              ),
            ],
          ],
        ),
        section('连接伙伴设备'),
        Panel(
          padding: androidGlassEnabled
              ? EdgeInsets.zero
              : const EdgeInsets.all(18),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: input,
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(8),
                ],
                onChanged: (_) => setState(() {}),
                style: TextStyle(
                  fontSize: androidGlassEnabled ? 17 : 24,
                  letterSpacing: androidGlassEnabled ? 2 : 4,
                ),
                decoration: const InputDecoration(
                  labelText: '对方的 8 位协助码',
                  labelStyle: TextStyle(fontSize: 14, letterSpacing: 0),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: !busy && a.online && input.text.length == 8
                    ? () => run(() => a.redeem(input.text))
                    : null,
                icon: const Icon(Icons.arrow_outward_rounded),
                label: Text(busy ? '处理中…' : '发起协助'),
              ),
            ],
          ),
        ),
        if (err.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(err, style: const TextStyle(color: accentInk)),
          ),
      ],
    );
  }
}
