import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';

class MicControls extends StatelessWidget {
  const MicControls(this.d, {super.key});
  final DeskController d;
  @override
  Widget build(BuildContext context) => _DeviceControls(d, true);
}

class GamepadControls extends StatelessWidget {
  const GamepadControls(this.d, {super.key});
  final DeskController d;
  @override
  Widget build(BuildContext context) => _DeviceControls(d, false);
}

class _DeviceControls extends StatefulWidget {
  const _DeviceControls(this.d, this.mic);
  final DeskController d;
  final bool mic;
  @override
  State<_DeviceControls> createState() => _DeviceControlsState();
}

class _DeviceControlsState extends State<_DeviceControls> {
  DeskController get d => widget.d;
  String get prefix => widget.mic ? 'mic' : 'gamepad';
  String get scope => widget.mic ? 'audio' : 'input';
  String? session, error;
  Obj status = {};
  Timer? timer;
  bool busy = false, reading = false;
  int revision = 0;
  bool get enabled => status['enabled'] == true;
  bool get allowed =>
      session != null &&
      d.scopes.contains(scope) &&
      status['permitted'] != false;
  String get title => widget.mic
      ? (d.isSessionHost ? '接收对方麦克风' : '共享本机麦克风')
      : (d.isSessionHost ? '接收对方手柄' : '共享本机手柄');

  @override
  void initState() {
    super.initState();
    d.addListener(sync);
    sync();
    timer = Timer.periodic(const Duration(milliseconds: 650), (_) {
      if (mounted && TickerMode.valuesOf(context).enabled) unawaited(refresh());
    });
  }

  @override
  void didUpdateWidget(_DeviceControls old) {
    super.didUpdateWidget(old);
    if (old.d != d) {
      old.d.removeListener(sync);
      d.addListener(sync);
      session = null;
      sync();
    }
  }

  void sync() {
    final next = d.ready && d.sessionExtensions.contains('avinput')
        ? d.sid
        : null;
    if (next != session) {
      setState(() {
        revision++;
        session = next;
        status = {};
        error = null;
        reading = busy = false;
      });
      unawaited(refresh());
    }
  }

  bool current(String? sid) =>
      mounted && sid != null && session == sid && d.sid == sid && d.ready;

  Future<void> refresh() async {
    final sid = session;
    if (!current(sid) || reading || busy) return;
    reading = true;
    final stamp = revision;
    try {
      final reply = await d.active('$prefix.status');
      if (current(sid) &&
          stamp == revision &&
          !busy &&
          jsonEncode(status) != jsonEncode(reply)) {
        setState(() => status = reply);
      }
    } catch (e) {
      if (current(sid) && stamp == revision && error == null) {
        setState(() => error = userActionError(e));
      }
    } finally {
      if (current(sid)) reading = false;
    }
  }

  Future<Obj?> selectDevices(String sid) async {
    final inventory = await d.active('$prefix.devices');
    if (!current(sid)) return null;
    if (inventory['available'] != true) {
      setState(
        () => error = widget.mic
            ? (d.isSessionHost
                  ? '未找到可用音频输出，请连接输出设备后重试。'
                  : '未找到麦克风，请检查设备与麦克风权限。')
            : (d.isSessionHost
                  ? '当前主机缺少虚拟手柄支持。Windows 需要 ViGEmBus，Linux 需要可写的 uinput。'
                  : '请先连接手柄，再重新选择。'),
      );
      return null;
    }
    final devices = (inventory['devices'] as List)
        .whereType<Map>()
        .map((v) => Map<String, dynamic>.from(v))
        .toList();
    final slots = Set<int>.from(status['selected_slots'] as List? ?? []);
    String? device = status['device'] as String?;
    if (!devices.any((it) => it['id'] == device)) device = null;
    var gain = (status['gain_db'] as num? ?? 0).toDouble().clamp(-18.0, 18.0);
    var noise = status['noise_gate'] == true;
    final host = d.isSessionHost;
    final entries = (!widget.mic && host)
        ? List.generate(
            4,
            (i) => <String, dynamic>{'slot': i, 'name': '手柄 ${i + 1}'},
          )
        : devices;
    if (!mounted) return null;
    return showDialog<Obj>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: Text(
            widget.mic ? (host ? '选择本机音频输出' : '选择共享的麦克风') : '选择本次会话的手柄',
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.mic && host)
                    const Text('对方的声音会播放到所选输出。需要供其他应用使用时，请选择已安装的虚拟音频输出。'),
                  for (final item in entries)
                    CheckboxListTile(
                      value: widget.mic
                          ? device == item['id']
                          : slots.contains(item['slot']),
                      title: Text(item['name'] as String),
                      onChanged: (on) => update(() {
                        if (widget.mic) {
                          device = on == true ? item['id'] as String : null;
                        } else if (on == true) {
                          slots.add(item['slot'] as int);
                        } else {
                          slots.remove(item['slot']);
                        }
                      }),
                    ),
                  if (widget.mic && !host) ...[
                    Text('麦克风增益　${gain.round()} dB'),
                    Slider(
                      value: gain,
                      min: -18,
                      max: 18,
                      divisions: 36,
                      onChanged: (v) => update(() => gain = v),
                    ),
                    SwitchListTile(
                      title: const Text('抑制低电平噪声'),
                      value: noise,
                      onChanged: (v) => update(() => noise = v),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: (widget.mic ? device == null : slots.isEmpty)
                  ? null
                  : () => Navigator.pop(ctx, <String, dynamic>{
                      if (widget.mic)
                        'device': device
                      else
                        'slots': slots.toList()..sort(),
                      if (!widget.mic && !host)
                        'bindings': {
                          for (final item in entries)
                            if (slots.contains(item['slot']))
                              '${item['slot']}': item['id'],
                        },
                      if (widget.mic && !host) ...{
                        'gain_db': gain,
                        'noise_gate': noise,
                      },
                    }),
              child: const Text('使用所选设备'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> change({bool? enable, bool choose = false}) async {
    final sid = session;
    if (!current(sid) || busy) return;
    setState(() {
      revision++;
      busy = true;
      error = null;
    });
    try {
      if (enable == true &&
          widget.mic &&
          !d.isSessionHost &&
          Platform.isMacOS &&
          status['backend'] != 'test_fixture') {
        final granted = await NodeConfig.permissionChannel.invokeMethod<bool>(
          'requestMicrophone',
        );
        if (!current(sid)) return;
        if (granted != true) {
          setState(() => error = '请在系统设置「隐私与安全性 → 麦克风」中允许本应用访问麦克风，再开启共享。');
          return;
        }
      }
      var options = <String, dynamic>{};
      if (choose ||
          (enable == true &&
              (widget.mic
                  ? (status['device'] as String? ?? '').isEmpty
                  : (status['selected_slots'] as List? ?? []).isEmpty))) {
        final result = await selectDevices(sid!);
        if (!current(sid) || result == null) return;
        options = result;
      }
      if (!current(sid)) return;
      final result = choose
          ? await d.active('$prefix.configure', options)
          : await d.active('$prefix.set', {'enabled': enable, ...options});
      if (current(sid)) setState(() => status = result);
    } catch (e) {
      if (current(sid)) setState(() => error = userActionError(e));
    } finally {
      if (current(sid)) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    d.removeListener(sync);
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = status['active'] == true;
    final description = session == null
        ? (d.ready ? '对方版本不支持此功能' : '建立连接后可启用')
        : !allowed
        ? (widget.mic ? '本次连接未授权声音' : '本次连接未授权输入')
        : active
        ? (widget.mic
              ? status['device'] as String? ?? '已连接'
              : '已连接 ${(status['connected'] as List? ?? []).where((v) => v == true).length} 个手柄')
        : enabled
        ? '等待对方允许'
        : status['peer_enabled'] == true
        ? '对方已准备好，等待本机允许'
        : '已关闭';
    return Material(
      color: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  widget.mic ? Icons.mic_none : Icons.sports_esports_outlined,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title),
                      Text(
                        description,
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Switch(
                  key: ValueKey('$prefix-enable'),
                  value: enabled,
                  onChanged: (!enabled && !allowed || busy || status.isEmpty)
                      ? null
                      : (v) => change(enable: v),
                ),
              ],
            ),
            if (widget.mic && active)
              LinearProgressIndicator(
                semanticsLabel: '麦克风电平',
                value: (status['level'] as num? ?? 0).toDouble().clamp(0, 1),
              ),
            if (allowed && !enabled)
              TextButton(
                key: ValueKey('$prefix-devices'),
                onPressed: busy ? null : () => change(choose: true),
                child: Text(widget.mic && d.isSessionHost ? '选择输出设备' : '选择设备'),
              ),
            if (error != null || status['error'] != null)
              Text(
                error ??
                    (widget.mic ? '音频设备不可用，请检查系统权限并重新选择。' : '手柄已断开或虚拟驱动不可用。'),
                style: const TextStyle(color: danger, fontSize: 12),
              ),
          ],
        ),
      ),
    );
  }
}
