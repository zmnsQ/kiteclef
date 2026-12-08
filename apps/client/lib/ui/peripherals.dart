import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'avinput.dart';
import 'design.dart';

String _usbDriverFailure(Object? reason) {
  if (reason is String && reason.startsWith('driver_cleanup_failed')) {
    return '系统未能完成 USB 释放，请检查设备是否仍被目标系统占用。';
  }
  return '系统驱动未能挂载 USB，请检查驱动和设备占用后重试。';
}

class PeripheralsPage extends StatefulWidget {
  const PeripheralsPage(this.d, {super.key});
  final DeskController d;
  @override
  State<PeripheralsPage> createState() => _PeripheralsPageState();
}

class _PeripheralsPageState extends State<PeripheralsPage> {
  DeskController get d => widget.d;
  Obj local = {}, status = {};
  String? session, error;
  int generation = 0;
  bool busy = false, reading = false;
  Timer? timer;
  bool get connected => d.ready && d.sessionExtensions.contains('usb');

  @override
  void initState() {
    super.initState();
    d.addListener(sync);
    sync(initial: true);
    timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (connected && !busy) unawaited(load());
    });
  }

  void sync({bool initial = false}) {
    final next = connected ? d.sid : null;
    if (!initial && session == next) return;
    setState(() {
      session = next;
      generation++;
      status = {};
      local = {};
      error = null;
      reading = false;
      busy = false;
    });
    unawaited(load(refresh: true));
  }

  Future<void> load({bool refresh = false}) async {
    if (reading || !mounted) return;
    final stamp = generation;
    reading = true;
    try {
      final data = session != null
          ? await d.active(refresh ? 'usb.refresh' : 'usb.status')
          : await d.call('usb.devices');
      if (!mounted || stamp != generation) return;
      setState(() {
        if (session != null) {
          status = data;
          local = Map<String, dynamic>.from(data['local'] as Map? ?? {});
        } else {
          local = data;
        }
        error = null;
      });
    } catch (e) {
      if (mounted && stamp == generation) {
        setState(() => error = userActionError(e));
      }
    } finally {
      if (stamp == generation) reading = false;
    }
  }

  Future<void> operate(String name, [Obj payload = const {}]) async {
    if (busy || session == null) return;
    final stamp = generation;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final reply = await d.active('usb.$name', payload);
      if (mounted && generation == stamp) {
        setState(() {
          status = reply;
        });
      }
    } catch (e) {
      if (mounted && generation == stamp) {
        setState(() {
          error = userActionError(e);
        });
      }
    } finally {
      if (mounted && generation == stamp) {
        setState(() {
          busy = false;
        });
      }
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    d.removeListener(sync);
    super.dispose();
  }

  Widget devices(bool here) {
    final displayedGeneration = generation;
    final rows = (here ? local['devices'] : status['remote']) as List? ?? [];
    final importing = (status['imports'] as List? ?? []).toSet();
    final shared = (status['offered'] as List? ?? []).toSet();
    final waiting = (status['waiting'] as List? ?? []).toSet();
    final requests = (status['requests'] as List? ?? []).toSet();
    final mounts = status['mounts'] as List? ?? [];
    return Surface(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(here ? Icons.usb : Icons.devices, color: primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  here ? '本机 USB · 供对端接入' : '对端 USB · 接入本机',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (rows.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 18, bottom: 10),
              child: Text(
                here
                    ? '未发现 USB 设备'
                    : connected
                    ? '对方尚未共享设备'
                    : '连接后可查看对方共享的设备',
                style: const TextStyle(color: muted),
              ),
            ),
          for (final row in rows.whereType<Map>())
            Builder(
              builder: (context) {
                final id = row['bus_id'] as String?;
                final offered = here && shared.contains(id),
                    incoming = here && requests.contains(id);
                final imported = !here && importing.contains(id),
                    pending = !here && waiting.contains(id);
                final mount = mounts
                    .whereType<Map>()
                    .where(
                      (m) =>
                          m['bus_id'] == id &&
                          m['direction'] == (here ? 'export' : 'import'),
                    )
                    .firstOrNull;
                final title = row['name'] as String? ?? 'USB 设备';
                final actionName = here
                    ? (offered ? 'unshare' : 'offer')
                    : imported || pending
                    ? 'unmount'
                    : 'mount';
                // This optional local-only driver report is not a peer claim.
                final bindings = local['export_binding'];
                final binding = here && id != null && bindings is Map
                    ? bindings[id]
                    : null;
                final enabled =
                    id != null &&
                    connected &&
                    !busy &&
                    (here
                        ? offered ||
                            (local['can_export'] == true &&
                                binding != 'unavailable')
                        : imported || pending || local['can_import'] == true);
                final route = here ? '本机 → 对端' : '对端 → 本机';
                final state = mount?['state'] == 'detaching'
                    ? '正在释放 · $route'
                    : mount?['state'] == 'attached'
                    ? '已挂载 · $route'
                    : mount?['state'] == 'negotiating'
                    ? '正在连接 · $route'
                    : offered
                    ? '已向对方共享'
                    : incoming
                    ? '对方请求使用'
                    : imported
                    ? '正在挂载'
                    : pending
                    ? '等待对方允许'
                    : here
                    ? switch (binding) {
                        'bound' => '本机已绑定',
                        'can_bind' => '可由筝序绑定',
                        'unavailable' => '本机驱动不可绑定',
                        _ => '本机设备',
                      }
                    : row['offer'] != null
                    ? '可以挂载'
                    : id == null
                    ? '仅供查看'
                    : '可申请访问';
                return Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      Text(
                        state,
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                      Wrap(
                        spacing: 6,
                        children: [
                          TextButton(
                            onPressed: enabled
                                ? () {
                                    if (generation != displayedGeneration) {
                                      return;
                                    }
                                    operate(actionName, {
                                      'bus_id': id,
                                      if (actionName == 'mount')
                                        'expected_offer': row['offer'],
                                    });
                                  }
                                : null,
                            child: Text(
                              here
                                  ? (offered
                                        ? '收回共享'
                                        : incoming
                                        ? '允许使用'
                                        : '共享给对方')
                                  : (imported
                                        ? '安全卸载'
                                        : pending
                                        ? '取消请求'
                                        : '挂载到本机'),
                            ),
                          ),
                          if (incoming)
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => operate('decline', {'bus_id': id}),
                              child: const Text('拒绝'),
                            ),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final system = local['system'];
    final export = local['can_export'] == true,
        import = local['can_import'] == true;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        PageTitle(
          '外设管理',
          trailing: IconButton(
            tooltip: '刷新外设',
            onPressed: reading ? null : () => load(refresh: true),
            icon: const Icon(Icons.refresh),
          ),
        ),
        const SizedBox(height: 16),
        if (local.isNotEmpty)
          Surface(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  system == 'macos' ? 'macOS USB 驱动' : 'USB/IP 驱动',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 5),
                Text(
                  system == 'macos' && !export && !import
                      ? '此 Mac 目前只支持查看设备。本机→对端缺少导出驱动；对端→本机缺少虚拟 USB 控制器。'
                      : '本机→对端导出${export ? "可用" : "未就绪"} · 对端→本机挂载${import ? "可用" : "未就绪"}',
                  style: const TextStyle(color: muted),
                ),
                if (system == 'windows' || system == 'linux')
                  TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('USB/IP 驱动设置'),
                        content: SelectableText(
                          system == 'windows'
                              ? '导出使用 usbipd-win，在本机准备并绑定要共享的设备。挂载需要兼容的 usbip-win2 虚拟控制器。\n\nhttps://learn.microsoft.com/windows/wsl/connect-usb\nhttps://github.com/vadimgrn/usbip-win2'
                              : '安装发行版的 usbip 工具。导出端启用 usbip-host 与 usbipd，并在本机绑定指定设备。挂载端启用 vhci-hcd。\n\nhttps://docs.kernel.org/usb/usbip_protocol.html',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: const Text('完成'),
                          ),
                        ],
                      ),
                    ),
                    child: const Text('查看驱动设置'),
                  ),
                if (connected)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('向本场对端展示设备目录'),
                    value: status['published'] == true,
                    onChanged: busy
                        ? null
                        : (v) => operate('publish', {'enabled': v}),
                  ),
              ],
            ),
          ),
        if (error != null || status['last_error'] != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              error ?? _usbDriverFailure(status['last_error']),
              style: const TextStyle(color: danger),
            ),
          ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (_, c) => c.maxWidth >= 610
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: devices(true)),
                    const SizedBox(width: 12),
                    Expanded(child: devices(false)),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    devices(true),
                    const SizedBox(height: 12),
                    devices(false),
                  ],
                ),
        ),
        const SizedBox(height: 18),
        if (d.sessionCapability != 'usb') GamepadControls(d),
      ],
    );
  }
}
