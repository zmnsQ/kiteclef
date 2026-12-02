import 'package:material_ui/material_ui.dart';
import '../core/protocol/mobile_client.dart' show Json, ProtocolException;
import 'account.dart';
import 'design.dart';

class TrustedDevicesPage extends StatefulWidget {
  const TrustedDevicesPage(this.account, {super.key});
  final Account account;

  @override
  State<TrustedDevicesPage> createState() => _TrustedDevicesState();
}

class _TrustedDevicesState extends State<TrustedDevicesPage> {
  List<Json>? devices;
  String? error;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.account.trustedLoginDevices();
      if (mounted) setState(() => devices = result);
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is ProtocolException && e.status == 404
              ? '当前服务尚未提供信任设备管理'
              : friendly(e),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _remove(Json device) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除信任设备？'),
        content: Text('「${device['name']}」下次登录时需要重新验证邮箱。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除设备'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || busy) return;
    setState(() => busy = true);
    try {
      await widget.account.revokeTrustedLoginDevice(device);
      if (mounted) {
        setState(() {
          devices = devices!.where((d) => d['id'] != device['id']).toList();
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(friendly(e))));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String _date(Object? raw) {
    final d = DateTime.tryParse(raw?.toString() ?? '')?.toLocal();
    return d == null ? '—' : '${d.year} 年 ${d.month} 月 ${d.day} 日';
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('已信任的登录设备')),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        children: [
          const Text('这些设备可在信任有效期内跳过邮箱二次验证。', style: TextStyle(color: muted)),
          const SizedBox(height: 20),
          if (error != null)
            Panel(
              Column(
                children: [
                  Text(error!),
                  TextButton(
                    onPressed: busy ? null : _load,
                    child: const Text('重新加载'),
                  ),
                ],
              ),
            )
          else if (devices == null)
            const Center(child: CircularProgressIndicator())
          else if (devices!.isEmpty)
            const Panel(Text('暂无已信任的设备'))
          else
            for (final device in devices!)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Panel(
                  padding: const EdgeInsets.all(8),
                  ListTile(
                    leading: Glyph(
                      device['current'] == true
                          ? Icons.smartphone
                          : Icons.devices_outlined,
                    ),
                    title: Text(
                      '${device['name']}${device['current'] == true ? ' · 本机' : ''}',
                    ),
                    subtitle: Text(
                      '上次使用 ${_date(device['last_used_at'])}\n信任至 ${_date(device['expires_at'])}',
                    ),
                    trailing: TextButton(
                      onPressed: busy ? null : () => _remove(device),
                      child: const Text('移除'),
                    ),
                  ),
                ),
              ),
        ],
      ),
    ),
  );
}
