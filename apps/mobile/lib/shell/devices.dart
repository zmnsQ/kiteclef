import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../core/protocol/mobile_client.dart';
import 'account.dart';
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
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        children: [
          Panel(
            Row(
              children: [
                const BrandArtwork('nav_devices', size: 48),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        a.name,
                        style: const TextStyle(
                          fontSize: 17,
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
          const SizedBox(height: 12),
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
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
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
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 2,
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
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            ListTile(
              leading: const BrandArtwork('nav_assist', size: 42),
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
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
      children: [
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
                style: const TextStyle(fontSize: 24, letterSpacing: 4),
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
