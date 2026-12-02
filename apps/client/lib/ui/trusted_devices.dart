import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';

class TrustedDevices extends StatefulWidget {
  const TrustedDevices(this.d, {super.key});
  final DeskController d;
  @override
  State<TrustedDevices> createState() => _TrustedDevicesState();
}

class _TrustedDevicesState extends State<TrustedDevices> {
  List<Obj> devices = [];
  bool loading = true;
  String? error;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load({String? remove}) async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      if (remove != null) {
        await widget.d.call('auth.revoke_trusted_device', {'id': remove});
        if (!mounted) return;
        devices.removeWhere((device) => device['id'] == remove);
      }
      final reply = await widget.d.call('auth.trusted_devices');
      if (mounted) {
        devices = (reply['devices'] as List).whereType<Obj>().toList();
      }
    } catch (e) {
      if (mounted) error = '暂时无法管理信任设备，请稍后重试。';
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> signOut(bool forget) async {
    final d = widget.d;
    await action(context, () async {
      await d.logout(forgetDevice: forget);
      if (d.config.bidirectional) await d.startGuest();
    });
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (loading) const LinearProgressIndicator(minHeight: 2),
      if (error != null)
        Row(
          children: [
            Expanded(child: Text(error!)),
            TextButton(
              onPressed: loading ? null : () => load(),
              child: const Text('重试'),
            ),
          ],
        )
      else if (!loading && devices.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Text('暂无信任设备'),
        ),
      for (final entry in devices)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(entry['name'] as String? ?? '设备'),
          subtitle: entry['current'] == true ? const Text('当前设备') : null,
          trailing: TextButton(
            onPressed: loading || entry['id'] is! String
                ? null
                : () => load(remove: entry['id'] as String),
            child: const Text('移除'),
          ),
        ),
      Wrap(
        alignment: WrapAlignment.end,
        children: [
          TextButton(
            onPressed: () => signOut(false),
            child: const Text('退出登录'),
          ),
          TextButton(
            onPressed: () => signOut(true),
            child: const Text('退出并取消信任此设备'),
          ),
        ],
      ),
    ],
  );
}
