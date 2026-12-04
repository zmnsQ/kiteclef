import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'flat_art.dart';

class PortsPage extends StatefulWidget {
  const PortsPage(this.d, {super.key});
  final DeskController d;

  @override
  State<PortsPage> createState() => _PortsPageState();
}

class _PortsPageState extends State<PortsPage> {
  String? session, error;
  List<Obj> rules = [], presets = [];
  Timer? polling;
  bool busy = false, reading = false, unavailable = false;
  int revision = 0;

  @override
  void initState() {
    super.initState();
    widget.d.addListener(syncSession);
    syncSession();
    polling = Timer.periodic(const Duration(seconds: 2), (_) => refresh());
  }

  @override
  void didUpdateWidget(PortsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.d != widget.d) {
      oldWidget.d.removeListener(syncSession);
      widget.d.addListener(syncSession);
      session = null;
      syncSession();
    }
  }

  @override
  void dispose() {
    polling?.cancel();
    widget.d.removeListener(syncSession);
    super.dispose();
  }

  void syncSession() {
    final sid = widget.d.ready ? widget.d.sid : null;
    if (sid == session) return;
    setState(() {
      session = sid;
      revision++;
      rules = [];
      presets = [];
      error = null;
      busy = reading = false;
      unavailable =
          sid != null && !widget.d.sessionExtensions.contains('ports');
    });
    if (sid != null) unawaited(refresh());
  }

  bool current(String sid, int seq) =>
      mounted && widget.d.ready && widget.d.sid == sid && revision == seq;

  void accept(Obj reply) {
    if (reply['available_rules'] case final List available) {
      presets = available.whereType<Obj>().toList();
    }
    rules = [
      for (final v in reply['rules'] as List)
        Map<String, dynamic>.from(v as Map),
    ];
    error = null;
  }

  Future<void> refresh() async {
    final sid = session;
    if (!mounted || sid == null || busy || reading || unavailable) return;
    reading = true;
    final seq = ++revision;
    try {
      final r = await widget.d.active('ports.list');
      if (current(sid, seq)) setState(() => accept(r));
    } catch (e) {
      if (current(sid, seq)) {
        setState(() {
          unavailable = e is RpcFailure && e.code == 'CAPABILITY_UNAVAILABLE';
          if (unavailable) rules = [];
          error = unavailable ? null : userActionError(e);
        });
      }
    } finally {
      if (current(sid, seq)) reading = false;
    }
  }

  Future<void> mutate(String sid, String method, Obj params) async {
    if (busy || widget.d.sid != sid || !widget.d.ready) return;
    final seq = ++revision;
    setState(() {
      busy = true;
      reading = false;
      error = null;
    });
    try {
      final r = await widget.d.active(method, params);
      if (current(sid, seq)) setState(() => accept(r));
    } catch (e) {
      if (current(sid, seq)) {
        setState(() {
          unavailable = e is RpcFailure && e.code == 'CAPABILITY_UNAVAILABLE';
          if (unavailable) rules = [];
          error = unavailable ? null : userActionError(e);
        });
      }
    } finally {
      if (current(sid, seq)) setState(() => busy = false);
    }
  }

  Future<void> edit([Obj? rule, Obj? preset]) async {
    final sid = session;
    if (sid == null) return;
    final values = await showDialog<Obj>(
      context: context,
      builder: (context) => _PortForm(
        rule: rule,
        preset: preset,
        canRemember:
            widget.d.isSessionHost && widget.d.sessionCapability == 'ports',
      ),
    );
    if (!mounted || values == null) return;
    if (rule == null) {
      await mutate(sid, 'ports.create', values);
    } else {
      await mutate(sid, 'ports.approve', {
        'rule_id': rule['rule_id'],
        ...values,
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final sid = session;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        PageTitle(
          '端口映射',
          subtitle: '通过当前加密会话访问另一台设备上的本地 TCP 服务。',
          trailing: FilledButton.icon(
            onPressed: sid != null && !busy && !unavailable
                ? () => edit()
                : null,
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('新建映射'),
          ),
        ),
        const SizedBox(height: 20),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(error!, style: const TextStyle(color: danger)),
          ),
        if (sid != null && presets.isNotEmpty)
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final preset in presets)
                ActionChip(
                  label: Text('使用 ${preset['name']}'),
                  onPressed: busy ? null : () => edit(null, preset),
                ),
            ],
          ),
        if (rules.isEmpty)
          ProductCard(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 28),
              child: Column(
                children: [
                  const FlatIllustration(icon: Icons.lan_outlined, size: 88),
                  const SizedBox(height: 12),
                  Text(
                    unavailable
                        ? '当前会话不支持端口映射'
                        : sid == null
                        ? '连接设备后管理端口'
                        : '暂无端口映射',
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    unavailable
                        ? '请确认两端均使用支持端口映射的版本，然后重新连接。'
                        : sid == null
                        ? '在「设备」中启动会话，然后回到这里。'
                        : '创建一条规则，并在另一端确认本地端口。',
                    style: const TextStyle(color: muted),
                  ),
                ],
              ),
            ),
          ),
        if (sid != null)
          for (final r in rules)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: ProductCard(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            r['name'] as String,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 16,
                            ),
                          ),
                        ),
                        Text(
                          _states[r['state']] ?? '未知状态',
                          style: TextStyle(
                            color: r['state'] == 'active' ? onlineDot : muted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      r['direction'] == 'local_to_remote'
                          ? '本机监听 → 对端服务'
                          : '对端监听 → 本机服务',
                    ),
                    const SizedBox(height: 4),
                    Text(
                      r['local_port'] == null
                          ? '待指定本机端口'
                          : '本机 ${r['local_role'] == 'listen' ? '监听' : '服务'}  127.0.0.1:${r['local_port']}',
                      style: mono,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 16,
                      runSpacing: 4,
                      children: [
                        Text(
                          '活动连接  ${r['active_connections'] ?? 0}',
                          style: const TextStyle(color: muted),
                        ),
                        Text(
                          '已上传  ${_bytes(r['uploaded'])}',
                          style: const TextStyle(color: muted),
                        ),
                        Text(
                          '已下载  ${_bytes(r['downloaded'])}',
                          style: const TextStyle(color: muted),
                        ),
                        if ((r['errors'] ?? 0) != 0)
                          Text(
                            '失败  ${r['errors']}',
                            style: const TextStyle(color: danger),
                          ),
                      ],
                    ),
                    if (r['error'] != null)
                      Text(
                        r['error'].toString(),
                        style: const TextStyle(color: danger),
                      ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (r['state'] == 'awaiting_local') ...[
                          FilledButton(
                            onPressed: busy ? null : () => edit(r),
                            child: const Text('确认本机端口'),
                          ),
                          TextButton(
                            onPressed: busy
                                ? null
                                : () => mutate(sid, 'ports.reject', {
                                    'rule_id': r['rule_id'],
                                  }),
                            child: const Text('拒绝'),
                          ),
                        ] else if ([
                          'stopped',
                          'failed',
                        ].contains(r['state'])) ...[
                          if (r['created_here'] == true)
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => mutate(sid, 'ports.start', {
                                      'rule_id': r['rule_id'],
                                    }),
                              child: const Text('重新申请'),
                            ),
                        ] else
                          TextButton(
                            onPressed: busy
                                ? null
                                : () => mutate(sid, 'ports.stop', {
                                    'rule_id': r['rule_id'],
                                  }),
                            child: const Text('停止'),
                          ),
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => mutate(sid, 'ports.remove', {
                                  'rule_id': r['rule_id'],
                                }),
                          child: const Text('删除'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
      ],
    );
  }
}

const _states = {
  'awaiting_local': '待本机批准',
  'awaiting_peer': '待对端批准',
  'starting': '正在启用',
  'active': '已启用',
  'stopped': '已停止',
  'failed': '未能启用',
};
String _bytes(dynamic value) {
  final n = (value as num?) ?? 0;
  if (n < 1024) return '${n.toInt()} B';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KiB';
  return '${(n / (1024 * 1024)).toStringAsFixed(1)} MiB';
}

class _PortForm extends StatefulWidget {
  const _PortForm({this.rule, this.preset, required this.canRemember});
  final Obj? rule, preset;
  final bool canRemember;
  @override
  State<_PortForm> createState() => _PortFormState();
}

class _PortFormState extends State<_PortForm> {
  final name = TextEditingController(), port = TextEditingController();
  late String direction;
  bool remember = true;
  String? error;
  @override
  void initState() {
    super.initState();
    direction =
        widget.rule?['direction'] ??
        widget.preset?['direction'] ??
        'local_to_remote';
    name.text = widget.preset?['name'] as String? ?? '';
  }

  @override
  void dispose() {
    name.dispose();
    port.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final create = widget.rule == null;
    final listen = direction == 'local_to_remote';
    return AlertDialog(
      title: Text(create ? '新建端口映射' : '批准「${widget.rule?['name']}」'),
      content: SizedBox(
        width: 390,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (create) ...[
                TextField(
                  controller: name,
                  maxLength: 48,
                  decoration: const InputDecoration(labelText: '规则名称'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: direction,
                  decoration: const InputDecoration(labelText: '映射方向'),
                  items: const [
                    DropdownMenuItem(
                      value: 'local_to_remote',
                      child: Text('本机监听 → 对端服务'),
                    ),
                    DropdownMenuItem(
                      value: 'remote_to_local',
                      child: Text('对端监听 → 本机服务'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => direction = v);
                  },
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: port,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: listen ? '本机监听端口' : '本机服务端口',
                  prefixText: '127.0.0.1:',
                ),
              ),
              const SizedBox(height: 8),
              Text(
                listen ? '仅本机应用可以连接这个监听端口。' : '对端获准通过此规则访问这个本机服务，请核对端口后确认。',
                style: const TextStyle(color: muted, fontSize: 13),
              ),
              if (!create && widget.canRemember)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('为这台设备记住此端口规则'),
                  value: remember,
                  onChanged: (v) => setState(() => remember = v ?? false),
                ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(error!, style: const TextStyle(color: danger)),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final p = int.tryParse(port.text);
            if (create && name.text.trim().isEmpty) {
              setState(() => error = '请填写规则名称');
              return;
            }
            if (p == null || p < 1 || p > 65535) {
              setState(() => error = '端口应在 1 到 65535 之间');
              return;
            }
            Navigator.pop(context, <String, dynamic>{
              'local_port': p,
              if (!create && widget.canRemember && remember) 'remember': true,
              if (create) 'direction': direction,
              if (create) 'name': name.text.trim(),
            });
          },
          child: Text(create ? '发送申请' : '批准'),
        ),
      ],
    );
  }
}
