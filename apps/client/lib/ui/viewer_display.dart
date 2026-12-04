import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'display_modes.dart';

Future<void> showViewerDisplays(
  BuildContext context,
  DeskController d, {
  String Function()? renderInfo,
}) => showDialog<void>(
  context: context,
  builder: (_) => ViewerDisplays(d, renderInfo: renderInfo),
);

class ViewerDisplays extends StatefulWidget {
  const ViewerDisplays(this.d, {this.renderInfo, super.key});
  final String Function()? renderInfo;
  final DeskController d;
  @override
  State<ViewerDisplays> createState() => _ViewerDisplaysState();
}

enum _Source { common, viewer, host }

class _ViewerDisplaysState extends State<ViewerDisplays>
    with WidgetsBindingObserver {
  static const _screenChannel = MethodChannel(
    'dev.remotedesktop/session-window',
  );
  _Source source = _Source.common;
  (int, int)? viewerPixels;
  static const bitrates = [3, 8, 15, 30, 50, 80, 150];
  int screenRead = 0, bitrateMbps = 0;
  String? screenAvailability;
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
  bool get macMirror =>
      d.remoteVirtualDisplay && d.virtualDisplayPlatform == 'macos';
  bool get canVdd =>
      canList && d.scopes.contains('input') && d.virtualDisplayAuthorized;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    wasAuthorized = canList;
    final bits = d.appliedRemoteProfile?['bitrate'];
    if (d.appliedBitrateMode == 'manual' &&
        bits is int &&
        bitrates.contains(bits ~/ 1000000)) {
      bitrateMbps = bits ~/ 1000000;
    }
    d.addListener(_updated);
    if (canList && macMirror) unawaited(_run(_list));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    unawaited(_readViewerScreen());
  }

  @override
  void didChangeMetrics() {
    if (mounted) unawaited(_readViewerScreen());
  }

  Future<void> _readViewerScreen() async {
    final attempt = ++screenRead;
    final view = View.of(context);
    final fallback = view.display.size;
    (int, int)? pixels;
    if (Platform.isMacOS) {
      try {
        final info = await _screenChannel.invokeMapMethod<String, dynamic>(
          'screen',
          {'sid': sid, 'view_id': view.viewId},
        );
        if (info?['width'] case final int w when w > 0) {
          if (info?['height'] case final int h when h > 0) pixels = (w, h);
        }
      } on MissingPluginException {
        // Single-view embedders expose their actual display through Flutter.
      } on PlatformException {
        // A window can move or close during a display query.
      }
    }
    pixels ??= fallback.isEmpty
        ? null
        : (fallback.width.round(), fallback.height.round());
    if (mounted && attempt == screenRead && pixels != viewerPixels) {
      setState(() {
        viewerPixels = pixels;
        screenAvailability = null;
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    d.removeListener(_updated);
    super.dispose();
  }

  void _updated() {
    final authorized = canList;
    final needsLoad = (vddTab || macMirror) && !wasAuthorized && authorized;
    wasAuthorized = authorized;
    setState(() {
      if (!d.manualBitrate || bitrateMbps * 1000000 > d.maxProfileBitrate) {
        bitrateMbps = 0;
      }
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

  Future<void> _checkNewScreen() async {
    final pixels = viewerPixels;
    if (!canList || pixels == null) return;
    await _run(() async {
      final result = await d.active('virtual_display.list', {
        'target': 'host',
        'width': pixels.$1,
        'height': pixels.$2,
        'fps': 60,
      });
      if (!mounted || !live || pixels != viewerPixels) return;
      final supported =
          result['configurable'] == true &&
          displayModes(result['supported_modes'])
              .any((m) => m.width == pixels.$1 && m.height == pixels.$2);
      screenAvailability = supported
          ? '主机可以创建这个尺寸。请重新连接，将此屏幕加入本场协商。'
          : '主机当前不能为此屏幕创建镜像。';
    });
  }

  Future<void> _changeVdd({DisplayMode? create, String? remove}) async {
    if (!canVdd || busy) return;
    if (macMirror && create != null) {
      final candidates = displayModes(d.mirrorProfiles);
      if (!candidates.contains(create)) return;
      await _run(() async {
        final snapshot = await d.active('virtual_display.list', {
          'target': 'host',
          'width': create.width,
          'height': create.height,
          'fps': create.fps,
        });
        if (!mounted || !live) return;
        info = snapshot;
        if (snapshot['configurable'] != true ||
            !displayModes(snapshot['supported_modes']).contains(create)) {
          error = '主机当前不能创建所选尺寸和刷新率的镜像。';
        }
      });
      if (!mounted || !canVdd || error != null) return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          create != null ? (macMirror ? '创建本场主机镜像？' : '创建本场虚拟屏？') : '移除此虚拟屏？',
        ),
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
    if (macMirror &&
        create != null &&
        !displayModes(d.mirrorProfiles).contains(create)) {
      setState(() => error = '主机已更新可用档位，请重新选择镜像尺寸。');
      return;
    }
    await _run(() async {
      if (create != null) {
        final r = await d.active('virtual_display.create', {
          'target': 'host',
          'width': create.width,
          'height': create.height,
          'fps': create.fps,
          'select': true,
          'auto_remove_on_disconnect': true,
          if (macMirror) 'mirror': true,
        });
        if (mounted && live) {
          if (macMirror) {
            final applied = displayModes([r['profile']]).firstOrNull;
            if (r['selected'] == true && applied != null) {
              d.alert(
                '已切换主机镜像 · ${applied.width} × ${applied.height} · ${applied.fps} FPS',
                kind: NoticeKind.success,
              );
              if (d.manualBitrate && bitrateMbps > 0) {
                await d.requestProfile({
                  'width': applied.width,
                  'height': applied.height,
                  'fps': applied.fps,
                  'bitrate': bitrateMbps * 1000000,
                });
              }
            } else {
              error = '主机尚未确认镜像采集，请查看当前显示器状态。';
            }
          } else {
            d.alert(
              r['selected'] == true ? '已切换到虚拟显示器' : '主机已完成创建',
              kind: NoticeKind.success,
            );
          }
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
    final codec = d.confirmedVideoCodec;
    final encoding = Text('本场编码 · ${codec?.label ?? '未上报'}');
    final legacy = !d.extendedProfiles;
    final advertised = displayModes(d.profileFormats)
        .where((m) => m.width > 320)
        .toList();
    final catalog = legacy
        ? legacyDisplayPresets.keys
              .where((m) => d.profileFormats == null || advertised.contains(m))
              .toList()
        : advertised;
    final mirror = macMirror ? displayModes(d.mirrorProfiles) : <DisplayMode>[];
    if ((!d.remoteProfiles || catalog.isEmpty) && mirror.isEmpty) {
      return [
        encoding,
        if (widget.renderInfo != null) Text(widget.renderInfo!()),
        const Text('主机未提供可切换的串流档位。'),
      ];
    }
    final native = d.nativeDisplaySize;
    final appliedMbps = (d.appliedRemoteProfile?['bitrate'] as num?)
        ?.toDouble();
    final hidpi = {
      if (native?['width'] is int && native?['height'] is int)
        (native!['width'] as int, native['height'] as int),
      if (native?['capture_sizes'] case final List sizes)
        for (final size in sizes.whereType<Map>())
          if (size['width'] is int && size['height'] is int)
            (size['width'] as int, size['height'] as int),
    };
    final modes = {...catalog, ...mirror}
        .where(
          (m) => switch (source) {
            _Source.common => const {
              (1280, 720),
              (1600, 900),
              (1920, 1080),
              (1920, 1200),
              (2560, 1440),
              (2560, 1600),
              (2880, 1800),
              (3440, 1440),
              (3840, 2160),
              (5120, 2880),
            }.contains((m.width, m.height)),
            _Source.viewer => (m.width, m.height) == viewerPixels,
            _Source.host => hidpi.contains((m.width, m.height)),
          },
        )
        .toList();
    final active = displayModes([d.appliedRemoteProfile]).firstOrNull;
    final selected = modes.contains(requested)
        ? requested!
        : modes.contains(active)
        ? active!
        : modes.where((m) => m.fps == 60).firstOrNull ?? modes.firstOrNull;
    final scale = native?['scale'];
    final density = scale is num && scale > 1 ? ' · HiDPI $scale×' : '';
    final nativeModes = catalog.where(
      (m) => m.width == native?['width'] && m.height == native?['height'],
    );
    final nativeMode =
        nativeModes.where((m) => m.fps == selected?.fps).firstOrNull ??
        nativeModes.where((m) => m.fps == 60).firstOrNull ??
        nativeModes.firstOrNull;
    Future<void> apply(DisplayMode mode) => _run(
      () => d.requestProfile(
        legacy
            ? {'preset': legacyDisplayPresets[mode]}
            : {
                'width': mode.width,
                'height': mode.height,
                'fps': mode.fps,
                if (d.manualBitrate && bitrateMbps > 0)
                  'bitrate': bitrateMbps * 1000000,
              },
      ),
    );
    return [
      encoding,
      if (widget.renderInfo != null) ...[
        Text(widget.renderInfo!(), style: const TextStyle(color: muted)),
        const SizedBox(height: 12),
      ],
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          for (final (group, label) in [
            (_Source.viewer, '主控端屏幕'),
            (_Source.host, '被控端 HiDPI'),
            (_Source.common, '常见尺寸'),
          ])
            ChoiceChip(
              label: Text(label),
              selected: source == group,
              onSelected: busy || d.awaitingProfile
                  ? null
                  : (_) => setState(() {
                      source = group;
                      requested = null;
                    }),
            ),
        ],
      ),
      const SizedBox(height: 12),
      if (source == _Source.viewer && viewerPixels != null)
        Text('会话窗口所在屏幕  ${viewerPixels!.$1} × ${viewerPixels!.$2}'),
      if (source == _Source.host && native != null) ...[
        Text('主机原生像素  ${native['width']} × ${native['height']}$density'),
        if (nativeMode != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('viewer-profile-native'),
              onPressed: busy || d.awaitingProfile
                  ? null
                  : () {
                      setState(() => requested = nativeMode);
                      apply(nativeMode);
                    },
              child: Text('使用原生像素 · ${nativeMode.fps} FPS'),
            ),
          )
        else
          const Text('本场未协商原生像素档位。', style: TextStyle(color: muted)),
        const SizedBox(height: 12),
      ],
      if (selected == null)
        Text(switch (source) {
          _Source.viewer => '主机未报告与当前观看屏幕相同的编码档位。',
          _Source.host => '主机未报告可用的 HiDPI 模式。',
          _Source.common => '本场没有协商常见分辨率。',
        })
      else ...[
        _modePicker(
          'viewer-profile',
          modes,
          selected,
          (m) => setState(() => requested = m),
        ),
        const SizedBox(height: 12),
        if (!legacy && d.manualBitrate)
          DropdownButtonFormField<int>(
            key: const Key('viewer-profile-bitrate'),
            initialValue: bitrateMbps,
            decoration: const InputDecoration(labelText: '目标码率'),
            items: [
              for (final b in [
                0,
                ...bitrates.where((b) => b * 1000000 <= d.maxProfileBitrate),
              ])
                DropdownMenuItem(
                  value: b,
                  child: Text(b == 0 ? '自动' : '$b Mbps'),
                ),
            ],
            onChanged: busy || d.awaitingProfile
                ? null
                : (b) => setState(() => bitrateMbps = b ?? 0),
          ),
        const SizedBox(height: 8),
        if (catalog.contains(selected))
          const Text(
            '串流缩放只调整发送的画面像素，主机桌面布局保持当前设置。',
            style: TextStyle(color: muted),
          ),
        if (catalog.contains(selected))
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              key: const Key('viewer-profile-apply'),
              onPressed: busy || d.awaitingProfile
                  ? null
                  : () => apply(selected),
              child: Text(d.awaitingProfile ? '等待主机确认…' : '请求切换画质'),
            ),
          ),
      ],
      if (selected == null &&
          source == _Source.viewer &&
          macMirror &&
          canList &&
          viewerPixels != null) ...[
        TextButton(
          onPressed: busy ? null : _checkNewScreen,
          child: const Text('检查主机是否支持此屏幕尺寸'),
        ),
        if (screenAvailability != null) Text(screenAvailability!),
      ],
      if (selected != null && mirror.contains(selected)) ...[
        const Text('镜像会调整主机桌面布局，断开后恢复。', style: TextStyle(color: muted)),
        if (!canVdd) const Text('需主机允许本场管理虚拟屏，并授予键鼠权限。'),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const Key('viewer-mirror-apply'),
            icon: const Icon(Icons.monitor_outlined),
            label: const Text('创建并切换主机镜像'),
            onPressed: !canVdd || busy || d.awaitingProfile
                ? null
                : () => _changeVdd(create: selected),
          ),
        ),
      ],
      if (macMirror && info?['leased_display_id'] is String)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('viewer-mirror-restore'),
            onPressed: canVdd && !busy
                ? () => _changeVdd(remove: info!['leased_display_id'] as String)
                : null,
            child: const Text('恢复主机原屏'),
          ),
        ),
      if (appliedMbps != null && d.appliedBitrateMode != null)
        Text(
          '主机目标码率 · ${d.appliedBitrateMode == 'manual' ? '手动' : '自动'} · ${(appliedMbps / 1000000).toStringAsFixed(1)} Mbps',
        ),
      if (d.profileSwitchError case final error?)
        Text(error, style: const TextStyle(color: danger)),
      if (active != null)
        Text('主机已应用 ${active.width} × ${active.height} · ${active.fps} FPS'),
    ];
  }

  List<Widget> _virtual() {
    final v = info;
    if (v == null) return [];
    final listed = displayModes(v['supported_modes']);
    final modes = macMirror
        ? listed.where(displayModes(d.mirrorProfiles).contains).toList()
        : listed;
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
      if (macMirror)
        Text('macOS 虚拟镜像 · ${v['configurable'] == true ? '可用' : '当前不可用'}')
      else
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
      if (!macMirror && v['installed'] != true) ...[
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
            if (mounted) {
              message(context, '已复制安装指南链接', kind: NoticeKind.success);
            }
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
                  (!macMirror && leased != null) ||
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
