import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'flat_art.dart';

/// First-launch permission onboarding (T053).
///
/// The flow is split into small injectable pieces so it can be unit tested
/// without real system prompts:
///  * [PermissionProbe] reads / requests / opens system settings;
///  * [OnboardingStore] persists `permission_onboarding_done` locally;
///  * [shouldOfferPermissionOnboarding] is the pure auto-open rule;
///  * [PermissionOnboardingDialog] is the step-by-step guide.

enum PermissionKind { screen, input, microphone, virtualDisplay }

class PermissionStep {
  const PermissionStep({
    required this.kind,
    required this.title,
    required this.reason,
    required this.icon,
    this.optional = false,
    this.canRequest = true,
    this.hint,
    this.settingsLabel = '打开系统设置',
  });
  final PermissionKind kind;
  final String title, reason, settingsLabel;
  final String? hint;
  final IconData icon;

  /// Optional steps never block "完成" and never trigger the auto-open.
  final bool optional;

  /// Whether the OS offers an in-app authorisation prompt for this step.
  final bool canRequest;
}

/// Steps shown for [platform] ('macos' | 'windows'); empty elsewhere.
List<PermissionStep> permissionSteps(String platform) => switch (platform) {
  'macos' => const [
    PermissionStep(
      kind: PermissionKind.screen,
      title: '屏幕录制',
      reason: '让你的其他设备看到这台 Mac 的画面与系统声音。',
      icon: Icons.desktop_windows_outlined,
      hint: '开启后若仍显示未开启，请退出并重新打开筝序。',
    ),
    PermissionStep(
      kind: PermissionKind.input,
      title: '辅助功能（远程键鼠）',
      reason: '允许远端在你同意时操作这台 Mac 的键盘和鼠标。',
      icon: Icons.mouse_outlined,
    ),
    PermissionStep(
      kind: PermissionKind.microphone,
      title: '麦克风',
      reason: '可选。仅在远程会话中开启语音时使用。',
      icon: Icons.mic_none_rounded,
      optional: true,
    ),
  ],
  'windows' => const [
    PermissionStep(
      kind: PermissionKind.screen,
      title: '屏幕捕获',
      reason: '依赖本机显示器与图形驱动，让远端看到这台电脑的画面。',
      icon: Icons.desktop_windows_outlined,
      canRequest: false,
    ),
    PermissionStep(
      kind: PermissionKind.input,
      title: '远程键鼠控制',
      reason: '需在已登录的交互式桌面中运行，远端才能操作键盘和鼠标。',
      icon: Icons.mouse_outlined,
      canRequest: false,
    ),
    PermissionStep(
      kind: PermissionKind.virtualDisplay,
      title: '虚拟显示器驱动',
      reason: '可选。无物理显示器或需要额外屏幕时，用于创建高刷虚拟屏。',
      icon: Icons.add_to_queue_rounded,
      optional: true,
      canRequest: false,
      settingsLabel: '查看安装说明',
    ),
  ],
  _ => const [],
};

class PermissionSnapshot {
  const PermissionSnapshot(this.platform, this.granted);
  final String platform;

  /// `true` granted, `false` definitely missing, `null` could not be read.
  final Map<PermissionKind, bool?> granted;

  List<PermissionStep> get steps => permissionSteps(platform);
  bool get supported => steps.isNotEmpty;
  bool? operator [](PermissionKind kind) => granted[kind];

  Iterable<PermissionStep> get required => steps.where((s) => !s.optional);
  bool get requiredReady => required.every((s) => granted[s.kind] == true);

  /// Only a definite `false` counts: unreadable state never nags the user.
  bool get missingRequired => required.any((s) => granted[s.kind] == false);
  int get readyCount => steps.where((s) => granted[s.kind] == true).length;
}

/// The auto-open rule: first launch, supported platform, and at least one
/// required host permission is known to be missing.
bool shouldOfferPermissionOnboarding({
  required bool done,
  required PermissionSnapshot snapshot,
}) => !done && snapshot.supported && snapshot.missingRequired;

abstract interface class PermissionProbe {
  String get platform;
  Future<PermissionSnapshot> read();
  Future<void> request(PermissionKind kind);
  Future<void> openSettings(PermissionKind kind);
}

String currentPermissionPlatform() => Platform.isMacOS
    ? 'macos'
    : Platform.isWindows
    ? 'windows'
    : Platform.operatingSystem;

bool? _flag(Object? value) => value is bool ? value : null;

const _vddGuide =
    'https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23';

/// Native "app became active" pings from MainFlutterWindow.swift, so the UI
/// can re-read permissions the moment the user returns from System Settings.
class PermissionSignals {
  PermissionSignals._();
  static final _changes = StreamController<void>.broadcast();
  static bool _bound = false;

  static Stream<void> get changes {
    if (!_bound) {
      _bound = true;
      NodeConfig.permissionChannel.setMethodCallHandler((call) async {
        if (call.method == 'changed') _changes.add(null);
        return null;
      });
    }
    return _changes.stream;
  }

  /// Simulates the native signal (tests).
  static void emit() => _changes.add(null);
}

/// Opens a system settings URL / deep link.
typedef SettingsLauncher = Future<void> Function(String target);

Future<void> _launchSettings(String target) async {
  if (Platform.isMacOS) {
    await Process.run('/usr/bin/open', [target]);
  } else if (Platform.isWindows) {
    await Process.run('explorer.exe', [target]);
  }
}

/// Real probe backed by the native channels: macOS `HostPermissions.swift`
/// (+ the optional screen helper), Windows node RPCs.
class SystemPermissionProbe implements PermissionProbe {
  SystemPermissionProbe(
    this.d, {
    String? platform,
    SettingsLauncher? launcher,
    MethodChannel? channel,
  }) : platform = platform ?? currentPermissionPlatform(),
       launcher = launcher ?? _launchSettings,
       channel = channel ?? NodeConfig.permissionChannel;
  final DeskController d;
  final SettingsLauncher launcher;
  final MethodChannel channel;
  @override
  final String platform;

  @override
  Future<PermissionSnapshot> read() async {
    final granted = <PermissionKind, bool?>{};
    if (platform == 'macos') {
      Map? runner;
      try {
        // Fresh (uncached) Runner state merged with the helper when present.
        final p = await d.config.permissions();
        granted[PermissionKind.screen] = _flag(p['screen']);
        granted[PermissionKind.input] = _flag(p['input']);
        runner = p['runner'] as Map?;
      } catch (_) {
        try {
          runner = await d.config.runnerPermissions();
        } catch (_) {
          runner = null;
        }
        granted[PermissionKind.screen] = _flag(runner?['screen']);
        granted[PermissionKind.input] = _flag(runner?['input']);
      }
      granted[PermissionKind.microphone] = _flag(runner?['microphone']);
    } else if (platform == 'windows') {
      try {
        final p = await d.call('platform.permissions');
        granted[PermissionKind.screen] = _flag(p['screen']);
        granted[PermissionKind.input] = _flag(p['input']);
      } catch (_) {}
      try {
        final v = await d.call('virtual_display.list');
        granted[PermissionKind.virtualDisplay] = _flag(v['installed']);
      } catch (_) {}
    }
    return PermissionSnapshot(platform, granted);
  }

  /// macOS: always ask the OS directly through the Runner first, so the app
  /// itself raises the system prompt even when the screen helper is missing
  /// or broken. The helper is synced afterwards on a best-effort basis.
  @override
  Future<void> request(PermissionKind kind) async {
    if (platform != 'macos') return openSettings(kind);
    switch (kind) {
      case PermissionKind.screen || PermissionKind.input:
        try {
          await channel.invokeMapMethod<String, dynamic>(
            kind == PermissionKind.screen ? 'requestScreen' : 'requestInput',
            {'role': 'host'},
          );
        } catch (_) {}
        try {
          final p = await d.config.permissions();
          final runner = p['runner'] as Map? ?? const {};
          final helper = p['helper'] as Map? ?? const {};
          if (runner[kind.name] == true &&
              p['helper_available'] == true &&
              helper[kind.name] != true) {
            await d.config.permissions(request: kind.name);
          }
        } catch (_) {}
      case PermissionKind.microphone:
        final ok = await channel.invokeMethod<bool>('requestMicrophone');
        // A previous "Don't allow" can only be changed in System Settings.
        if (ok != true) await openSettings(kind);
      case PermissionKind.virtualDisplay:
        break;
    }
  }

  @override
  Future<void> openSettings(PermissionKind kind) async {
    if (platform == 'macos') {
      final pane = switch (kind) {
        PermissionKind.screen => 'Privacy_ScreenCapture',
        PermissionKind.input => 'Privacy_Accessibility',
        _ => 'Privacy_Microphone',
      };
      await launcher(
        'x-apple.systempreferences:com.apple.preference.security?$pane',
      );
    } else if (platform == 'windows') {
      await launcher(switch (kind) {
        PermissionKind.screen => 'ms-settings:privacy-screenshotsandapps',
        PermissionKind.virtualDisplay => _vddGuide,
        _ => 'ms-settings:easeofaccess-keyboard',
      });
    }
  }
}

/// Persists the local `permission_onboarding_done` flag next to the app data.
class OnboardingStore {
  OnboardingStore(this.file);
  factory OnboardingStore.forConfig(NodeConfig config) =>
      OnboardingStore(File('${config.localDataRoot}/ui/onboarding.json'));
  final File file;
  static const doneKey = 'permission_onboarding_done';

  Future<bool> done() async {
    try {
      if (!await file.exists()) return false;
      final data = jsonDecode(await file.readAsString());
      return data is Map && data[doneKey] == true;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  Future<void> markDone() async {
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode({doneKey: true}), flush: true);
    } on FileSystemException {
      // Not fatal: the guide may simply be offered again next launch.
    }
  }
}

/// Opens the guide. Resolves `true` when the user finished it.
Future<bool> showPermissionOnboarding(
  BuildContext context, {
  required PermissionProbe probe,
  OnboardingStore? store,
  PermissionSnapshot? initial,
  Duration? poll = const Duration(seconds: 1),
}) async {
  final finished = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        PermissionOnboardingDialog(probe: probe, initial: initial, poll: poll),
  );
  // Both "完成" and "稍后再说" count as having seen the guide; Settings can
  // reopen it at any time.
  await store?.markDone();
  return finished == true;
}

/// Startup hook: reads the store and current permissions, then opens the
/// guide only when [shouldOfferPermissionOnboarding] says so.
Future<bool> maybeShowPermissionOnboarding(
  BuildContext? Function() context, {
  required PermissionProbe probe,
  required OnboardingStore store,
  Duration? poll = const Duration(seconds: 1),
}) async {
  if (await store.done()) return false;
  final snapshot = await probe.read();
  if (!shouldOfferPermissionOnboarding(done: false, snapshot: snapshot)) {
    return false;
  }
  final ctx = context();
  if (ctx == null || !ctx.mounted) return false;
  await showPermissionOnboarding(
    ctx,
    probe: probe,
    store: store,
    initial: snapshot,
    poll: poll,
  );
  return true;
}

class PermissionOnboardingDialog extends StatefulWidget {
  const PermissionOnboardingDialog({
    super.key,
    required this.probe,
    this.initial,
    this.poll = const Duration(seconds: 1),
    this.settleDelay = const Duration(milliseconds: 600),
  });
  final PermissionProbe probe;
  final PermissionSnapshot? initial;

  /// How long to wait for a native prompt before opening System Settings.
  final Duration settleDelay;

  /// Background refresh interval; `null` disables polling (tests).
  final Duration? poll;
  @override
  State<PermissionOnboardingDialog> createState() => _OnboardingState();
}

class _OnboardingState extends State<PermissionOnboardingDialog>
    with WidgetsBindingObserver {
  late PermissionSnapshot snapshot =
      widget.initial ?? PermissionSnapshot(widget.probe.platform, const {});

  /// Short per-step feedback so the user sees the app acting on their click.
  final feedback = <PermissionKind, String>{};
  PermissionKind? working;
  bool reading = false;
  Timer? timer;
  StreamSubscription<void>? signals;

  bool get allGranted => snapshot.steps.every((s) => snapshot[s.kind] == true);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(refresh());
    final poll = widget.poll;
    if (poll != null) {
      // Keep polling while anything is still off, so a switch flipped in
      // System Settings turns green within one interval.
      timer = Timer.periodic(poll, (_) {
        if (!allGranted) unawaited(refresh());
      });
    }
    signals = PermissionSignals.changes.listen((_) => unawaited(refresh()));
  }

  @override
  void dispose() {
    timer?.cancel();
    unawaited(signals?.cancel());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Returning from System Settings is the moment a permission flips.
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  Future<void> refresh() async {
    if (reading) return;
    reading = true;
    try {
      final next = await widget.probe.read();
      if (mounted) {
        setState(() {
          snapshot = next;
          feedback.removeWhere((kind, _) => next[kind] == true);
        });
      }
    } catch (_) {
      // Keep the last known state; the next tick or resume retries.
    } finally {
      reading = false;
    }
  }

  void say(PermissionKind kind, String text) {
    if (mounted) setState(() => feedback[kind] = text);
  }

  Future<void> enable(PermissionStep step) async {
    if (working != null) return;
    final kind = step.kind;
    setState(() {
      working = kind;
      feedback[kind] = step.canRequest ? '已向系统发出授权请求…' : '正在打开系统设置…';
    });
    try {
      if (step.canRequest) {
        // Every press asks the OS again through the app itself.
        await widget.probe.request(kind);
      } else {
        await widget.probe.openSettings(kind);
      }
    } catch (_) {}
    await refresh();
    if (!mounted) return;
    if (step.canRequest && snapshot[kind] != true) {
      if (kind == PermissionKind.microphone) {
        say(kind, '若未弹出授权窗口，请在系统设置 › 隐私与安全性 › 麦克风中开启筝序。');
      } else {
        // Give the system prompt a moment; if it did not grant (or was shown
        // before and is now suppressed), open the exact Settings pane.
        await Future<void>.delayed(widget.settleDelay);
        await refresh();
        if (mounted && snapshot[kind] != true) {
          try {
            await widget.probe.openSettings(kind);
          } catch (_) {}
          say(kind, '已发出系统授权请求，并为你打开了系统设置：请开启「筝序 · Kiteclef」，切回后自动更新。');
        }
      }
    } else if (!step.canRequest && snapshot[kind] != true) {
      say(kind, '已打开系统设置，完成后这里会自动更新。');
    }
    if (mounted) setState(() => working = null);
  }

  @override
  Widget build(BuildContext context) {
    final steps = snapshot.steps;
    final ready = snapshot.requiredReady;
    final compact = MediaQuery.sizeOf(context).width < 560;
    return Dialog(
      key: const Key('permission-onboarding'),
      insetPadding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 32,
        vertical: 20,
      ),
      constraints: const BoxConstraints(maxWidth: 600),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          compact ? 20 : 30,
          compact ? 22 : 28,
          compact ? 20 : 30,
          compact ? 18 : 24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const KiteMark(size: 34),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: const Text(
                          '开启远程被控权限',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -.4,
                            color: ink,
                          ),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '已完成 ${snapshot.readyCount} / ${steps.length}',
                        key: const Key('permission-onboarding-progress'),
                        style: const TextStyle(color: muted, fontSize: 12.5),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const Key('permission-onboarding-refresh'),
                  tooltip: '重新检测',
                  onPressed: reading ? null : refresh,
                  icon: const Icon(Icons.refresh_rounded, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 14),
            const Text(
              '只有当你希望用其他设备远程这台电脑时才需要这些权限。授权全部在本机系统中完成，'
              '可随时在系统设置中关闭。',
              style: TextStyle(color: muted, fontSize: 13, height: 1.55),
            ),
            const SizedBox(height: 14),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: steps.isEmpty ? 0 : snapshot.readyCount / steps.length,
                minHeight: 4,
              ),
            ),
            const SizedBox(height: 10),
            _LiveStatus(ready: ready, polling: widget.poll != null),
            const SizedBox(height: 16),
            for (final (index, step) in steps.indexed) ...[
              if (index > 0) const SizedBox(height: 10),
              _StepCard(
                index: index + 1,
                step: step,
                granted: snapshot[step.kind],
                working: working == step.kind,
                checking: reading && snapshot[step.kind] == null,
                onEnable: working == null ? () => enable(step) : null,
                onSettings: () => widget.probe.openSettings(step.kind),
                feedback: feedback[step.kind],
              ),
            ],
            const SizedBox(height: 22),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                TextButton(
                  key: const Key('permission-onboarding-skip'),
                  onPressed: () => Navigator.pop(context, false),
                  style: TextButton.styleFrom(foregroundColor: muted),
                  child: const Text('仅作为主控端使用，稍后再说'),
                ),
                FilledButton(
                  key: const Key('permission-onboarding-done'),
                  onPressed: ready ? () => Navigator.pop(context, true) : null,
                  child: Text(ready ? '完成，开始使用' : '完成必需权限后继续'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StepCard extends StatelessWidget {
  const _StepCard({
    required this.index,
    required this.step,
    required this.granted,
    required this.working,
    required this.checking,
    required this.onEnable,
    required this.onSettings,
    this.feedback,
  });
  final int index;
  final PermissionStep step;
  final bool? granted;
  final bool working, checking;
  final VoidCallback? onEnable, onSettings;
  final String? feedback;

  @override
  Widget build(BuildContext context) {
    final on = granted == true;
    final badge = on
        ? const _Badge('已开启 ✓', fg: success, bg: successSurface)
        : checking
        ? const _Badge('检测中', fg: muted, bg: panel2)
        : granted == null
        ? const _Badge('未检测到', fg: muted, bg: panel2)
        : step.optional
        ? const _Badge('可选 · 未开启', fg: muted, bg: panel2)
        : const _Badge('未开启', fg: amber, bg: amberSurface);
    final name = step.kind.name;
    final actions = on
        ? const SizedBox.shrink()
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (step.canRequest)
                IconButton(
                  tooltip: step.settingsLabel,
                  onPressed: onSettings,
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                ),
              FilledButton.tonal(
                key: Key('permission-enable-$name'),
                onPressed: onEnable,
                style: FilledButton.styleFrom(
                  backgroundColor: selectedSurface,
                  foregroundColor: primaryInk,
                  minimumSize: const Size(84, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                child: working
                    ? const SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(step.canRequest ? '去开启' : step.settingsLabel),
              ),
            ],
          );
    return AnimatedContainer(
      key: Key('permission-step-$name'),
      duration: const Duration(milliseconds: 180),
      padding: const EdgeInsets.fromLTRB(14, 13, 12, 13),
      decoration: BoxDecoration(
        color: on ? const Color(0xfff6fef9) : panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: on ? const Color(0xffabefc6) : line),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final text = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    step.title,
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                  badge,
                ],
              ),
              const SizedBox(height: 4),
              Text(
                step.reason,
                style: const TextStyle(color: muted, fontSize: 12.5, height: 1.45),
              ),
              if (step.hint != null && !on) ...[
                const SizedBox(height: 3),
                Text(
                  step.hint!,
                  style: const TextStyle(color: faint, fontSize: 11.5),
                ),
              ],
              if (feedback != null && !on) ...[
                const SizedBox(height: 5),
                Text(
                  feedback!,
                  key: Key('permission-feedback-$name'),
                  style: const TextStyle(
                    color: primaryInk,
                    fontSize: 12,
                    height: 1.4,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ],
          );
          final leading = Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: on ? successSurface : bg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: on ? const Color(0xffabefc6) : line),
            ),
            child: on
                ? const Icon(Icons.check_rounded, size: 19, color: success)
                : Icon(step.icon, size: 18, color: primary),
          );
          if (box.maxWidth < 420) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    leading,
                    const SizedBox(width: 12),
                    Expanded(child: text),
                  ],
                ),
                if (!on) ...[
                  const SizedBox(height: 8),
                  Align(alignment: Alignment.centerRight, child: actions),
                ],
              ],
            );
          }
          return Row(
            children: [
              Semantics(label: '第 $index 步', child: leading),
              const SizedBox(width: 12),
              Expanded(child: text),
              const SizedBox(width: 10),
              actions,
            ],
          );
        },
      ),
    );
  }
}

/// Calm live indicator: tells the user the guide watches System Settings.
class _LiveStatus extends StatelessWidget {
  const _LiveStatus({required this.ready, required this.polling});
  final bool ready, polling;
  @override
  Widget build(BuildContext context) => Row(
    key: const Key('permission-onboarding-live'),
    children: [
      Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: ready ? onlineDot : sky,
          boxShadow: [
            BoxShadow(
              color: (ready ? onlineDot : sky).withValues(alpha: .25),
              spreadRadius: 3,
            ),
          ],
        ),
      ),
      const SizedBox(width: 9),
      Expanded(
        child: Text(
          ready
              ? '必需权限已全部就绪 ✓'
              : polling
              ? '自动检测中 · 在系统设置开启后自动更新'
              : '切回筝序时自动检测权限状态',
          style: TextStyle(
            color: ready ? success : muted,
            fontSize: 12.5,
            fontWeight: ready ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    ],
  );
}

class _Badge extends StatelessWidget {
  const _Badge(this.text, {required this.fg, required this.bg});
  final String text;
  final Color fg, bg;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(20),
    ),
    child: Text(
      text,
      style: TextStyle(
        color: fg,
        fontSize: 11,
        height: 1.35,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
