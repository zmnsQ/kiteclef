import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../shell/android_glass.dart';
import '../shell/flat_art.dart' show KiteMark;
import 'editor.dart';
import 'gamepad.dart';
import 'layout.dart';
import 'touch.dart';

export 'editor.dart' show LoadConfig, SaveConfig;
export 'layout.dart' show LayoutBook;

typedef WorkbenchDispatch =
    Future<void> Function(String type, Map<String, dynamic> payload);

class WorkbenchSession {
  const WorkbenchSession({
    this.ready = false,
    this.waitingForVideo = false,
    this.textureId,
    this.width,
    this.height,
    this.status = '等待远端画面',
    this.path,
    this.encodeMs,
    this.rttMs,
    this.decodeMs,
    this.fps,
    this.bitrateMbps,
    this.capabilities = const {},
    this.displays = const {},
    this.sessionKey = '',
    this.microphone = false,
    this.mute = false,
    this.privacy = false,
    this.quality,
    this.targetFps,
    this.displayId,
  });
  final bool ready, waitingForVideo, microphone, mute, privacy;
  final int? textureId, targetFps;
  final num? width, height;
  final String status, sessionKey;
  final String? path, quality, displayId;
  final num? encodeMs, rttMs, decodeMs, fps, bitrateMbps;
  final Set<String> capabilities;
  final Map<String, String> displays;

  Size? get videoSize {
    final w = width, h = height;
    if (w == null ||
        h == null ||
        !w.isFinite ||
        !h.isFinite ||
        w <= 0 ||
        h <= 0) {
      return null;
    }
    return Size(w.toDouble(), h.toDouble());
  }
}

class StreamWorkbench extends StatefulWidget {
  const StreamWorkbench({
    super.key,
    required this.deviceName,
    this.practice = false,
    this.session = const WorkbenchSession(),
    this.onInput,
    this.onControl,
    this.sessionActions,
    this.loadConfig,
    this.saveConfig,
    this.loadLocalLayout,
    this.saveLocalLayout,
    this.video,
    this.onExit,
    this.onRetry,
    this.retryLabel = '重新连接',
  });
  final String deviceName;
  final bool practice;
  final WorkbenchSession session;
  final WorkbenchDispatch? onInput, onControl;
  final Widget? sessionActions;
  final LoadConfig? loadConfig;
  final SaveConfig? saveConfig;
  final Future<String?> Function()? loadLocalLayout;
  final Future<void> Function(String)? saveLocalLayout;
  final Widget? video;
  final VoidCallback? onExit, onRetry;
  final String retryLabel;
  @override
  State<StreamWorkbench> createState() => _WorkbenchState();
}

const _highlight = Color(0xffffb3a1), _stage = Color(0xff171719);

class _WorkbenchState extends State<StreamWorkbench>
    with WidgetsBindingObserver {
  late final touch = TouchSurface(_input);
  final pad = VirtualPad();
  final settingsChanges = ValueNotifier(0);
  Set<int> mapped = {};
  final overlayKeys = <String, int>{};
  final activeHid = <int>{};
  LayoutBook book = LayoutBook.initial;
  bool padShown = false, keysShown = false, hud = true, haptics = true;
  bool showStatus = true;
  Offset? toolsFraction;
  bool suspended = false, editorOpen = false;
  int practiceCount = 0, localVersion = 0;
  String lastAction = '';
  String? error;
  Future<void> inputQueue = Future.value();
  int inputEpoch = 0;
  WorkbenchSession get s => widget.session;
  bool allowed(String capability) =>
      s.ready && s.capabilities.contains(capability) && !suspended;
  bool get inputEnabled =>
      widget.practice || (allowed('input') && widget.onInput != null);
  bool canControl(String cap) =>
      !widget.practice && allowed(cap) && widget.onControl != null;

  bool get hasSettings =>
      inputEnabled ||
      widget.sessionActions != null ||
      s.capabilities.any(canControl);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
    _restore();
  }

  Future<void> _restore() async {
    final version = localVersion;
    try {
      final value = await widget.loadLocalLayout?.call();
      if (value != null && mounted && version == localVersion && !editorOpen) {
        final local = LayoutBook.decode(value);
        setState(() => book = local);
      }
    } catch (e) {
      _error(e);
    }
  }

  @override
  void didUpdateWidget(StreamWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) settingsChanges.value++;
    });
    if (oldWidget.session.sessionKey != s.sessionKey ||
        (oldWidget.session.ready && !s.ready) ||
        oldWidget.practice != widget.practice) {
      inputEpoch++;
      _clearLocal();
      touch.newSession();
    } else {
      final hadInput =
          oldWidget.session.ready &&
          oldWidget.session.capabilities.contains('input') &&
          oldWidget.onInput != null;
      if (hadInput && !inputEnabled) {
        inputEpoch++;
        touch.discardContacts();
        overlayKeys.clear();
        activeHid.clear();
        mapped = {};
        pad.clear();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      if (!suspended) _release();
      suspended = true;
    } else {
      suspended = false;
    }
  }

  void _clearLocal() {
    pad.clear();
    mapped = {};
    overlayKeys.clear();
    activeHid.clear();
  }

  void _release() {
    touch.reset();
    if (activeHid.isNotEmpty) {
      _input('input.state', {'keys': <int>[], 'buttons': <String>[]});
    }
    _clearLocal();
  }

  @override
  void dispose() {
    _release();
    WidgetsBinding.instance.removeObserver(this);
    settingsChanges.dispose();
    unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    super.dispose();
  }

  void _error(Object value) {
    if (!mounted) return;
    setState(() => error = value.toString());
  }

  void _enqueue(Future<void> Function() run) {
    final version = inputEpoch;
    inputQueue = inputQueue
        .then((_) async {
          if (version == inputEpoch) await run();
        })
        .catchError((Object issue) => _error(issue));
  }

  void _input(String type, Map<String, dynamic> data) {
    if (suspended || !inputEnabled) return;
    if (widget.practice) {
      practiceCount++;
      lastAction = switch (type) {
        'input.key' =>
          '键码 ${data['usage']} · ${data['down'] == true ? '按下' : '松开'}',
        'input.absolute' => '定位',
        'input.button' => '点按',
        'input.motion' => '移动',
        'input.wheel' => '滚动',
        _ => '释放',
      };
      return;
    }
    final sink = widget.onInput;
    if (sink != null) _enqueue(() => sink(type, data));
  }

  void _keys() {
    final next = {...overlayKeys.values, ...mapped};
    for (final usage in activeHid.difference(next)) {
      _input('input.key', {'usage': usage, 'down': false});
    }
    for (final usage in next.difference(activeHid)) {
      _input('input.key', {'usage': usage, 'down': true});
    }
    activeHid
      ..clear()
      ..addAll(next);
  }

  void _applyPad() {
    mapped = pad.mappedKeys;
    _keys();
    setState(() {});
  }

  void _tactile() {
    if (haptics) unawaited(HapticFeedback.selectionClick());
  }

  void _button(String id, bool down) {
    if (down) {
      pad.held.add(id);
      _tactile();
    } else {
      pad.held.remove(id);
    }
    _applyPad();
  }

  void _overlay(OverlayKey k, bool down) {
    if (down) {
      overlayKeys[k.id] = k.usage;
      _tactile();
    } else {
      overlayKeys.remove(k.id);
    }
    _keys();
    setState(() {});
  }

  Future<void> _control(
    String cap,
    String type,
    Map<String, dynamic> payload,
  ) async {
    if (!canControl(cap)) return;
    try {
      await widget.onControl!(type, payload);
    } catch (e) {
      _error(e);
    }
  }

  Future<void> _edit() async {
    _release();
    editorOpen = true;
    localVersion++;
    final result = await Navigator.of(context).push<LayoutBook>(
      MaterialPageRoute(
        builder: (_) => LayoutEditor(
          initial: book,
          loadConfig: widget.loadConfig,
          saveConfig: widget.saveConfig,
          saveLocal: widget.saveLocalLayout,
        ),
      ),
    );
    if (!mounted) return;
    editorOpen = false;
    if (result != null) {
      setState(() {
        book = result;
        keysShown = true;
        padShown = false;
      });
    }
  }

  Future<void> _clipboard() async {
    if (!canControl('clipboard.write')) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      final value = data?.text;
      if (value == null || value.isEmpty) {
        throw const FormatException('本机剪贴板没有文本');
      }
      if (value.runes.length > 2048) {
        throw const FormatException('剪贴板文本超过 2048 字符');
      }
      await _control('clipboard.write', 'clipboard.text', {'text': value});
    } catch (e) {
      _error(e);
    }
  }

  Widget _tool(
    IconData icon,
    String label,
    VoidCallback? action, {
    bool active = false,
  }) => IconButton(
    tooltip: label,
    visualDensity: VisualDensity.compact,
    onPressed: action,
    color: active ? _highlight : Colors.white,
    disabledColor: Colors.white24,
    icon: Icon(icon, size: 19),
  );
  Widget _glass(Widget child, {double radius = 30}) {
    if (androidGlassEnabled) {
      return AndroidGlassSurface(radius: radius, dark: true, child: child);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0xb028282c),
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: Colors.white.withValues(alpha: .16)),
          ),
          child: child,
        ),
      ),
    );
  }

  Future<void> _settings() async {
    _release();
    final result = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: androidGlassEnabled
          ? const Color(0xfff8f8fe)
          : const Color(0xfff8f5f2),
      builder: (context) => ListenableBuilder(
        listenable: settingsChanges,
        builder: (context, _) {
          void command(String cap, String type, Map<String, dynamic> p) {
            Navigator.pop(context);
            unawaited(_control(cap, type, p));
          }

          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .9,
              ),
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(22, 16, 22, 16),
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '会话设置',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭设置',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  if (!hasSettings) Text(s.ready ? '当前会话仅可观看' : s.status),
                  if (!widget.practice)
                    SwitchListTile(
                      key: const Key('mobile-status-toggle'),
                      secondary: const Icon(Icons.monitor_heart_outlined),
                      title: const Text('显示状态栏'),
                      subtitle: const Text('只显示连接指标，不拦截触控'),
                      value: showStatus,
                      onChanged: (value) {
                        setState(() => showStatus = value);
                        settingsChanges.value++;
                      },
                    ),
                  if (!widget.practice && inputEnabled) ...[
                    _OptionRow('触控方式', [
                      for (final (mode, label) in [
                        (TouchMode.direct, '直触'),
                        (TouchMode.pointer, '指针'),
                        (TouchMode.fps, 'FPS 视角锁定'),
                      ])
                        ChoiceChip(
                          label: Text(label),
                          selected: touch.mode == mode,
                          onSelected: (_) {
                            touch.reset();
                            setState(() => touch.mode = mode);
                            _tactile();
                            settingsChanges.value++;
                          },
                        ),
                    ]),
                    ListTile(
                      leading: const Icon(Icons.dashboard_customize_outlined),
                      title: const Text('编辑键位'),
                      onTap: () => Navigator.pop(context, 'edit'),
                    ),
                    SwitchListTile(
                      secondary: const Icon(Icons.keyboard_outlined),
                      title: const Text('虚拟键位'),
                      value: keysShown,
                      onChanged: (_) {
                        _toggleKeys();
                        settingsChanges.value++;
                      },
                    ),
                  ],

                  if (canControl('quality'))
                    _OptionRow('画质', [
                      for (final item in [
                        ('smooth', '流畅'),
                        ('hd', '高清'),
                        ('qhd', '超清'),
                        ('uhd', '原画'),
                      ])
                        ChoiceChip(
                          label: Text(item.$2),
                          selected: s.quality == item.$1,
                          onSelected: canControl('quality')
                              ? (_) => command(
                                  'quality',
                                  'media.profile.request',
                                  {'preset': item.$1},
                                )
                              : null,
                        ),
                    ]),
                  if (canControl('fps'))
                    _OptionRow('帧率', [
                      for (final rate in [30, 60, 90, 120, 144])
                        ChoiceChip(
                          label: Text('$rate'),
                          selected: s.targetFps == rate,
                          onSelected: canControl('fps')
                              ? (_) => command('fps', 'media.fps.set', {
                                  'fps': rate,
                                })
                              : null,
                        ),
                    ]),
                  if (canControl('display') && s.displays.isNotEmpty)
                    ListTile(
                      leading: const Icon(Icons.desktop_windows_outlined),
                      title: const Text('切换屏幕'),
                      subtitle: Text(s.displays[s.displayId] ?? '选择目标屏幕'),
                      trailing: PopupMenuButton<String>(
                        tooltip: '显示器',
                        onSelected: (id) => command(
                          'display',
                          'display.select',
                          {'display_id': id},
                        ),
                        itemBuilder: (_) => [
                          for (final d in s.displays.entries)
                            PopupMenuItem(value: d.key, child: Text(d.value)),
                        ],
                      ),
                    ),
                  for (final (cap, type, title, icon, enabled) in [
                    (
                      'microphone',
                      'microphone.set',
                      '麦克风',
                      Icons.mic_none_rounded,
                      s.microphone,
                    ),
                    (
                      'mute',
                      'mute.set',
                      '远端静音',
                      Icons.volume_off_outlined,
                      s.mute,
                    ),
                    (
                      'privacy',
                      'privacy.set',
                      '远端防窥黑屏',
                      Icons.visibility_off_outlined,
                      s.privacy,
                    ),
                  ])
                    if (canControl(cap))
                      SwitchListTile(
                        secondary: Icon(icon),
                        title: Text(title),
                        value: enabled,
                        onChanged: canControl(cap)
                            ? (v) => command(cap, type, {'enabled': v})
                            : null,
                      ),
                  if (canControl('clipboard.write'))
                    ListTile(
                      leading: const Icon(Icons.content_paste),
                      title: const Text('发送本机剪贴板'),
                      onTap: canControl('clipboard.write')
                          ? () {
                              Navigator.pop(context);
                              unawaited(_clipboard());
                            }
                          : null,
                    ),
                  if (widget.sessionActions != null) widget.sessionActions!,
                  if (inputEnabled)
                    StatefulBuilder(
                      builder: (_, refresh) => SwitchListTile(
                        secondary: const Icon(Icons.vibration),
                        title: const Text('触控反馈'),
                        value: haptics,
                        onChanged: (v) {
                          setState(() => haptics = v);
                          refresh(() {});
                        },
                      ),
                    ),
                  if (!widget.practice) ...[
                    const Divider(),
                    ListTile(
                      key: const Key('mobile-session-exit'),
                      leading: const Icon(Icons.call_end_rounded),
                      title: const Text('退出工作台'),
                      onTap: () => Navigator.pop(context, 'exit'),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
    if (!mounted) return;
    switch (result) {
      case 'edit':
        await _edit();
      case 'exit':
        if (widget.onExit case final exit?) {
          exit();
        } else {
          await Navigator.maybePop(context);
        }
    }
  }

  Widget _canvas() => LayoutBuilder(
    builder: (context, box) {
      final canTouch = widget.practice || (s.ready && !suspended);
      touch.size = Size(box.maxWidth, box.maxHeight);
      touch.video = widget.practice
          ? touch.size
          : s.videoSize ?? const Size(1920, 1080);
      final rect = touch.rect;
      Widget frame = widget.practice
          ? CustomPaint(painter: const _PracticeField())
          : widget.video ??
                (s.textureId != null
                    ? Texture(textureId: s.textureId!)
                    : Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.monitor_outlined,
                              color: Colors.white38,
                              size: 36,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              s.status,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ));
      return Listener(
        key: const Key('stream-surface'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (canTouch) touch.down(e.pointer, e.localPosition);
        },
        onPointerMove: (e) {
          if (canTouch) {
            touch.move(e.pointer, e.localPosition);
            setState(() {});
          }
        },
        onPointerUp: (e) {
          if (canTouch) {
            touch.up(e.pointer, e.localPosition);
            setState(() {});
          }
        },
        onPointerCancel: (e) {
          touch.up(e.pointer, e.localPosition, cancelled: true);
          setState(() {});
        },
        child: Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            Positioned.fromRect(
              rect: rect,
              child: IgnorePointer(child: frame),
            ),
            if ((s.waitingForVideo || widget.onRetry != null) &&
                !widget.practice)
              Center(
                child: _glass(
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        child: Text(
                          s.status,
                          style: const TextStyle(color: Colors.white),
                        ),
                      ),
                      if (widget.onRetry != null)
                        TextButton(
                          onPressed: widget.onRetry,
                          child: Text(widget.retryLabel),
                        ),
                    ],
                  ),
                ),
              ),
            if (inputEnabled && touch.mode == TouchMode.pointer)
              Positioned(
                left: rect.left + touch.cursor.dx * rect.width,
                top: rect.top + touch.cursor.dy * rect.height,
                child: const Icon(Icons.near_me, color: _highlight, size: 20),
              ),
            if (inputEnabled && touch.mode == TouchMode.fps)
              const Center(child: Icon(Icons.add, color: _highlight, size: 22)),
            if (widget.practice)
              Positioned(
                right: 18,
                bottom: 10,
                child: Text(
                  lastAction.isEmpty
                      ? (padShown ? '试试摇杆与按键' : '单指点按 · 双指滚动或缩放 · 双指轻点右键')
                      : '$lastAction · $practiceCount',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Colors.white60,
                    letterSpacing: .5,
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );

  Widget _deck() => LayoutBuilder(
    builder: (context, box) => Stack(
      children: [
        for (final k in book.active?.keys ?? <OverlayKey>[])
          Positioned(
            left: k.x * math.max(0, box.maxWidth - k.size),
            top: k.y * math.max(0, box.maxHeight - k.size),
            width: k.size,
            height: k.size,
            child: PadButton(
              key: ValueKey('overlay-${k.id}'),
              name: k.label,
              opacity: k.opacity,
              shape: k.shape,
              pressed: overlayKeys.containsKey(k.id),
              onChange: (down) => _overlay(k, down),
            ),
          ),
      ],
    ),
  );
  void _togglePad() {
    _release();
    setState(() {
      padShown = !padShown;
      keysShown = false;
    });
    _tactile();
  }

  void _toggleKeys() {
    _release();
    setState(() {
      keysShown = !keysShown;
      padShown = false;
    });
    _tactile();
  }

  Widget _practiceTop() => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Flexible(
        child: _glass(
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _tool(
                Icons.arrow_back_ios_new_rounded,
                '退出工作台',
                widget.onExit ?? () => Navigator.maybePop(context),
              ),
              if (hud) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.deviceName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Text(
                        '本地练习',
                        style: TextStyle(color: _highlight, fontSize: 10),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(width: 8),
      _glass(
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hud) _tool(Icons.tune_rounded, '会话设置', _settings),
            if (hud) _tool(Icons.dashboard_customize_outlined, '编辑键位', _edit),
            _tool(
              hud ? Icons.unfold_less_rounded : Icons.unfold_more_rounded,
              hud ? '收起面板' : '展开面板',
              () => setState(() => hud = !hud),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _remoteChrome() => LayoutBuilder(
    builder: (context, box) {
      const size = 48.0;
      const margin = 8.0;
      final travelX = math.max(0.0, box.maxWidth - size - margin * 2);
      final topInset = math.min(
        46.0,
        math.max(0.0, box.maxHeight - size - margin),
      );
      final travelY = math.max(0.0, box.maxHeight - topInset - size - margin);
      double x() => travelX * (toolsFraction?.dx ?? 1);
      double y() =>
          toolsFraction == null ? travelY * .45 : travelY * toolsFraction!.dy;
      return Stack(
        children: [
          if (showStatus)
            Positioned(
              left: margin,
              right: margin,
              top: 5,
              child: IgnorePointer(
                key: const Key('mobile-passive-status'),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: _glass(
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      child: s.ready
                          ? _StreamReadings(session: s)
                          : Text(
                              s.status,
                              style: const TextStyle(color: Colors.white),
                            ),
                    ),
                    radius: 12,
                  ),
                ),
              ),
            ),
          if (box.maxWidth >= size && box.maxHeight >= size)
            Positioned(
              left: margin + x(),
              top: topInset + y(),
              width: size,
              height: size,
              child: GestureDetector(
                key: const Key('mobile-floating-launcher'),
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (event) => setState(() {
                  toolsFraction = Offset(
                    travelX == 0
                        ? 0
                        : ((x() + event.delta.dx) / travelX)
                              .clamp(0.0, 1.0)
                              .toDouble(),
                    travelY == 0
                        ? 0
                        : ((y() + event.delta.dy) / travelY)
                              .clamp(0.0, 1.0)
                              .toDouble(),
                  );
                }),
                child: _floatingControl(),
              ),
            ),
        ],
      );
    },
  );

  Widget _floatingControl() {
    final button = IconButton(
      key: const Key('mobile-open-controls'),
      tooltip: '会话工具（可拖动）',
      onPressed: _settings,
      icon: const KiteMark(size: 30),
    );
    if (androidGlassEnabled) {
      return AndroidGlassSurface(
        radius: 26,
        dark: true,
        lens: true,
        child: Material(type: MaterialType.transparency, child: button),
      );
    }
    return Material(
      elevation: 4,
      shape: const CircleBorder(),
      color: const Color(0xe8242d3d),
      child: button,
    );
  }

  Widget _dock() => _glass(
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (mode, icon, name) in [
            (TouchMode.direct, Icons.touch_app_outlined, '直触模式'),
            (TouchMode.pointer, Icons.mouse_outlined, '指针模式'),
            (TouchMode.fps, Icons.center_focus_strong_outlined, 'FPS 视角锁定'),
          ])
            _tool(
              icon,
              name,
              inputEnabled
                  ? () {
                      touch.reset();
                      setState(() => touch.mode = mode);
                      _tactile();
                    }
                  : null,
              active: touch.mode == mode,
            ),
          Container(width: 1, height: 17, color: Colors.white24),
          const SizedBox(width: 4),
          if (widget.practice)
            _tool(
              Icons.sports_esports_outlined,
              '虚拟手柄',
              _togglePad,
              active: padShown,
            ),
          _tool(
            Icons.keyboard_outlined,
            '虚拟键位',
            inputEnabled ? _toggleKeys : null,
            active: keysShown,
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: _stage,
    body: Stack(
      children: [
        Positioned.fill(child: _canvas()),
        SafeArea(
          child: Stack(
            children: [
              if (padShown && widget.practice)
                Positioned.fill(
                  top: 50,
                  bottom: 48,
                  child: BackdropGroup(
                    child: GamepadOverlay(
                      pad: pad,
                      onButton: _button,
                      onStick: (left, p) {
                        if (left) {
                          pad.left = p;
                        } else {
                          pad.right = p;
                        }
                        _applyPad();
                      },
                    ),
                  ),
                ),
              if (keysShown && inputEnabled)
                Positioned.fill(top: 48, bottom: 48, child: _deck()),
              if (widget.practice)
                Positioned(left: 12, right: 12, top: 7, child: _practiceTop())
              else
                Positioned.fill(child: _remoteChrome()),
              if (widget.practice && hud && inputEnabled)
                Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 7),
                    child: _dock(),
                  ),
                ),
              if (hud && widget.practice && padShown)
                Positioned(
                  left: 18,
                  bottom: 8,
                  child: Text(
                    '键鼠映射',
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ),
              if (error != null)
                Align(
                  alignment: Alignment.center,
                  child: Material(
                    borderRadius: BorderRadius.circular(14),
                    child: InkWell(
                      onTap: () => setState(() => error = null),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Text(
                          '操作未完成 · $error   ×',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

class _StreamReadings extends StatelessWidget {
  const _StreamReadings({required this.session});
  final WorkbenchSession session;

  String _reading(num? value, String unit) {
    if (value == null || !value.isFinite || value < 0) return '—';
    if (unit == 'Mbps') {
      if (value > 0 && value < .01) return '<0.01 $unit';
      return '${value.toStringAsFixed(value < 1 ? 2 : 1)} $unit';
    }
    if (value > 0 && value < .1) return '<0.1 $unit';
    final text = value.toStringAsFixed(1);
    return '${text.endsWith('.0') ? text.substring(0, text.length - 2) : text} $unit';
  }

  @override
  Widget build(BuildContext context) {
    final s = session, size = s.videoSize;
    final path = switch (s.path?.toLowerCase()) {
      'lan' => 'LAN',
      'p2p' => 'P2P',
      'relay' => 'Relay',
      _ => '—',
    };
    final resolution = size == null
        ? '—'
        : '${size.width.round()}×${size.height.round()}';
    return DefaultTextStyle.merge(
      style: const TextStyle(
        color: Color(0xfff3e3dd),
        fontSize: 10.5,
        height: 1.3,
        fontFeatures: [ui.FontFeature.tabularFigures()],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            children: [
              Text('路径 $path'),
              Text('分辨率 $resolution'),
              Text('帧率 ${_reading(s.fps, 'FPS')}'),
              Text('码率 ${_reading(s.bitrateMbps, 'Mbps')}'),
            ],
          ),
          Wrap(
            spacing: 8,
            children: [
              Text('编码 ${_reading(s.encodeMs, 'ms')}'),
              Text('网络 RTT ${_reading(s.rttMs, 'ms')}'),
              Text('解码 ${_reading(s.decodeMs, 'ms')}'),
            ],
          ),
        ],
      ),
    );
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow(this.title, this.options);
  final String title;
  final List<Widget> options;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(5),
    child: Row(
      children: [
        SizedBox(width: 50, child: Text(title)),
        Expanded(child: Wrap(spacing: 8, children: options)),
      ],
    ),
  );
}

class _PracticeField extends CustomPainter {
  const _PracticeField();
  @override
  void paint(Canvas c, Size size) {
    final rect = Offset.zero & size;
    final center = rect.center;
    final p = Paint()
      ..shader = ui.Gradient.radial(
        center,
        size.longestSide * .67,
        const [Color(0xff3f3536), Color(0xff2c292e), Color(0xff17171b)],
        const [0, .58, 1],
      );
    c.drawRect(rect, p);
    p
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = .7
      ..color = const Color(0x287f8794);
    for (int row = -3; row < 28; row++) {
      final path = Path();
      for (double x = -8; x <= size.width + 8; x += 5) {
        final t = x / size.width;
        final y =
            size.height *
            (row * .051 +
                .074 * math.sin(t * 6 + row * .11) +
                .025 * math.cos(t * 14 + row * .09));
        if (x == -8) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      c.drawPath(path, p);
    }
    final rr = size.shortestSide * .16;
    p
      ..color = const Color(0x7ae6a99d)
      ..strokeWidth = 1;
    for (final f in [.48, .8, 1.0]) {
      c.drawCircle(center, rr * f, p);
    }
    for (var i = 0; i < 32; i++) {
      final angle = i * math.pi / 16,
          dir = Offset(math.cos(angle), math.sin(angle));
      c.drawLine(
        center + dir * rr,
        center + dir * (rr + (i % 4 == 0 ? 6 : 2)),
        p,
      );
    }
    p
      ..style = PaintingStyle.fill
      ..color = _highlight;
    c.drawCircle(center, 2.5, p);
  }

  @override
  bool shouldRepaint(_PracticeField old) => false;
}
