import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'windows_gamepad_driver_tile.dart';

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
  Obj? lastPush;
  Timer? timer;
  bool busy = false, reading = false, missingDriver = false;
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
        lastPush = null;
        missingDriver = false;
        error = null;
        reading = busy = false;
      });
      unawaited(refresh());
    }
    final event = d.gamepadStatus;
    if (!widget.mic &&
        next != null &&
        event['sid'] == next &&
        !identical(event, lastPush)) {
      setState(() {
        lastPush = event;
        revision++;
        status = event;
      });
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
    if (!widget.mic &&
        d.isSessionHost &&
        defaultTargetPlatform == TargetPlatform.windows) {
      missingDriver =
          inventory['available'] == false &&
          inventory['requires_driver'] == true;
    }
    if (inventory['available'] != true) {
      setState(
        () => error = widget.mic
            ? (d.isSessionHost
                  ? '未找到可用音频输出，请连接输出设备后重试。'
                  : '未找到麦克风，请检查设备与麦克风权限。')
            : (d.isSessionHost
                  ? (Platform.isMacOS
                        ? '这台 Mac 暂无可用虚拟手柄接收后端。'
                        : Platform.isWindows
                        ? '这台 Windows 主机需要可用的 ViGEmBus 虚拟手柄驱动。'
                        : '这台主机需要可写的 uinput 设备。')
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
    final reported = _gamepads(status);
    final entries = (!widget.mic && host)
        ? List.generate(
            4,
            (i) =>
                reported.where((pad) => pad['slot'] == i).firstOrNull ??
                <String, dynamic>{'slot': i, 'name': '允许接入槽位 ${i + 1}'},
          )
        : devices;
    if (!widget.mic && !host) {
      slots.retainWhere(
        (slot) => entries.any((e) => e['slot'] == slot && e['usable'] != false),
      );
    }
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
                      subtitle: !widget.mic && item['id'] != null
                          ? Text(
                              item['usable'] == false
                                  ? '${_typeLabel(item['family'])} · 暂不支持转发'
                                  : _typeLabel(item['family']),
                            )
                          : null,
                      onChanged: !widget.mic && item['usable'] == false
                          ? null
                          : (on) => update(() {
                              if (widget.mic) {
                                device = on == true
                                    ? item['id'] as String
                                    : null;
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
        // A controller can be replaced in the same slot while the chooser is open.
        if (!widget.mic && !d.isSessionHost && options['bindings'] is Map) {
          final bindings = options['bindings'] as Map;
          final fresh = await d.active('gamepad.devices');
          if (!current(sid)) return;
          final found = _gamepads(fresh);
          if (!bindings.entries.every(
            (pair) => found.any(
              (pad) =>
                  '${pad['slot']}' == pair.key &&
                  pad['id'] == pair.value &&
                  pad['usable'] != false,
            ),
          )) {
            setState(() => error = '手柄列表已变化，请重新选择。');
            return;
          }
        }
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
    final displayedSid = session;
    final description = session == null
        ? (d.ready ? '对方版本不支持此功能' : '建立连接后可启用')
        : !allowed
        ? (widget.mic ? '本次连接未授权声音' : '本次连接未授权输入')
        : active
        ? (widget.mic ? status['device'] as String? ?? '已连接' : '手柄通道已连接')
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
            if (!widget.mic && allowed && status.isNotEmpty)
              ..._gamepadDetails(status, d.isSessionHost),
            if (!widget.mic &&
                allowed &&
                d.isSessionHost &&
                defaultTargetPlatform == TargetPlatform.windows &&
                (status['sink_available'] == false ||
                    status['sink_available'] != true && missingDriver))
              WindowsGamepadDriverTile(
                key: ValueKey(displayedSid),
                canInstall: () =>
                    current(displayedSid) && d.isSessionHost && allowed,
                onReady: () async {
                  final id = displayedSid;
                  if (!current(id) || !d.isSessionHost || !allowed) return;
                  try {
                    await refreshReceiverGamepads(d, id);
                    if (current(id)) await refresh();
                  } catch (e) {
                    if (current(id)) setState(() => error = userActionError(e));
                  }
                },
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

String _typeLabel(Object? family) => switch (family) {
  'xbox' => 'Xbox',
  'playstation' => 'PlayStation',
  'switch' => 'Nintendo Switch',
  'generic' => '通用手柄',
  _ => '类型未报告',
};
List<Obj> _gamepads(Obj s) => (s['devices'] as List? ?? const [])
    .whereType<Obj>()
    .where(
      (v) =>
          v['slot'] is int && (v['slot'] as int) >= 0 && (v['slot'] as int) < 4,
    )
    .toList();

List<Widget> _gamepadDetails(Obj s, bool host) {
  final devices = _gamepads(s), mapped = s['mapped'] as List?;
  final sink = s['sink_available'];
  final heading = host ? '对方手柄 → 本机' : '本机手柄 → 被控端';
  final slots = {for (final pad in devices) pad['slot'] as int: pad};
  return [
    Text(heading, style: const TextStyle(fontWeight: FontWeight.w600)),
    Text(
      [
        if (s.containsKey('auto_attach'))
          s['auto_attach'] == true ? '自动映射' : '手动映射',
        if (s['devices'] is List) '已发现 ${devices.length} 个',
        mapped == null
            ? '挂载状态未报告'
            : '已挂载 ${mapped.where((v) => v == true).length} 个',
      ].join(' · '),
      style: const TextStyle(fontSize: 12, color: muted),
    ),
    if (sink == false)
      Text(
        s['unavailable_reason'] == 'macos_virtual_hid_unavailable'
            ? '被控 Mac 无可用虚拟手柄接收后端'
            : '被控端虚拟手柄驱动不可用',
        style: const TextStyle(fontSize: 12, color: danger),
      ),
    for (int i = 0; i < 4; i++)
      if (slots[i] != null ||
          (mapped != null && i < mapped.length && mapped[i] == true))
        ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.sports_esports_outlined),
          title: Text(slots[i]?['name'] as String? ?? '设备名称未报告'),
          subtitle: Text('${_typeLabel(slots[i]?['family'])} · 槽位 ${i + 1}'),
          trailing: Text(
            slots[i]?['usable'] == false
                ? '暂不支持转发'
                : mapped == null || i >= mapped.length || mapped[i] is! bool
                ? '状态未知'
                : mapped[i] == true
                ? '已挂载'
                : '未挂载',
          ),
        ),
  ];
}
