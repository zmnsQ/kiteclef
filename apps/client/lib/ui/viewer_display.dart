import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'display_modes.dart';

Future<void> showViewerDisplays(BuildContext context, DeskController d) =>
    showDialog<void>(context: context, builder: (_) => ViewerDisplays(d));

class ViewerDisplays extends StatefulWidget {
  const ViewerDisplays(this.d, {super.key});
  final DeskController d;
  @override
  State<ViewerDisplays> createState() => _ViewerDisplaysState();
}

class _ViewerDisplaysState extends State<ViewerDisplays> {
  DeskController get d => widget.d;
  late final String? sid = d.sid;
  late final String? peer = d.peer;
  bool vddTab = false, busy = false, matchAspect = true;
  bool wasAuthorized = false;
  DisplayMode? requested, virtualMode;
  Obj? info;
  String? error;
  bool get live =>
      sid != null &&
      d.sid == sid &&
      d.peer == peer &&
      d.ready &&
      !d.isSessionHost &&
      d.scopes.contains('view');
  bool get canList => live && d.signedIn && d.remoteVirtualDisplay;
  bool get canVdd =>
      canList && d.scopes.contains('input') && d.virtualDisplayAuthorized;

  @override
  void initState() {
    super.initState();
    wasAuthorized = canList;
    d.addListener(_updated);
  }

  @override
  void dispose() {
    d.removeListener(_updated);
    super.dispose();
  }

  void _updated() {
    final authorized = canList;
    final needsLoad = vddTab && !wasAuthorized && authorized;
    wasAuthorized = authorized;
    setState(() {
      if (!authorized) {
        info = null;
        virtualMode = null;
      }
    });
    if (needsLoad) _run(_list);
  }

  Future<void> _run(Future<void> Function() work) async {
    if (!live || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted && live) error = userActionError(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _list() async {
    if (!canList) return;
    final result = await d.active('virtual_display.list', {'target': 'host'});
    if (mounted && canList) info = result;
  }

  Future<void> _changeVdd({DisplayMode? create, String? remove}) async {
    if (!canVdd || busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(create != null ? '创建本场虚拟屏？' : '移除此虚拟屏？'),
        content: Text(
          create != null
              ? '${create.width} × ${create.height} · ${create.fps} Hz。创建后切换采集，断开连接时自动移除。'
              : '主机会移除本场创建的虚拟屏并恢复采集。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(create != null ? '确认创建' : '确认移除'),
          ),
        ],
      ),
    );
    if (!mounted || !canVdd || confirmed != true) return;
    await _run(() async {
      if (create != null) {
        final r = await d.active('virtual_display.create', {
          'target': 'host',
          'width': create.width,
          'height': create.height,
          'fps': create.fps,
          'select': true,
          'auto_remove_on_disconnect': true,
        });
        if (mounted && live) {
          d.alert(r['selected'] == true ? '已切换到虚拟显示器' : '主机已完成创建');
        }
      } else if (remove != null) {
        await d.active('virtual_display.remove', {
          'target': 'host',
          'display_id': remove,
        });
      }
      await _list();
    });
  }

  Widget _modePicker(
    String prefix,
    List<DisplayMode> modes,
    DisplayMode selected,
    ValueChanged<DisplayMode> onChange,
  ) {
    final sizes = modes.map((m) => (m.width, m.height)).toSet().toList();
    final rates = modes
        .where((m) => m.width == selected.width && m.height == selected.height)
        .toList();
    return Row(
      children: [
        Expanded(
          flex: 2,
          child: DropdownButtonFormField<(int, int)>(
            key: Key('$prefix-size'),
            initialValue: (selected.width, selected.height),
            isExpanded: true,
            decoration: const InputDecoration(labelText: '分辨率'),
            items: [
              for (final size in sizes)
                DropdownMenuItem(
                  value: size,
                  child: Text(
                    streamSizeName(size),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: busy
                ? null
                : (size) {
                    if (size == null) return;
                    final next = modes.where(
                      (m) => m.width == size.$1 && m.height == size.$2,
                    );
                    onChange(
                      next.where((m) => m.fps == selected.fps).firstOrNull ??
                          next.first,
                    );
                  },
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: DropdownButtonFormField<int>(
            key: Key('$prefix-rate'),
            initialValue: selected.fps,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: prefix == 'viewer-vdd' ? '刷新率' : '帧率',
            ),
            items: [
              for (final m in rates)
                DropdownMenuItem(
                  value: m.fps,
                  child: Text(
                    '${m.fps} ${prefix == 'viewer-vdd' ? 'Hz' : 'FPS'}',
                  ),
                ),
            ],
            onChanged: busy
                ? null
                : (value) {
                    if (value != null) {
                      onChange(rates.firstWhere((m) => m.fps == value));
                    }
                  },
          ),
        ),
      ],
    );
  }

  List<Widget> _profile() {
    final legacy = !d.extendedProfiles;
    final advertised = displayModes(d.profileFormats, streaming: true);
    final modes = legacy
        ? legacyDisplayPresets.keys
              .where((m) => d.profileFormats == null || advertised.contains(m))
              .toList()
        : advertised;
    if (!d.remoteProfiles || modes.isEmpty) {
      return [const Text('主机未提供可切换的串流档位。')];
    }
    final active = displayModes([d.appliedRemoteProfile]).firstOrNull;
    final first =
        modes.where((m) => m.width == 1920 && m.fps == 60).firstOrNull ??
        modes.first;
    final selected = modes.contains(requested)
        ? requested!
        : modes.contains(active)
        ? active!
        : first;
    return [
      _modePicker(
        'viewer-profile',
        modes,
        selected,
        (m) => setState(() => requested = m),
      ),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton(
          key: const Key('viewer-profile-apply'),
          onPressed: busy
              ? null
              : () => _run(() async {
                  await d.active(
                    'media.profile.request',
                    legacy
                        ? {'preset': legacyDisplayPresets[selected]}
                        : {
                            'width': selected.width,
                            'height': selected.height,
                            'fps': selected.fps,
                          },
                  );
                }),
          child: const Text('请求切换画质'),
        ),
      ),
      if (active != null)
        Text('主机已应用 ${active.width} × ${active.height} · ${active.fps} FPS'),
    ];
  }

  List<Widget> _virtual() {
    final v = info;
    if (v == null) return [];
    final modes = displayModes(v['supported_modes']);
    final surface = View.of(context).display.size;
    final ratio = surface.isEmpty ? 0.0 : surface.width / surface.height;
    final matched = modes
        .where((m) => (m.width / m.height - ratio).abs() <= ratio * 0.015)
        .toList();
    final available = matchAspect ? matched : modes;
    final fitting = available.where(
      (m) => m.width <= surface.width && m.height <= surface.height,
    );
    final nearest = fitting.lastOrNull ?? available.firstOrNull;
    final sameSize = available.where(
      (m) => m.width == nearest?.width && m.height == nearest?.height,
    );
    final initial =
        sameSize.where((m) => m.fps == 60).firstOrNull ?? sameSize.firstOrNull;
    final selected = available.contains(virtualMode) ? virtualMode : initial;
    final rows = (v['displays'] as List? ?? []).whereType<Map>();
    final leased = v['leased_display_id'];
    return [
      Text('Windows 虚拟显示驱动 · ${v['installed'] == true ? '已安装' : '未检测到'}'),
      for (final o in rows)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(o['name']?.toString() ?? '虚拟显示器'),
          subtitle: Text('${o['width']} × ${o['height']}'),
          trailing: leased is String && leased == o['display_id']
              ? IconButton(
                  tooltip: '移除本场虚拟屏',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: busy || !canVdd
                      ? null
                      : () => _changeVdd(remove: o['display_id'] as String),
                )
              : null,
        ),
      if (!canVdd)
        Text(
          !d.scopes.contains('input')
              ? '本场仅可查看驱动及屏幕。需要对方批准键鼠权限并允许管理虚拟屏。'
              : '请在主机「显示与画质 → 虚拟显示器」允许本场远程管理。',
        ),
      if (v['installed'] != true) ...[
        const Text('请由主机使用者安装已签名的 MIT Virtual Display Driver，然后刷新。'),
        TextButton.icon(
          icon: const Icon(Icons.copy, size: 16),
          label: const Text('复制官方安装指南链接'),
          onPressed: () async {
            await Clipboard.setData(
              const ClipboardData(
                text: 'https://github.com/VirtualDrivers/Virtual-Display-Driver/releases',
              ),
            );
            if (mounted) message(context, '已复制安装指南链接');
          },
        ),
      ],
      if (leased is String && !rows.any((o) => o['display_id'] == leased))
        OutlinedButton(
          onPressed: busy || !canVdd ? null : () => _changeVdd(remove: leased),
          child: const Text('移除本场虚拟屏'),
        ),
      TextButton.icon(
        onPressed: busy ? null : () => _run(_list),
        icon: const Icon(Icons.refresh),
        label: const Text('刷新驱动与显示器'),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('匹配观看端屏幕比例'),
        subtitle: Text('${surface.width.round()} × ${surface.height.round()}'),
        value: matchAspect,
        onChanged: busy || !canVdd
            ? null
            : (v) => setState(() => matchAspect = v),
      ),
      if (selected != null)
        _modePicker(
          'viewer-vdd',
          available,
          selected,
          (m) => setState(() => virtualMode = m),
        )
      else
        Text(matchAspect ? '主机未报告相同比例的模式，可关闭比例筛选查看全部。' : '主机未报告可用显示模式。'),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.icon(
          key: const Key('viewer-vdd-create'),
          onPressed:
              busy ||
                  !canVdd ||
                  leased != null ||
                  selected == null ||
                  v['configurable'] != true
              ? null
              : () => _changeVdd(create: selected),
          icon: const Icon(Icons.add),
          label: const Text('创建并切换采集'),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('会话显示与画质'),
    content: SizedBox(
      width: 490,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!live)
              const Text('此会话已结束。')
            else ...[
              if (d.remoteVirtualDisplay) ...[
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('串流画质')),
                    ButtonSegment(value: true, label: Text('主机虚拟屏')),
                  ],
                  selected: {vddTab},
                  onSelectionChanged: busy
                      ? null
                      : (v) {
                          setState(() => vddTab = v.single);
                          if (vddTab && canList) _run(_list);
                        },
                ),
                const SizedBox(height: 16),
              ],
              if (busy) const LinearProgressIndicator(minHeight: 2),
              ...(vddTab && d.remoteVirtualDisplay ? _virtual() : _profile()),
              if (error != null)
                Text(error!, style: const TextStyle(color: danger)),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('完成'),
      ),
    ],
  );
}
