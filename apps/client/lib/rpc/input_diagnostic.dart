import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';
import 'node_rpc_client.dart';

/// Invoked only for explicit diagnostic LaunchServices arguments. The compositor
/// window and both nodes are children of this app; the control URL is loopback.
Future<bool> inputDiagnostic() async {
  final rawDir = Platform.environment['RD_INPUT_DIAGNOSTIC_DIR'];
  if (!Platform.isMacOS || rawDir == null) return false;
  final mode = await NodeConfig.permissionChannel.invokeMethod<String>(
    'diagnosticMode',
  );
  if (mode != 'verify' && mode != 'status') return false;
  final work = Directory(rawDir);
  final stat = await work.stat();
  if (stat.type != FileSystemEntityType.directory || stat.mode & 0x3f != 0) {
    throw StateError('诊断目录需为私有目录');
  }
  Future<void> result(String name, Obj value) async {
    final f = File('${work.path}/$name.part');
    await f.writeAsString(jsonEncode(value), flush: true);
    await f.rename('${work.path}/$name');
  }

  final helper = NodeConfig().bundledHelper;
  final clean = NodeConfig(
    host: true,
    environment: {'RD_SCREEN_HELPER': helper},
  );
  if (mode == 'status') {
    await result('helper-status.json', await clean.permissions());
    return true;
  }
  final seen = <Obj>[];
  Process? window;
  DeskController? host, viewer;
  Obj evidence = {};
  try {
    var permission = await clean.permissions();
    if (permission['input'] != true) {
      final done = Completer<bool>();
      runApp(_PermissionGate(clean, done));
      final granted = await done.future.timeout(
        const Duration(minutes: 4),
        onTimeout: () => false,
      );
      if (granted) permission = await clean.permissions();
    }
    evidence['permissions'] = permission;
    if (permission['input'] != true ||
        permission['helper']['scoped_input'] != true) {
      throw StateError('本机被控端或屏幕助手尚未获得辅助功能授权');
    }
    final configuration = jsonDecode(
      await File('${work.path}/control.json').readAsString(),
    );
    final url = Uri.parse(configuration['server']);
    if (url.scheme != 'https' ||
        url.host != '127.0.0.1' ||
        url.path != '/v1' ||
        url.userInfo.isNotEmpty ||
        url.hasQuery ||
        url.hasFragment) {
      throw StateError('诊断仅使用本机 TLS 控制面');
    }
    window = await Process.start(helper, ['--input-diagnostic-window']);
    final startup = Completer<Obj>();
    window.stderr.transform(utf8.decoder).listen((line) => stderr.write(line));
    window.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            final p = Map<String, dynamic>.from(jsonDecode(line));
            if (!startup.isCompleted) {
              startup.complete(p);
            } else if (p['event'] is Map) {
              seen.add(Map<String, dynamic>.from(p['event']));
            }
          },
          onError: (Object e) {
            if (!startup.isCompleted) startup.completeError(e);
          },
          onDone: () {
            if (!startup.isCompleted) {
              startup.completeError(StateError('诊断窗口已退出'));
            }
          },
        );
    final owned = await startup.future.timeout(const Duration(seconds: 6));
    if (owned['pid'] != window.pid || owned['window'] is! int) {
      throw StateError('诊断窗口身份无效');
    }
    final bundle = File(helper).parent.path;
    DeskController newNode(bool isHost) {
      final role = isHost ? 'host' : 'viewer';
      return DeskController(
        initial: NodeConfig(
          host: isHost,
          source: 'synthetic',
          inputBackend: isHost ? 'os' : 'echo',
          name: 'Input diagnostic $role',
          executable: '$bundle/rd-$role',
          email: configuration['email'],
          password: configuration['password'],
          server: url.toString(),
          ca: '${work.path}/ca.der',
          environment: {
            'RD_LOOPBACK_ICE': '1',
            'RD_FORCE_TURN': '0',
            'RD_STUN_URL': '',
            'RD_SCREEN_HELPER': helper,
            'RD_INBOX': '${work.path}/$role/inbox',
            'RD_IDENTITY_DIR': '${work.path}/$role/identity',
            if (isHost) ...{
              'RD_DIAGNOSTIC_OWNER_PID': window!.pid.toString(),
              'RD_DIAGNOSTIC_WINDOW': owned['window'].toString(),
            },
          },
        ),
      );
    }

    final h = host = newNode(true), v = viewer = newNode(false);
    Future<void> until(bool Function() test, String step) async {
      final watch = Stopwatch()..start();
      while (!test()) {
        if (watch.elapsed > const Duration(seconds: 12)) {
          throw StateError('$step · ${h.error ?? v.error ?? '超时'}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 35));
      }
    }

    await Future.wait([h.login(), v.login()]);
    if (h.identity == null || v.identity == null) {
      throw StateError(h.error ?? v.error ?? '登录失败');
    }
    const scopes = {'view', 'input'};
    await v.connect(
      device: h.identity!['device_id'],
      key: h.identity!['public_key'],
      grants: scopes,
      mode: 'builtin.rtc',
      fallback: false,
    );
    await until(() => h.invite != null, '会话邀请');
    await h.connect(
      device: v.identity!['device_id'],
      key: v.identity!['public_key'],
      grants: scopes,
      mode: 'builtin.rtc',
      fallback: false,
      approval: h.invite!['sid'],
    );
    await until(() => v.ready && h.ready, '双向就绪');
    evidence.addAll({
      'window': owned,
      'source': 'synthetic',
      'scopes': v.scopes.toList(),
      'path': v.path,
      'dtls_verified': v.proof.isNotEmpty && h.proof.isNotEmpty,
      'host_dtls': h.proof,
      'viewer_dtls': v.proof,
    });
    if (!v.ready || v.scopes.length != 2 || !v.scopes.containsAll(scopes)) {
      throw StateError('诊断权限不匹配');
    }
    final actual = h.inputTarget;
    if (actual == null ||
        actual['mode'] != 'postToPid' ||
        actual['pid'] != owned['pid'] ||
        actual['window'] != owned['window'] ||
        actual['helper_pid'] is! int) {
      throw StateError('未取得被控助手的定向投递回执');
    }
    evidence['input_target'] = actual;
    await v.active('input.absolute', {'x': .5, 'y': .5});
    await until(() => seen.any((e) => e['type'] == 5), '窗口接收鼠标定位');
    await v.active('input.key', {'usage': 225, 'down': true});
    await v.active('input.key', {'usage': 4, 'down': true});
    await v.active('input.state', {'keys': [], 'buttons': []});
    for (final btn in ['left', 'right', 'middle']) {
      await v.active('input.button', {'button': btn, 'down': true});
      if (btn == 'left') await v.active('input.absolute', {'x': .51, 'y': .51});
      await v.active('input.button', {'button': btn, 'down': false});
    }
    await v.active('input.wheel', {'dx': 1, 'dy': 2});
    await v.active('input.key', {'usage': 5, 'down': true});
    await until(
      () => seen.any((e) => e['type'] == 10 && e['key'] == 11),
      '窗口接收按住的 B 键',
    );
    evidence['before_disconnect_events'] = seen.length;
    await v.disconnect();
    await until(
      () => seen.any((e) => e['type'] == 11 && e['key'] == 11),
      '断开后释放 B 键',
    );
    evidence['released_on_disconnect'] = true;
    evidence['ok'] = true;
  } catch (e) {
    evidence['ok'] = false;
    evidence['error'] = e.toString();
  } finally {
    if (viewer != null) await viewer.logout();
    if (host != null) await host.logout();
    if (window != null) {
      await window.stdin.close();
      try {
        await window.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        window.kill();
      }
    }
    evidence['events'] = seen;
    await result('result.json', evidence);
  }
  return true;
}

class _PermissionGate extends StatefulWidget {
  const _PermissionGate(this.config, this.done);
  final NodeConfig config;
  final Completer<bool> done;
  @override
  State<_PermissionGate> createState() => _GateState();
}

class _GateState extends State<_PermissionGate> with WidgetsBindingObserver {
  bool busy = false;
  String hint = '本次诊断只向应用自建的测试窗口投递键鼠。';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => check(request: true));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(check());
  }

  Future<void> check({bool request = false}) async {
    if (busy || widget.done.isCompleted) return;
    setState(() => busy = true);
    try {
      final p = await widget.config.permissions(
        request: request ? 'input' : null,
      );
      if (p['input'] == true) {
        widget.done.complete(true);
        hint = '授权已生效，正在验证测试窗口。';
      } else {
        hint = p['runner']['input'] == true
            ? '应用已获准，请授权实际投递输入的屏幕助手。'
            : '请允许 Remote Desktop 使用辅助功能，再回到此窗口。';
      }
    } catch (e) {
      hint = '权限检查失败 · $e';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('远程输入诊断', style: TextStyle(fontSize: 26)),
            const SizedBox(height: 12),
            Text(hint),
            const SizedBox(height: 16),
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  onPressed: busy || widget.done.isCompleted
                      ? null
                      : () => check(request: true),
                  child: const Text('请求辅助功能'),
                ),
                OutlinedButton(
                  onPressed: busy ? null : () => check(),
                  child: const Text('重新检查'),
                ),
                TextButton(
                  onPressed: () => Process.run('/usr/bin/open', [
                    'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility',
                  ]),
                  child: const Text('打开系统设置'),
                ),
                TextButton(
                  onPressed: widget.done.isCompleted
                      ? null
                      : () => widget.done.complete(false),
                  child: const Text('取消诊断'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
