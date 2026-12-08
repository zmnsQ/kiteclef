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
  bool virtualControls = false,
}) => showDialog<void>(
  context: context,
  builder: (_) => ViewerDisplays(
    d,
    renderInfo: renderInfo,
    virtualControls: virtualControls,
  ),
);

class ViewerDisplays extends StatefulWidget {
  const ViewerDisplays(
    this.d, {
    this.renderInfo,
    this.virtualControls = false,
    super.key,
  });
  final bool virtualControls;
  final String Function()? renderInfo;
  final DeskController d;
  @override
  State<ViewerDisplays> createState() => _ViewerDisplaysState();
}

class _ViewerDisplaysState extends State<ViewerDisplays>
    with WidgetsBindingObserver {
  static const _screenChannel = MethodChannel(
    'dev.remotedesktop/session-window',
  );
  (int, int)? viewerPixels;
  static const bitrates = [3, 8, 14, 15, 30, 50, 80, 150];

  String _mbps(int bits) => bits % 1000000 == 0
      ? '${bits ~/ 1000000} Mbps'
      : '${bits / 1000000} Mbps';
  bool get canSetBitrate => d.extendedProfiles && d.manualBitrate;
  bool _validBitrate(int bits) =>
      canSetBitrate && bits >= 100000 && bits <= d.maxProfileBitrate;

  int screenRead = 0;
  int? get manualBits {
    final bits = d.appliedRemoteProfile?['bitrate'];
    return d.appliedBitrateMode == 'manual' &&
            bits is int &&
            _validBitrate(bits)
        ? bits
        : null;
  }

  DeskController get d => widget.d;
  late final String? sid = d.sid;
  late final String? peer = d.peer;
  bool busy = false, matchAspect = true;
  bool wasAuthorized = false;
  DisplayMode? virtualMode;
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
    d.addListener(_updated);
    if (canList) unawaited(_run(_list));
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
    final needsLoad = !wasAuthorized && authorized;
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

  Future<void> _changeVdd({
    DisplayMode? create,
    String? remove,
    bool automatic = false,
  }) async {
    if (!canVdd || busy) return;
    final previousBitrate = manualBits;
    if (create != null) {
      if (macMirror && !displayModes(d.mirrorProfiles).contains(create)) return;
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
          error = '主机当前不能创建所选虚拟屏。';
        } else if (!macMirror && snapshot['leased_display_id'] != null) {
          error = '请先在显示器管理中移除本场已创建的虚拟屏。';
        }
      });
      if (!mounted || !canVdd || error != null) return;
    }
    final confirmed =
        automatic ||
        await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: Text(
                  create != null
                      ? (macMirror ? '创建本场主机镜像？' : '创建本场虚拟屏？')
                      : '移除此虚拟屏？',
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
            ) ==
            true;
    if (!mounted || !canVdd || !confirmed) return;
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
          final applied = displayModes([r['profile']]).firstOrNull;
          if (r['selected'] != true || applied == null) {
            error = '主机尚未确认虚拟屏的采集分辨率。';
          } else {
            d.appliedRemoteProfile = Map<String, dynamic>.from(r['profile']);
            d.appliedBitrateMode = null;
            d.changed();
            d.alert(
              '已切换虚拟屏 · 串流 ${applied.width} × ${applied.height}',
              kind: NoticeKind.success,
            );
            if (d.manualBitrate && previousBitrate != null) {
              await d.requestProfile({
                'width': applied.width,
                'height': applied.height,
                'fps': applied.fps,
                'bitrate': previousBitrate,
              });
            }
          }
        }
      } else if (remove != null) {
        await d.active('virtual_display.remove', {
          'target': 'host',
          'display_id': remove,
        });
        if (mounted && live) {
          d.appliedRemoteProfile = null;
          d.appliedBitrateMode = null;
          d.changed();
        }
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

  List<DisplayMode> get _direct {
    if (!d.remoteProfiles) return const [];
    final codec =
        d.appliedRemoteProfile?['codec'] ?? d.negotiatedVideoFormat?['codec'];
    final formats = d.profileFormats;
    final compatible = d.extendedProfiles && codec is String
        ? formats
              ?.where((f) => f['codec'] == codec || f['codec'] == null)
              .toList()
        : formats;
    final reported = displayModes(compatible).where((m) => m.width > 320);
    if (d.extendedProfiles) {
      final screen = d.nativeDisplaySize;
      final width = screen?['width'], height = screen?['height'];
      final sizes = screen?['capture_sizes'];
      return reported.where((mode) {
        if (width is! int || height is! int) return true;
        if (mode.width > width || mode.height > height) return false;
        if (mode.width == width && mode.height == height) return true;
        return sizes is! List ||
            sizes.isEmpty ||
            sizes.whereType<Map>().any(
              (s) => s['width'] == mode.width && s['height'] == mode.height,
            );
      }).toList();
    }
    return legacyDisplayPresets.keys
        .where((m) => d.profileFormats == null || reported.contains(m))
        .toList();
  }

  List<DisplayMode> get _virtualFormats => macMirror
      ? displayModes(d.mirrorProfiles)
      : info?['configurable'] == true
      ? displayModes(info?['supported_modes'])
      : const [];

  DisplayMode? get _activeMode =>
      displayModes([d.appliedRemoteProfile]).firstOrNull ??
      displayModes([d.negotiatedVideoFormat]).firstOrNull;

  Future<void> _applyDirect(DisplayMode mode, int? bits) async {
    if (!live || d.awaitingProfile || !_direct.contains(mode)) return;
    if (bits != null && !_validBitrate(bits)) return;
    await _run(
      () => d.requestProfile(
        d.extendedProfiles
            ? {
                'width': mode.width,
                'height': mode.height,
                'fps': mode.fps,
                'bitrate': ?bits,
              }
            : {'preset': legacyDisplayPresets[mode]},
      ),
    );
  }

  List<Widget> _profile() {
    final direct = _direct, vdd = _virtualFormats, active = _activeMode;
    final native = d.nativeDisplaySize;
    final host = native?['width'] is int && native?['height'] is int
        ? (native!['width'] as int, native['height'] as int)
        : null;
    final hidpi = <(int, int)>{
      ?host,
      if (native?['capture_sizes'] case final List sizes)
        for (final s in sizes.whereType<Map>())
          if (s['width'] is int && s['height'] is int)
            (s['width'] as int, s['height'] as int),
    };
    const common = [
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
    ];
    final options = [...direct, ...vdd];
    final visibleSizes = {...hidpi, ?viewerPixels, ...common};
    final otherSizes = options
        .map((m) => (m.width, m.height))
        .toSet()
        .where((size) => !visibleSizes.contains(size));
    final directRates = active == null
        ? <DisplayMode>[]
        : direct
              .where(
                (m) => m.width == active.width && m.height == active.height,
              )
              .toList();
    final manualRates = <int>{
      for (final rate in bitrates)
        if (_validBitrate(rate * 1000000)) rate * 1000000,
      if (_validBitrate(d.maxProfileBitrate)) d.maxProfileBitrate,
      ?manualBits,
    }.toList()..sort();

    DisplayMode? best((int, int) size) {
      final directMatch = direct.where(
        (m) => m.width == size.$1 && m.height == size.$2,
      );
      final match = directMatch.isNotEmpty
          ? directMatch
          : vdd.where((m) => m.width == size.$1 && m.height == size.$2);
      return match.where((m) => m.fps == active?.fps).firstOrNull ??
          match.where((m) => m.fps == 60).firstOrNull ??
          match.where((m) => m.fps <= 60).lastOrNull ??
          match.firstOrNull;
    }

    final activeSize = active == null ? host : (active.width, active.height);
    final enabled = live && !busy && !d.awaitingProfile;
    final cbits = d.appliedRemoteProfile?['bitrate'];
    final currentBitrate = d.appliedBitrateMode == 'manual' && cbits is int
        ? _mbps(cbits)
        : d.appliedBitrateMode == 'auto'
        ? '自动'
        : '尚未确认';
    List<PopupMenuEntry<DisplayMode>> group(
      String label,
      Iterable<(int, int)> values,
    ) => [
      PopupMenuItem(
        enabled: false,
        height: 32,
        child: Text(label, style: const TextStyle(fontSize: 12, color: muted)),
      ),
      for (final size in values)
        if (best(size) case final mode?)
          PopupMenuItem(
            key: ValueKey('$label-${size.$1}-${size.$2}'),
            value: mode,
            enabled: direct.contains(mode) || canVdd,
            child: Text(
              '${streamSizeName(size)}${direct.contains(mode)
                  ? ''
                  : canVdd
                  ? ' · 虚拟屏'
                  : ' · 需主机授权'}',
            ),
          )
        else
          PopupMenuItem(
            enabled: false,
            child: Text('${streamSizeName(size)} · 不可用'),
          ),
    ];
    return [
      PopupMenuButton<DisplayMode>(
        key: const Key('viewer-profile-size'),
        enabled: enabled && options.isNotEmpty,
        tooltip: '选择串流分辨率',
        itemBuilder: (_) => [
          ...group('被控端屏幕', hidpi),
          ...group('主控端屏幕', [?viewerPixels]),
          ...group('常见尺寸', common.where((s) => best(s) != null)),
          if (otherSizes.isNotEmpty) ...group('其他可用尺寸', otherSizes),
        ],
        onSelected: (mode) async {
          if (!live || d.awaitingProfile) return;
          if (_direct.contains(mode)) {
            await _applyDirect(mode, manualBits);
          } else if (canVdd && _virtualFormats.contains(mode)) {
            await _changeVdd(create: mode, automatic: true);
          }
        },
        child: ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('串流分辨率'),
          subtitle: Text(
            activeSize == null
                ? '主机未上报'
                : '${activeSize.$1} × ${activeSize.$2}',
          ),
          trailing: const Icon(Icons.expand_more),
        ),
      ),
      PopupMenuButton<DisplayMode>(
        key: const Key('viewer-profile-fps'),
        enabled: enabled && directRates.any((mode) => mode != active),
        tooltip: '选择串流帧率',
        itemBuilder: (_) => [
          for (final mode in directRates)
            PopupMenuItem(
              value: mode,
              enabled: mode != active,
              child: Text('${mode.fps} FPS'),
            ),
        ],
        onSelected: (mode) async {
          final now = _activeMode;
          if (now == null ||
              mode.width != now.width ||
              mode.height != now.height) {
            return;
          }
          await _applyDirect(mode, manualBits);
        },
        child: ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('串流帧率'),
          subtitle: Text(active == null ? '主机未上报' : '${active.fps} FPS'),
          trailing: const Icon(Icons.expand_more),
        ),
      ),
      PopupMenuButton<int>(
        key: const Key('viewer-profile-bitrate'),
        enabled:
            enabled &&
            canSetBitrate &&
            active != null &&
            direct.contains(active),
        tooltip: '选择串流码率',
        itemBuilder: (_) => [
          const PopupMenuItem(value: 0, child: Text('自动')),
          for (final bits in manualRates)
            PopupMenuItem(value: bits, child: Text(_mbps(bits))),
        ],
        onSelected: (value) async {
          final mode = _activeMode;
          if (mode == null || !canSetBitrate) {
            return;
          }
          await _applyDirect(mode, value == 0 ? null : value);
        },
        child: ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('码率'),
          subtitle: Text(canSetBitrate ? currentBitrate : '由主机管理'),
          trailing: const Icon(Icons.expand_more),
        ),
      ),
      if (direct.isEmpty && vdd.isEmpty) const Text('主机未提供可切换的串流档位。'),
      if (d.awaitingProfile) const Text('等待主机确认…'),
      if (d.profileSwitchError case final e?)
        Text(e, style: const TextStyle(color: danger)),
      if (d.appliedRemoteProfile != null && active != null)
        Text('主机已应用 ${active.width} × ${active.height} · ${active.fps} FPS'),
      Text(
        '本场编码 · ${d.androidProjectionFrames ? 'JPEG 屏幕共享' : d.confirmedVideoCodec?.label ?? '未上报'}',
        style: const TextStyle(color: muted),
      ),
      if (widget.renderInfo != null)
        Text(widget.renderInfo!(), style: const TextStyle(color: muted)),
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
    title: Text(widget.virtualControls ? '主机虚拟屏' : '画质'),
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
              if (busy) const LinearProgressIndicator(minHeight: 2),
              ...(widget.virtualControls ? _virtual() : _profile()),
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
