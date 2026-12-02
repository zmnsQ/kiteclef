import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';

Future<void> showHostDisplays(BuildContext context, DeskController d) =>
    showDialog<void>(context: context, builder: (_) => HostDisplays(d));

const _sizes = [(1920, 1080), (2560, 1440), (3840, 2160)];
const _ratePresets = [
  8000000,
  18000000,
  28000000,
  45000000,
  20000000,
  35000000,
  50000000,
  80000000,
];

class HostDisplays extends StatefulWidget {
  const HostDisplays(this.d, {super.key});
  final DeskController d;
  @override
  State<HostDisplays> createState() => _HostDisplaysState();
}

class _HostDisplaysState extends State<HostDisplays> {
  late final session = widget.d.sid;
  DeskController get d => widget.d;
  List<Obj> outputs = [];
  Obj? virtual, probe;
  String? error;
  bool busy = false, virtualTab = false;
  int resolution = 0,
      fps = 60,
      bitrate = 18000000,
      virtualResolution = 0,
      refresh = 60;
  String codec = 'h264';
  Obj? confirmedCapture;
  bool get live =>
      d.isSessionHost && d.authenticated && d.ready && d.sid == session;
  bool get streaming => live && d.config.source == 'screen';
  @override
  void initState() {
    super.initState();
    _readProfile();
    d.addListener(_captureChanged);
    _run(_load);
  }

  void _readProfile() {
    confirmedCapture = d.capture;
    final profile = d.capture['profile'];
    if (profile is! Map) return;
    codec = profile['codec'] == 'hevc' ? 'hevc' : 'h264';
    final index = _sizes.indexWhere(
      (size) => size.$1 == profile['width'] && size.$2 == profile['height'],
    );
    if (index >= 0) resolution = index;
    if (profile['fps'] == 30 || profile['fps'] == 60) fps = profile['fps'];
    if (profile['bitrate'] case final int bits when bits > 0) bitrate = bits;
  }

  void _captureChanged() {
    if (d.sid == session && !identical(confirmedCapture, d.capture)) {
      setState(_readProfile);
    }
  }

  @override
  void dispose() {
    d.removeListener(_captureChanged);
    super.dispose();
  }

  Future<void> _run(Future<void> Function() work) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _load() async {
    if (virtualTab) {
      virtual = await d.call('virtual_display.list');
    } else {
      final data = await d.call('displays.list');
      outputs = List<Obj>.from(data['displays'] as List);
    }
  }

  void _tab(bool value) {
    if (busy || virtualTab == value) return;
    setState(() => virtualTab = value);
    _run(_load);
  }

  String _mode((int, int) s) => '${s.$1} × ${s.$2}';
  Future<void> _virtualChange(bool add) async {
    if (!live || d.mask || virtual?['configurable'] != true) return;
    final size = _sizes[virtualResolution];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(add ? '创建虚拟显示器？' : '移除最后一台虚拟显示器？'),
        content: Text(
          add
              ? 'MIT VDD 将重新加载配置。新显示模式为 ${_mode(size)}，$refresh Hz。'
              : 'MIT VDD 将减少一台虚拟显示器。重新加载期间显示拓扑可能短暂变化。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(add ? '确认创建' : '确认移除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !live) return;
    await _run(() async {
      final result = await d.active(
        add ? 'virtual_display.create' : 'virtual_display.remove',
        {'width': size.$1, 'height': size.$2, 'fps': refresh},
      );
      if (mounted) {
        d.alert(
          result['state'] == 'reload_requested'
              ? '配置已提交，可刷新查看驱动枚举结果'
              : '虚拟显示配置已更新',
        );
        await _load();
      }
    });
  }

  Widget _sizeSelector(String key, int value, ValueChanged<int>? onChanged) =>
      DropdownButtonFormField<int>(
        key: Key(key),
        initialValue: value,
        isExpanded: true,
        decoration: const InputDecoration(labelText: '分辨率'),
        items: [
          for (var i = 0; i < _sizes.length; i++)
            DropdownMenuItem(value: i, child: Text(_mode(_sizes[i]))),
        ],
        onChanged: onChanged == null ? null : (v) => onChanged(v!),
      );
  Iterable<Obj> get formats sync* {
    final native = probe?['formats'];
    if (native is List) yield* native.whereType<Obj>();
    final adapters = probe?['adapters'];
    if (adapters is List) {
      final screen = outputs
          .where((o) => o['display_id'] == d.capture['display_id'])
          .firstOrNull;
      for (final a in adapters.whereType<Obj>()) {
        if (screen?['adapter'] != null && a['adapter'] != screen!['adapter']) {
          continue;
        }
        if (a['formats'] is List) {
          yield* (a['formats'] as List).whereType<Obj>();
        }
      }
    }
  }

  List<Widget> _capture() {
    final current = d.capture['display_id'];
    final target = outputs.where((o) => o['display_id'] == current).firstOrNull;
    final s = _sizes[resolution];
    final fits =
        target == null ||
        ((target['width'] as num) >= s.$1 && (target['height'] as num) >= s.$2);
    final caps = formats.toList();
    final supported =
        probe == null ||
        caps.any(
          (f) =>
              f['codec'] == codec &&
              f['width'] == s.$1 &&
              f['height'] == s.$2 &&
              f['fps'] == fps &&
              f['hardware'] == true,
        );
    final encoders = caps
        .where(
          (f) =>
              f['hardware'] == true &&
              f['width'] == s.$1 &&
              f['height'] == s.$2 &&
              f['fps'] == fps,
        )
        .map(
          (f) =>
              f['encoder']?.toString() ?? f['codec'].toString().toUpperCase(),
        )
        .toSet();
    return [
      for (final o in outputs)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            Icons.desktop_windows_outlined,
            color: current == o['display_id'] ? mint : muted,
          ),
          title: Text(o['name'] ?? o['display_id']),
          subtitle: Text(
            "${o['width']} × ${o['height']} 像素 · 逻辑 ${o['logical_width']} × ${o['logical_height']} · ${o['scale']}× · ${o['refresh_hz'] ?? '—'} Hz",
          ),
          trailing: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (o['primary'] == true) const ChipLabel('主屏', color: muted),
              if (current == o['display_id'])
                const ChipLabel('采集中')
              else if (streaming)
                IconButton(
                  tooltip: '采集此屏',
                  key: ValueKey('select-${o['display_id']}'),
                  onPressed: busy || d.mask
                      ? null
                      : () => _run(
                          () => d.setCapture('display.select', {
                            'display_id': o['display_id'],
                          }),
                        ),
                  icon: const Icon(Icons.screen_share_outlined),
                ),
            ],
          ),
        ),
      if (outputs.isEmpty && !busy && error == null) const Text('未枚举到显示器'),
      const Divider(),
      const SizedBox(height: 8),
      const TitleText('串流画质', size: 16),
      const SizedBox(height: 10),
      Row(
        children: [
          Expanded(
            child: _sizeSelector(
              'profile-size',
              resolution,
              busy
                  ? null
                  : (i) => setState(() {
                      resolution = i;
                      bitrate = [18000000, 28000000, 45000000][i];
                    }),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: DropdownButtonFormField<int>(
              key: const Key('profile-fps'),
              initialValue: fps,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '帧率'),
              items: [
                for (final hz in [30, 60])
                  DropdownMenuItem(value: hz, child: Text('$hz FPS')),
              ],
              onChanged: busy ? null : (v) => setState(() => fps = v!),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: DropdownButtonFormField<int>(
              key: const Key('profile-bitrate'),
              initialValue: bitrate,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '目标码率'),
              items: [
                for (final b in ({..._ratePresets, bitrate}.toList()..sort()))
                  DropdownMenuItem(
                    value: b,
                    child: Text(
                      '${b % 1000000 == 0 ? b ~/ 1000000 : b / 1000000} Mbps',
                    ),
                  ),
              ],
              onChanged: busy ? null : (b) => setState(() => bitrate = b!),
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          ChipLabel(codec == 'hevc' ? 'HEVC' : 'H.264', color: muted),
          OutlinedButton.icon(
            key: const Key('probe-host'),
            onPressed: busy
                ? null
                : () => _run(() async {
                    probe = await d.call('platform.probe');
                  }),
            icon: const Icon(Icons.memory, size: 16),
            label: const Text('探测硬件'),
          ),
          FilledButton(
            key: const Key('apply-profile'),
            onPressed: streaming && !d.mask && !busy && fits && supported
                ? () => _run(
                    () => d.setCapture('media.profile.set', {
                      'width': s.$1,
                      'height': s.$2,
                      'fps': fps,
                      'codec': codec,
                      'bitrate': bitrate,
                    }),
                  )
                : null,
            child: const Text('应用画质'),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (probe != null)
        Text(
          '该档位硬件编码器：${encoders.isEmpty ? '未检测到' : encoders.join('、')}',
          style: mono,
        ),
      if (!streaming)
        const Text('使用本机屏幕源并建立会话后可切屏、应用画质。', style: TextStyle(color: muted)),
      if (!fits) const Text('此档位超出当前显示器的像素尺寸。', style: TextStyle(color: amber)),
      if (d.mask) const Text('先关闭防窥，再变更显示配置。', style: TextStyle(color: amber)),
    ];
  }

  List<Widget> _virtual() {
    final v = virtual;
    if (v == null) return [];
    final configurable = v['configurable'] == true;
    final displays = (v['displays'] as List? ?? []).whereType<Obj>().toList();
    final windows = v['provider'] == 'MIT Virtual Display Driver';
    return [
      Text(
        windows ? 'Windows · MIT Virtual Display Driver' : '系统显示设备',
        style: const TextStyle(fontWeight: FontWeight.w700),
      ),
      const SizedBox(height: 8),
      if (windows)
        Text(
          '驱动${v['installed'] == true ? '已检测到' : '未检测到'} · 已配置 ${v['count'] ?? '—'} 台',
        ),
      if (!windows)
        const Text(
          'macOS 可选择系统已识别的虚拟显示器或外接显示适配器。外接设备类型以系统报告为准。',
          style: TextStyle(color: muted),
        ),
      for (final o in displays)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.desktop_windows_outlined),
          title: Text(o['name'] ?? o['display_id']),
          subtitle: Text(
            '${o['width']} × ${o['height']} · ${o['refresh_hz'] ?? '—'} Hz',
          ),
        ),
      if (v['guide'] is String)
        TextButton.icon(
          icon: const Icon(Icons.copy, size: 16),
          label: const Text('复制官方安装指南链接'),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: v['guide'] as String));
            if (mounted) message(context, '已复制安装指南链接');
          },
        ),
      if (configurable) ...[
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _sizeSelector(
                'virtual-size',
                virtualResolution,
                busy ? null : (i) => setState(() => virtualResolution = i),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: DropdownButtonFormField<int>(
                initialValue: refresh,
                decoration: const InputDecoration(labelText: '刷新率'),
                items: [
                  for (final hz in [60, 120, 144])
                    DropdownMenuItem(value: hz, child: Text('$hz Hz')),
                ],
                onChanged: busy ? null : (v) => setState(() => refresh = v!),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          children: [
            FilledButton.icon(
              key: const Key('virtual-create'),
              icon: const Icon(Icons.add),
              onPressed: busy || !live || d.mask
                  ? null
                  : () => _virtualChange(true),
              label: const Text('创建虚拟屏'),
            ),
            OutlinedButton(
              key: const Key('virtual-remove'),
              onPressed: busy || !live || d.mask || (v['count'] ?? 0) < 1
                  ? null
                  : () => _virtualChange(false),
              child: const Text('移除最后一台'),
            ),
          ],
        ),
        if (!live)
          const Text('进入被控会话后可以修改虚拟屏配置。', style: TextStyle(color: muted)),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: d,
    builder: (context, _) => AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.monitor_outlined, color: mint),
          const SizedBox(width: 10),
          const Expanded(child: TitleText('显示与画质', size: 21)),
          IconButton(
            tooltip: '刷新显示信息',
            onPressed: busy ? null : () => _run(_load),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              SegmentedButton<bool>(
                selected: {virtualTab},
                segments: const [
                  ButtonSegment(value: false, label: Text('屏幕与串流')),
                  ButtonSegment(value: true, label: Text('虚拟显示器')),
                ],
                onSelectionChanged: busy ? null : (s) => _tab(s.single),
              ),
              const SizedBox(height: 10),
              if (busy) const LinearProgressIndicator(minHeight: 2),
              ...virtualTab ? _virtual() : _capture(),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: SelectableText(
                    error!,
                    style: const TextStyle(color: danger),
                  ),
                ),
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
    ),
  );
}
