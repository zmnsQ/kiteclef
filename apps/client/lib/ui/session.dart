import 'avinput.dart';
import 'desktop_tools.dart';
import 'device_session_tools.dart';
import 'ports.dart';
import 'peripherals.dart';
import 'session_tool.dart';
import 'session_metrics.dart';

import 'dart:async';
import 'dart:io';
import 'dart:ui' show FontFeature, ImageFilter, ViewFocusEvent, ViewFocusState;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart' show userActionError;
import '../rpc/windows_audio.dart';
import '../state/desk_controller.dart';
import '../state/session_clipboard.dart';
import 'design.dart';
import 'local_role.dart';
import 'viewer_display.dart';
import 'transfers.dart';

/// Translates a point through the same BoxFit.contain rectangle as the renderer.
/// A drag can continue to an edge when the captured pointer leaves the video.
Offset? displayPoint(
  Offset point,
  Size viewport,
  Size source, {
  bool clamp = false,
}) {
  if (viewport.isEmpty || source.isEmpty) return null;
  final size = applyBoxFit(BoxFit.contain, source, viewport).destination;
  final rect = Alignment.center.inscribe(size, Offset.zero & viewport);
  if (!clamp && !rect.contains(point)) return null;
  return Offset(
    ((point.dx - rect.left) / size.width).clamp(0.0, 1.0),
    ((point.dy - rect.top) / size.height).clamp(0.0, 1.0),
  );
}

class SessionPage extends StatefulWidget {
  const SessionPage(
    this.d, {
    super.key,
    this.onWorkspace,
    this.detached = false,
    this.onDecodedSize,
  });
  final bool detached;
  final void Function(String sid, int width, int height)? onDecodedSize;
  final VoidCallback? onWorkspace;
  final DeskController d;
  @override
  State<SessionPage> createState() => _SessionState();
}

class _SessionState extends State<SessionPage> with WidgetsBindingObserver {
  final focus = FocusNode(debugLabel: 'Remote input');
  final keys = <int>{}, buttons = <String>{};
  double x = 0, y = 0;
  Timer? motion, metricsTimer, hudTimer;
  late final SessionClipboard clipboard;
  bool hudOpen = true, hudHovered = false;
  final canvasKey = GlobalKey();
  Offset? pendingPoint;
  Offset scrollRemainder = Offset.zero;
  Map<String, dynamic> nativeStats = {};
  String? nativeStatsSession;
  bool relative = false, polling = false;

  bool captured = false;
  String? drawer;
  final editor = TextEditingController();
  StreamSubscription<Uint8List>? sound;
  WindowsAudioOutput? windowsAudio;
  String? audioSession;
  static const audio = MethodChannel('dev.remotedesktop/audio');
  static const preferences = MethodChannel('dev.remotedesktop/preferences');
  late final bool ownsWindowDrag = Platform.isMacOS && !d.isSessionHost;
  void _windowDrag(bool enabled) {
    if (ownsWindowDrag) {
      unawaited(
        preferences
            .invokeMethod<void>('setWindowDrag', {'enabled': enabled})
            .catchError((Object _) {}),
      );
    }
  }

  static const masks = {
    kPrimaryMouseButton: 'left',
    kSecondaryMouseButton: 'right',
    kMiddleMouseButton: 'middle',
    kBackMouseButton: 'back',
    kForwardMouseButton: 'forward',
  };
  DeskController get d => widget.d;
  bool get viewerMuted => d.viewerMuted;
  bool get canInput =>
      !d.isSessionHost &&
      d.ready &&
      d.scopes.contains('input') &&
      d.inputDegradedReason == null;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (d.openFilesOnConnect) {
      drawer = '文件';
      d.openFilesOnConnect = false;
    }
    scheduleHide();
    if (!widget.detached) _windowDrag(false);
    focus.addListener(_focusChanged);
    clipboard = SessionClipboard(d);
    d.addListener(_permissionsChanged);
    _openPendingTool();
    if (d.nativeMedia != null) {
      unawaited(d.nativeMedia!.setMuted(viewerMuted).catchError((Object _) {}));
      metricsTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => pollMetrics(),
      );
    }
    if (Platform.isMacOS && !d.isSessionHost) {
      sound = d.sound.stream.listen((bytes) {
        if (viewerMuted) return;
        unawaited(
          audio.invokeMethod<void>('pcm', bytes).catchError((Object _) {}),
        );
      });
    } else if (Platform.isWindows && !d.isSessionHost) {
      sound = d.sound.stream.listen((bytes) => windowsAudio?.add(bytes));
      _syncWindowsAudio();
    }
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (widget.detached &&
        event.viewId == View.of(context).viewId &&
        event.state == ViewFocusState.unfocused) {
      release();
      focus.unfocus();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) release();
  }

  @override
  void dispose() {
    d.removeListener(_permissionsChanged);
    if (!widget.detached) _windowDrag(true);
    release(update: false);
    motion?.cancel();
    hudTimer?.cancel();
    clipboard.dispose();
    metricsTimer?.cancel();
    sound?.cancel();
    _stopWindowsAudio();
    if (Platform.isMacOS) {
      unawaited(audio.invokeMethod<void>('stop').catchError((Object _) {}));
    }
    WidgetsBinding.instance.removeObserver(this);
    focus.removeListener(_focusChanged);
    focus.dispose();
    editor.dispose();
    super.dispose();
  }

  void _openPendingTool() {
    final tool = d.openToolOnConnect;
    if (d.ready && !d.isSessionHost && tool != null) {
      d.openToolOnConnect = null;
      final sid = d.sid;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && d.ready && d.sid == sid) {
          if (d.peer case final String peer) {
            unawaited(openDeviceSessionTool(context, d, peer, tool));
          }
        }
      });
    }
  }

  void _permissionsChanged() {
    if (Platform.isWindows) _syncWindowsAudio();
    _openPendingTool();
    if (!canInput && (captured || keys.isNotEmpty || buttons.isNotEmpty)) {
      release();
    }
  }

  void _syncWindowsAudio() {
    final sid = d.ready && !d.isSessionHost && d.scopes.contains('audio')
        ? d.sid
        : null;
    if (sid == audioSession) return;
    _stopWindowsAudio();
    if (sid != null) {
      final output = WindowsAudioOutput(sid);
      windowsAudio = output;
      audioSession = sid;
      unawaited(
        output.start(muted: viewerMuted).catchError((Object _) {
          if (mounted && identical(windowsAudio, output)) {
            d.alert('无法播放远端声音，请检查本机音频输出设备。', kind: NoticeKind.error);
          }
        }),
      );
    }
  }

  void _stopWindowsAudio() {
    final old = windowsAudio;
    windowsAudio = null;
    audioSession = null;
    if (old != null) unawaited(old.stop().catchError((Object _) {}));
  }

  void _focusChanged() {
    if (!focus.hasFocus) release();
  }

  void release({bool update = true}) {
    if (!captured && keys.isEmpty && buttons.isEmpty) return;
    captured = false;
    keys.clear();
    buttons.clear();
    motion?.cancel();
    motion = null;
    pendingPoint = null;
    scrollRemainder = Offset.zero;
    if (canInput) sendInput('input.state', {'keys': [], 'buttons': []});
    if (update && mounted) setState(() {});
  }

  void sendInput(String method, Map<String, dynamic> p) {
    unawaited(
      d.active(method, p).catchError((Object e) {
        if (d.ready) d.alert(userActionError(e), kind: NoticeKind.error);
        return <String, dynamic>{};
      }),
    );
  }

  KeyEventResult onKey(FocusNode _, KeyEvent e) {
    if (!captured || !canInput) return KeyEventResult.ignored;
    if (e.physicalKey == PhysicalKeyboardKey.f8) {
      release();
      return KeyEventResult.handled;
    }
    final hid = e.physicalKey.usbHidUsage;
    if (hid >> 16 != 7 || (hid & 0xffff) > 255) return KeyEventResult.ignored;
    final usage = hid & 255;
    final down = e is! KeyUpEvent;
    if (down ? keys.add(usage) : keys.remove(usage)) {
      sendInput('input.key', {'usage': usage, 'down': down});
    }
    return KeyEventResult.handled;
  }

  void pointerButtons(int value) {
    if (!captured || !canInput) return;
    for (final entry in masks.entries) {
      final down = value & entry.key != 0;
      if (down ? buttons.add(entry.value) : buttons.remove(entry.value)) {
        sendInput('input.button', {'button': entry.value, 'down': down});
      }
    }
  }

  Future<void> pollMetrics() async {
    if (polling || !d.ready) return;
    polling = true;
    final sid = d.sid;
    try {
      final stats = await d.nativeMedia?.stats();
      if (mounted && d.sid == sid && stats != null) {
        setState(() {
          nativeStatsSession = sid;
          nativeStats = stats;
        });
        final width = stats['width'], height = stats['height'];
        if (sid != null && usingTexture && width is int && height is int) {
          widget.onDecodedSize?.call(sid, width, height);
        }
      }
    } on PlatformException {
      if (mounted && nativeStats.isNotEmpty) setState(() => nativeStats = {});
    } finally {
      polling = false;
    }
  }

  Future<void> toggleViewerAudio() async {
    final mute = !viewerMuted;
    await d.nativeMedia?.setMuted(mute);
    await windowsAudio?.setMuted(mute);
    if (mute && Platform.isMacOS) {
      await audio.invokeMethod<void>('stop').catchError((Object _) {});
    }
    if (mounted) setState(() => d.viewerMuted = mute);
  }

  bool get usingTexture =>
      d.ready &&
      d.nativeVideoActive != false &&
      nativeStatsSession == d.sid &&
      nativeStats['video_connected'] == true &&
      (nativeStats['decoded_frames'] ?? 0) > 0;
  Size get videoSize {
    final video = d.stats['video'] ?? {};
    final native = usingTexture;
    final w =
        (native ? nativeStats['width'] : null) ??
        video['width'] ??
        d.preview.value?.width;
    final h =
        (native ? nativeStats['height'] : null) ??
        video['height'] ??
        d.preview.value?.height;
    return w is num && h is num && w > 0 && h > 0
        ? Size(w.toDouble(), h.toDouble())
        : Size.zero;
  }

  String _renderInfo() {
    if (!mounted) return '画面已关闭';
    final texture = usingTexture;
    final preview = d.preview.value;
    if (!texture && (preview == null || preview.sid != d.sid)) return '正在等待首帧';
    final width = texture ? nativeStats['width'] : preview!.width;
    final height = texture ? nativeStats['height'] : preview!.height;
    final path = texture
        ? '原生纹理'
        : d.androidProjectionFrames
        ? '安卓屏幕共享 · JPEG'
        : 'JPEG 兼容预览';
    if (width is! int || height is! int || width <= 0 || height <= 0) {
      return path;
    }
    final decoder = texture ? VideoCodec.fromWire(nativeStats['codec']) : null;
    final raster =
        '$path · $width × $height${decoder == null ? '' : ' · 解码 ${decoder.label}'}';
    final box = canvasKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || box.size.isEmpty) return raster;
    final painted = applyBoxFit(
      BoxFit.contain,
      Size(width.toDouble(), height.toDouble()),
      box.size,
    ).destination;
    final scale = painted.width * View.of(context).devicePixelRatio / width;
    return '$raster · 显示比例 ${(scale * 100).round()}%';
  }

  Offset? videoPoint(Offset point, {bool clamp = false}) {
    final box = canvasKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return displayPoint(point, box.size, videoSize, clamp: clamp);
  }

  void flushMove() {
    motion?.cancel();
    motion = null;
    if (!canInput || !captured) return;
    if (relative) {
      sendInput('input.motion', {'x_total': x.round(), 'y_total': y.round()});
    } else if (pendingPoint case final Offset point) {
      sendInput('input.absolute', {'x': point.dx, 'y': point.dy});
      pendingPoint = null;
    }
  }

  void move(PointerEvent e) {
    if (!captured || !canInput) return;
    if (relative) {
      x += e.delta.dx;
      y += e.delta.dy;
    } else {
      pendingPoint = videoPoint(e.localPosition, clamp: buttons.isNotEmpty);
      if (pendingPoint == null) return;
    }
    motion ??= Timer(const Duration(milliseconds: 16), flushMove);
  }

  void wheel(PointerSignalEvent e) {
    if (e is PointerScrollEvent) scrollAt(e.localPosition, e.scrollDelta);
  }

  void scrollAt(Offset position, Offset delta) {
    if (!canInput || delta == Offset.zero) return;
    if (!captured) {
      if (videoPoint(position) == null) return;
      focus.requestFocus();
      setState(() => captured = true);
    }
    if (!relative) {
      pendingPoint = videoPoint(position);
      if (pendingPoint == null) return;
      flushMove();
    }
    final lines = scrollRemainder + delta / 20;
    final dx = lines.dx.truncate(), dy = lines.dy.truncate();
    scrollRemainder = lines - Offset(dx.toDouble(), dy.toDouble());
    if (dx != 0 || dy != 0) {
      sendInput('input.wheel', {
        'dx': dx.clamp(-120, 120),
        'dy': dy.clamp(-120, 120),
      });
    }
  }

  void open(String which) {
    release();
    setState(() => drawer = drawer == which ? null : which);
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      ListenableBuilder(
        listenable: d,
        builder: (context, _) => d.showInputDegradedNotice
            ? Material(
                color: panel,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  decoration: const BoxDecoration(
                    border: Border(bottom: BorderSide(color: line)),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.visibility_outlined,
                        color: primaryInk,
                        size: 18,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Semantics(
                          liveRegion: true,
                          child: const Text(
                            '被控端未开启辅助功能权限，当前仅可观看；在被控端授权后即可控制键鼠',
                            style: TextStyle(color: ink, fontSize: 13),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭仅观看提示',
                        onPressed: d.dismissInputDegradedNotice,
                        icon: const Icon(Icons.close, size: 18),
                      ),
                    ],
                  ),
                ),
              )
            : const SizedBox.shrink(),
      ),
      Expanded(child: _remoteSurface(context)),
    ],
  );

  Widget _remoteSurface(BuildContext context) {
    final metrics = SessionMetrics.from(
      d.ready ? d.stats : {},
      d.ready ? d.path : {},
      native: usingTexture ? nativeStats : null,
    );
    return ColoredBox(
      color: const Color(0xff07080c),
      child: Stack(
        children: [
          Positioned.fill(
            child: Focus(
              focusNode: focus,
              onKeyEvent: onKey,
              child: Listener(
                key: canvasKey,
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) {
                  if (!canInput) return;
                  pendingPoint = videoPoint(e.localPosition);
                  if (pendingPoint == null) return;
                  focus.requestFocus();
                  setState(() => captured = true);
                  if (!relative) flushMove();
                  pointerButtons(e.buttons);
                },
                onPointerUp: (e) {
                  if (!relative) {
                    pendingPoint = videoPoint(e.localPosition, clamp: true);
                  }
                  flushMove();
                  pointerButtons(e.buttons);
                },
                onPointerCancel: (_) => release(),
                onPointerHover: move,
                onPointerSignal: wheel,
                onPointerPanZoomUpdate: (e) {
                  scrollAt(e.localPosition, -e.localPanDelta);
                },
                onPointerMove: (e) {
                  move(e);
                  if (masks.entries.any(
                    (m) =>
                        (e.buttons & m.key != 0) != buttons.contains(m.value),
                  )) {
                    flushMove();
                    pointerButtons(e.buttons);
                  }
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (d.nativeMedia case final media?)
                      FittedBox(
                        fit: BoxFit.contain,
                        child: SizedBox(
                          width: videoSize.isEmpty ? 16 : videoSize.width,
                          height: videoSize.isEmpty ? 9 : videoSize.height,
                          child: Texture(
                            textureId: media.textureId,
                            filterQuality: FilterQuality.medium,
                          ),
                        ),
                      ),
                    if (!usingTexture)
                      ValueListenableBuilder<Preview?>(
                        valueListenable: d.preview,
                        builder: (_, p, _) =>
                            p == null || p.sid != d.sid || !d.ready
                            ? _AwaitingFrame(
                                key: ValueKey((d.sid, d.ready)),
                                connected: d.ready,
                                mobilePlatform: d.viewingMobile
                                    ? d.viewingPlatform
                                    : null,
                                onDisconnect: () =>
                                    action(context, d.disconnect),
                              )
                            : PresentedFrame(
                                key: ValueKey(p.sid),
                                preview: p,
                                report: () {
                                  if (d.sid == p.sid && d.ready) {
                                    unawaited(
                                      d
                                          .active('preview.presented', {
                                            'frame_id': p.id,
                                          })
                                          .catchError(
                                            (Object _) => <String, dynamic>{},
                                          ),
                                    );
                                  }
                                },
                              ),
                      ),
                  ],
                ),
              ),
            ),
          ),

          Positioned(
            top: 10,
            left: 10,
            right: 10,
            child: Align(
              alignment: Alignment.topCenter,
              child: Theme(
                data: deskTheme().copyWith(
                  iconButtonTheme: IconButtonThemeData(
                    style: ButtonStyle(
                      foregroundColor: WidgetStateProperty.resolveWith(
                        (states) => states.contains(WidgetState.disabled)
                            ? const Color(0xff98a2b3)
                            : states.contains(WidgetState.selected)
                            ? primary
                            : const Color(0xff344054),
                      ),
                    ),
                  ),
                  textButtonTheme: TextButtonThemeData(
                    style: TextButton.styleFrom(foregroundColor: ink),
                  ),
                ),
                child: MouseRegion(
                  onEnter: (_) {
                    hudHovered = true;
                    expandHud();
                  },
                  onExit: (_) {
                    hudHovered = false;
                    scheduleHide();
                  },
                  child: _HudSurface(
                    expanded: hudOpen,
                    child: Wrap(
                      spacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      alignment: WrapAlignment.center,
                      children: [
                        TextButton.icon(
                          key: const Key('hud-toggle'),
                          onPressed: () {
                            setState(() => hudOpen = !hudOpen);
                            if (hudOpen) scheduleHide();
                          },
                          icon: Icon(
                            Icons.circle,
                            size: 8,
                            color: metrics.route == 'Relay'
                                ? const Color(0xfff79009)
                                : onlineDot,
                          ),
                          label: Text(
                            hudOpen
                                ? metrics.route
                                : '${metrics.route}  ·  ${metrics.network}  ·  ${metrics.fps}',
                          ),
                        ),
                        if (hudOpen &&
                            d.ready &&
                            !d.isSessionHost &&
                            !d.viewingMobile &&
                            d.scopes.contains('view'))
                          TextButton.icon(
                            key: const Key('session-display'),
                            icon: const Icon(Icons.tune_rounded, size: 15),
                            label: const Text('画质'),
                            onPressed: () {
                              release();
                              showViewerDisplays(
                                context,
                                d,
                                renderInfo: _renderInfo,
                              );
                            },
                          ),
                        if (hudOpen) ...[
                          if (widget.onWorkspace != null && d.sid != null)
                            IconButton(
                              tooltip: '返回设备工作台',
                              key: const Key('session-workspace'),
                              icon: const Icon(Icons.dashboard_outlined),
                              onPressed: () {
                                release();
                                widget.onWorkspace!();
                              },
                            ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Wrap(
                              key: const Key('hud-metrics'),
                              alignment: WrapAlignment.center,
                              spacing: 10,
                              children: [
                                for (final (label, value) in [
                                  ('编码', metrics.encode),
                                  ('网络', metrics.network),
                                  ('解码', metrics.decode),
                                  ('帧率', metrics.fps),
                                  ('分辨率', metrics.resolution),
                                ])
                                  SizedBox(
                                    width: label == '分辨率' ? 118 : 85,
                                    child: Text.rich(
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      TextSpan(
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: ink,
                                          fontFeatures: [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                        children: [
                                          TextSpan(
                                            text: '$label ',
                                            style: const TextStyle(
                                              color: faint,
                                            ),
                                          ),
                                          TextSpan(text: value),
                                        ],
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (d.config.bidirectional)
                            IconButton(
                              key: const Key('session-incoming-switch'),
                              tooltip: d.allowIncoming ? '关闭本机被控' : '允许本机被控',
                              isSelected: d.allowIncoming,
                              icon: const Icon(Icons.phonelink_lock_outlined),
                              onPressed: d.changingIncoming
                                  ? null
                                  : () => action(context, () async {
                                      await selectRole(
                                        context,
                                        d,
                                        !d.allowIncoming,
                                      );
                                    }),
                            ),
                          if (!d.isSessionHost &&
                              d.ready &&
                              d.scopes.contains('audio'))
                            IconButton(
                              tooltip: viewerMuted ? '恢复主控端播放' : '静音主控端播放',
                              isSelected: viewerMuted,
                              onPressed: () =>
                                  action(context, toggleViewerAudio),
                              icon: Icon(
                                viewerMuted
                                    ? Icons.volume_off
                                    : Icons.volume_up,
                              ),
                            ),

                          if (canInput)
                            IconButton(
                              tooltip: relative ? '切换绝对定位' : '切换相对鼠标',
                              isSelected: relative,
                              icon: const Icon(Icons.mouse_outlined),
                              onPressed: () {
                                release();
                                setState(() => relative = !relative);
                              },
                            ),
                          if (d.sessionExtensions.contains('avinput'))
                            IconButton(
                              tooltip: '麦克风',
                              icon: Icon(
                                d.micStatus['enabled'] == true
                                    ? Icons.mic
                                    : Icons.mic_none,
                              ),
                              onPressed: () => showSessionTool(
                                context,
                                d,
                                '麦克风',
                                (_) => SingleChildScrollView(
                                  padding: const EdgeInsets.all(20),
                                  child: MicControls(d),
                                ),
                              ),
                            ),
                          if (d.ready && !d.viewingMobile)
                            PopupMenuButton<String>(
                              tooltip: '终端与融合桌面',
                              icon: const Icon(Icons.space_dashboard_outlined),
                              onSelected: (tool) {
                                release();
                                unawaited(openDesktopTool(context, d, tool));
                              },
                              itemBuilder: (_) => [
                                for (final tool in ['terminal', 'seamless'])
                                  PopupMenuItem(
                                    value: tool,
                                    child: Row(
                                      children: [
                                        if (tool == 'terminal')
                                          const StudioGraphic(
                                            'terminal',
                                            size: 19,
                                            fallback: Icons.terminal,
                                          )
                                        else
                                          const Icon(
                                            Icons.filter_none,
                                            size: 17,
                                          ),
                                        const SizedBox(width: 8),
                                        Text(nameFor(tool)),
                                        if (!d.scopes.contains(tool))
                                          const Padding(
                                            padding: EdgeInsets.only(left: 8),
                                            child: Icon(
                                              Icons.lock_outline,
                                              size: 14,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          if (d.sessionExtensions.contains('ports') ||
                              d.sessionExtensions.contains('usb'))
                            PopupMenuButton<String>(
                              tooltip: '端口与外设',
                              icon: const Icon(Icons.usb),
                              onSelected: (value) => showSessionTool(
                                context,
                                d,
                                value,
                                (_) => value == '端口映射'
                                    ? PortsPage(d)
                                    : PeripheralsPage(d),
                              ),
                              itemBuilder: (_) => [
                                if (d.sessionExtensions.contains('ports'))
                                  const PopupMenuItem(
                                    value: '端口映射',
                                    child: Text('端口映射'),
                                  ),
                                if (d.sessionExtensions.contains('usb'))
                                  const PopupMenuItem(
                                    value: '外设管理',
                                    child: Text('外设管理'),
                                  ),
                              ],
                            ),
                          if (!d.viewingMobile)
                            IconButton(
                              tooltip: '剪贴板',
                              icon: const Icon(Icons.content_paste_outlined),
                              onPressed: d.ready ? () => open('剪贴板') : null,
                            ),
                          if (!d.viewingMobile)
                            IconButton(
                              tooltip: '文件',
                              icon: const Icon(Icons.folder_open_outlined),
                              onPressed: d.ready ? () => open('文件') : null,
                            ),
                          IconButton(
                            tooltip: '连接信息',
                            icon: const Icon(Icons.network_check),
                            onPressed: () => open('连接信息'),
                          ),
                          IconButton(
                            key: const Key('disconnect'),
                            tooltip: '断开远程连接',
                            color: danger,
                            icon: const Icon(Icons.call_end_rounded),
                            onPressed: d.sid == null
                                ? null
                                : () => action(context, d.disconnect),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (drawer != null)
            Positioned(
              top: 75,
              right: 12,
              bottom: 12,
              width: (MediaQuery.sizeOf(context).width - 32)
                  .clamp(260.0, 350.0)
                  .toDouble(),
              child: switch (drawer) {
                '剪贴板' => clipboardPanel(),
                '文件' => filePanel(),
                _ => toolPanel('连接信息', [
                  if (d.remoteVirtualDisplay && d.ready && !d.isSessionHost)
                    ListTile(
                      title: const Text('主机虚拟屏'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () {
                        release();
                        showViewerDisplays(context, d, virtualControls: true);
                      },
                    ),
                  ListTile(
                    title: const Text('采集交付'),
                    subtitle: Text(metrics.capture),
                  ),
                  ListTile(
                    title: const Text('会话加密'),
                    subtitle: Text(d.proof.isEmpty ? '正在验证' : '端到端加密已核验'),
                  ),
                  ListTile(
                    title: const Text('网络路径'),
                    subtitle: Text(
                      [
                        metrics.route,
                        d.path['local_type'],
                        d.path['remote_type'],
                      ].whereType<String>().join(' · '),
                    ),
                  ),
                  ListTile(
                    title: const Text('解码 / 实际纹理呈现'),
                    subtitle: Text(
                      "${d.stats['video']?['fps'] ?? '—'} / ${usingTexture ? (nativeStats['render_fps'] as num?)?.toStringAsFixed(1) ?? '—' : '—'} FPS",
                    ),
                  ),
                  ListTile(
                    title: const Text('接收码率'),
                    subtitle: Text(
                      d.stats['video']?['payload_bps'] is num
                          ? "${(d.stats['video']['payload_bps'] as num) ~/ 1000} kbps"
                          : '—',
                    ),
                  ),
                  ListTile(
                    title: const Text('已解码帧'),
                    subtitle: Text(
                      "${nativeStats['decoded_frames'] ?? d.stats['video']?['frames'] ?? '—'}",
                    ),
                  ),
                ]),
              },
            ),
        ],
      ),
    );
  }

  void expandHud() {
    hudTimer?.cancel();
    if (!hudOpen) setState(() => hudOpen = true);
  }

  void scheduleHide() {
    hudTimer?.cancel();
    hudTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !hudHovered && drawer == null) {
        setState(() => hudOpen = false);
      }
    });
  }

  Widget toolPanel(String title, List<Widget> items) => Surface(
    Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: TitleText(title, size: 17)),
            IconButton(
              tooltip: '关闭面板',
              onPressed: () => open(title),
              icon: const Icon(Icons.close, size: 17),
            ),
          ],
        ),
        const Divider(),
        Expanded(child: ListView(children: items)),
      ],
    ),
    padding: const EdgeInsets.all(13),
  );
  Widget clipboardPanel() => toolPanel('剪贴板', [
    SwitchListTile.adaptive(
      contentPadding: EdgeInsets.zero,
      title: const Text('同步系统剪贴板', style: TextStyle(fontSize: 13)),
      value: d.clipboardSync,
      onChanged:
          (!d.canSend('clipboard') &&
              !d.scopes.any((s) => s.startsWith('clipboard.')))
          ? null
          : (v) {
              d.clipboardSync = v;
              d.changed();
            },
    ),
    TextField(
      controller: editor,
      maxLines: 3,
      maxLength: 2048,
      decoration: const InputDecoration(hintText: '输入发送给对端的文本'),
    ),
    FilledButton(
      onPressed: d.canSend('clipboard')
          ? () => action(context, () => d.clipboard(editor.text))
          : null,
      child: const Text('发送文本'),
    ),
    const SizedBox(height: 18),
    const Text('最近记录', style: TextStyle(color: muted, fontSize: 12)),
    for (final c in d.clips)
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(c['text'], maxLines: 3, overflow: TextOverflow.ellipsis),
        subtitle: Text(c['inbound'] ? '已接收' : '已发送'),
        trailing: IconButton(
          tooltip: '复制文本',
          onPressed: () => Clipboard.setData(ClipboardData(text: c['text'])),
          icon: const Icon(Icons.copy, size: 15),
        ),
      ),
  ]);
  Widget filePanel() => toolPanel('文件', [
    OutlinedButton.icon(
      icon: const Icon(Icons.open_in_new, size: 16),
      label: const Text('打开传输中心'),
      onPressed: () => showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          child: SizedBox(
            width: 900,
            height: 540,
            child: Column(
              children: [
                Align(
                  alignment: Alignment.centerRight,
                  child: IconButton(
                    tooltip: '关闭传输中心',
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close),
                  ),
                ),
                Expanded(
                  child: ListenableBuilder(
                    listenable: d,
                    builder: (_, _) => TransfersPage(d),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),

    FilledButton.icon(
      onPressed: d.canSend('file')
          ? () => action(context, () async {
              final sid = d.sid;
              final f = await openFile();
              if (f != null && d.sid == sid) await d.sendFile(f.path);
            })
          : null,
      icon: const Icon(Icons.upload_file, size: 17),
      label: const Text('选择文件发送'),
    ),
    const SizedBox(height: 16),
    if (d.transfers.isEmpty)
      const Text('暂无传输任务', style: TextStyle(color: faint)),
    for (final entry in d.transfers.entries) fileItem(entry.key, entry.value),
  ]);
  Widget fileItem(String id, Map<String, dynamic> t) {
    final incoming = t['inbound'] == true, state = t['state'];
    final size = t['size'] as int? ?? 0, offset = t['offset'] as int? ?? 0;
    Widget button(String label, String op) => TextButton(
      onPressed: () => action(context, () => d.fileAction(id, op)),
      child: Text(label),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t['name'] ?? id,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          Text('${incoming ? '接收' : '发送'} · $size B · $state', style: mono),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: state == '已完成'
                ? 1
                : incoming && state == '传输中'
                ? null
                : size > 0
                ? (offset / size).clamp(0, 1)
                : 0,
            minHeight: 3,
          ),
          if (state == '待审批')
            Wrap(children: [button('接受', 'accept'), button('拒绝', 'reject')]),
          if (!incoming && state == '传输中') button('暂停', 'pause'),
          if (!incoming && state == '已暂停') button('恢复', 'resume'),
          if (state == '已完成') ...[
            const SizedBox(height: 5),
            SelectableText(
              'SHA-256  ${t['sha256'] ?? ''}',
              style: mono.copyWith(fontSize: 10),
            ),
            if (t['path'] != null)
              SelectableText(t['path'], style: mono.copyWith(fontSize: 11)),
          ],
          const Divider(),
        ],
      ),
    );
  }
}

class _HudSurface extends StatelessWidget {
  const _HudSurface({required this.expanded, required this.child});
  final bool expanded;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const transition = Duration(milliseconds: 180);
    final edges = BorderRadius.circular(16);
    return AnimatedSize(
      key: const Key('hud-surface'),
      duration: transition,
      alignment: Alignment.topCenter,
      curve: Curves.easeOutCubic,
      child: AnimatedOpacity(
        key: const Key('hud-opacity'),
        opacity: expanded ? 1 : .18,
        duration: transition,
        child: ClipRRect(
          borderRadius: edges,
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: expanded ? 840 : 250,
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .5,
              ),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .88),
                border: Border.all(color: hairline),
                borderRadius: edges,
              ),
              child: SingleChildScrollView(
                padding: EdgeInsets.symmetric(
                  horizontal: expanded ? 12 : 9,
                  vertical: 3,
                ),
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AwaitingFrame extends StatefulWidget {
  const _AwaitingFrame({
    super.key,
    required this.connected,
    this.mobilePlatform,
    required this.onDisconnect,
  });
  final bool connected;
  final String? mobilePlatform;
  final VoidCallback onDisconnect;
  @override
  State<_AwaitingFrame> createState() => _AwaitingFrameState();
}

class _AwaitingFrameState extends State<_AwaitingFrame> {
  Timer? timer;
  bool delayed = false;
  @override
  void initState() {
    super.initState();
    if (widget.connected) {
      timer = Timer(
        const Duration(seconds: 8),
        () => setState(() => delayed = true),
      );
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!delayed)
            const CircularProgressIndicator(strokeWidth: 2)
          else
            const Icon(Icons.hourglass_empty_rounded, color: Colors.white70),
          const SizedBox(height: 12),
          Text(
            delayed
                ? '已连接，仍在等待第一帧画面。你可以继续等待，或断开后从设备列表重连。'
                : widget.connected
                ? '正在接收画面'
                : switch (widget.mobilePlatform) {
                    'android' => '正在连接手机。请打开手机上的筝序，如出现系统屏幕共享提示，请选择要共享的画面并确认。',
                    'ios' => '正在连接 iOS 设备。请在对方设备打开筝序，并按提示共享应用画面。',
                    _ => '正在连接设备…',
                  },
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70),
          ),
          if (delayed || !widget.connected && widget.mobilePlatform != null)
            TextButton(
              onPressed: widget.onDisconnect,
              child: Text(delayed ? '断开连接' : '取消连接'),
            ),
        ],
      ),
    ),
  );
}

class PresentedFrame extends StatefulWidget {
  const PresentedFrame({
    super.key,
    required this.preview,
    required this.report,
  });
  final Preview preview;
  final VoidCallback report;
  @override
  State<PresentedFrame> createState() => _PresentedState();
}

class _PresentedState extends State<PresentedFrame> {
  bool reported = false;
  @override
  void didUpdateWidget(PresentedFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preview.id != widget.preview.id) reported = false;
  }

  @override
  Widget build(BuildContext context) => Image.memory(
    widget.preview.bytes,
    fit: BoxFit.contain,
    gaplessPlayback: true,
    filterQuality: FilterQuality.medium,
    frameBuilder: (context, child, frame, sync) {
      if (frame != null && !reported) {
        reported = true;
        final presented = widget.preview;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && identical(widget.preview, presented)) widget.report();
        });
      }
      return child;
    },
    errorBuilder: (_, _, _) => const Center(child: Text('无法解码该预览帧')),
  );
}
