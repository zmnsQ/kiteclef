import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'native_media.dart';

typedef Obj = Map<String, dynamic>;

class RpcFailure implements Exception {
  const RpcFailure(this.code, this.message, {this.retryAfter});
  final int? retryAfter;
  final String code;
  final String message;
  @override
  String toString() => '$code · $message';
}

String userActionError(Object error) => switch (error) {
  RpcFailure(code: 'UNAUTHENTICATED') => '登录已失效，请重新登录。',
  RpcFailure(code: 'FORBIDDEN' || 'PERMISSION_DENIED') => '此次访问未获允许，请检查本机权限。',
  RpcFailure(code: 'IDENTITY_MISMATCH') => '设备身份发生了变化，连接已停止。',
  RpcFailure(code: 'CLOSED' || 'STALE_GENERATION' || 'EXPIRED') => '此连接或请求已结束。',
  RpcFailure(code: 'CONFLICT') => '设备正在处理其他操作，请稍后重试。',
  RpcFailure(code: 'RATE_LIMITED') => '操作过于频繁，请稍后再试。',
  RpcFailure(code: 'OFFLINE' || 'DEVICE_OFFLINE') => '对方设备已离线。',
  RpcFailure(code: 'CAPABILITY_UNAVAILABLE') => '本机暂不支持此操作。',
  RpcFailure(code: 'TIMEOUT') => '设备响应超时，请稍后重试。',
  _ => '操作未完成，请检查设备状态后重试。',
};

class NodeEvent {
  const NodeEvent(this.method, this.data);
  final String method;
  final Obj data;
}

abstract interface class NodeTransport {
  Stream<NodeEvent> get events;
  List<String> get diagnostics;
  Future<Obj> call(String method, [Obj params = const {}]);
  Future<void> close();
}

class NodeConfig {
  NodeConfig({
    this.host = false,
    this.bidirectional = false,
    this.renderMedia = true,
    this.server = 'https://localhost:8443/v1',
    this.email = '',
    this.password = '',
    this.name = '',
    this.executable = '',
    this.ca = '',
    this.source = 'synthetic',
    this.inputBackend = 'echo',
    this.environment = const {},
  });
  bool host;
  final bool bidirectional;
  final bool renderMedia;
  String server, email, password, name, executable, ca, source, inputBackend;
  final Map<String, String> environment;

  factory NodeConfig.local({Map<String, String>? environment, bool? macOS}) {
    final e = environment ?? Platform.environment;
    final real = macOS ?? (Platform.isMacOS || Platform.isWindows);
    final source = e['RD_UI_SOURCE'] ?? (real ? 'screen' : 'synthetic');
    return NodeConfig(
      bidirectional: true,
      environment: environment ?? const {},
      server: e['RD_UI_SERVER'] ?? 'https://remote.zmns.tech/v1',
      email: e['RD_UI_EMAIL'] ?? '',
      password: e['RD_UI_PASSWORD'] ?? '',
      name: e['RD_UI_NAME'] ?? Platform.localHostname,
      ca: e['RD_CA_DER'] ?? '',
      source: source,
      inputBackend:
          e['RD_UI_INPUT_BACKEND'] ??
          (real && source == 'screen' ? 'os' : 'echo'),
    );
  }

  static const permissionChannel = MethodChannel(
    'dev.remotedesktop/permissions',
  );
  String get bundledHelper =>
      '${File(Platform.resolvedExecutable).parent.parent.path}/Helpers/rd-screen-helper';
  String get helperPath =>
      environment['RD_SCREEN_HELPER'] ??
      Platform.environment['RD_SCREEN_HELPER'] ??
      bundledHelper;

  /// The real app binary answers `--permission-status` in a short-lived child
  /// process (see AppDelegate.swift). A fresh process is needed because
  /// `CGPreflightScreenCaptureAccess()` caches its first answer for the life
  /// of the running app, so a grant made in System Settings would otherwise
  /// never show. Null under `flutter test` and other non-bundle runtimes.
  String? get permissionStatusExecutable {
    final override =
        environment['RD_PERMISSION_STATUS_BIN'] ??
        Platform.environment['RD_PERMISSION_STATUS_BIN'];
    if (override != null) return override.isEmpty ? null : override;
    final exe = Platform.resolvedExecutable;
    return Platform.isMacOS &&
            exe.contains('.app/Contents/MacOS/') &&
            !exe.contains('flutter_tester')
        ? exe
        : null;
  }

  /// Current Runner TCC state, preferring an uncached child-process read.
  Future<Obj> runnerPermissions() async {
    final exe = permissionStatusExecutable;
    if (exe != null) {
      try {
        final r = await Process.run(exe, [
          '--permission-status',
        ]).timeout(const Duration(seconds: 3));
        if (r.exitCode == 0) {
          final value = jsonDecode((r.stdout as String).trim());
          if (value is Map) return Map<String, dynamic>.from(value);
        }
      } catch (_) {
        // Fall back to the in-process preflight below.
      }
    }
    return await permissionChannel.invokeMapMethod<String, dynamic>('status') ??
        {};
  }

  Future<Obj> permissions({String? request}) async {
    if (request != null &&
        ((!host && !bidirectional) || !{'screen', 'input'}.contains(request))) {
      throw const RpcFailure('FORBIDDEN', '只能由本机被控端申请系统权限');
    }
    Future<Obj> helper(bool ask) async {
      final result = await Process.run(
        helperPath,
        ask ? ['--request-permission', request!] : ['--permissions'],
      ).timeout(Duration(seconds: ask ? 90 : 5));
      if (result.exitCode != 0) {
        throw const RpcFailure('UNAVAILABLE', '无法读取屏幕助手的系统权限');
      }
      return Map<String, dynamic>.from(
        jsonDecode(result.stdout as String) as Map,
      );
    }

    // A missing or failing helper must never block the Runner's own native
    // request, nor hide a grant the Runner can already see.
    Future<Obj?> tryHelper(bool ask) async {
      try {
        return await helper(ask);
      } catch (_) {
        return null;
      }
    }

    var runner = await runnerPermissions();
    var io = await tryHelper(false);
    if (request != null) {
      if (runner[request] != true) {
        final asked =
            await permissionChannel.invokeMapMethod<String, dynamic>(
              request == 'input' ? 'requestInput' : 'requestScreen',
              {'role': 'host'},
            ) ??
            {};
        runner = permissionStatusExecutable == null
            ? asked
            : await runnerPermissions();
        io = await tryHelper(false);
      } else if (io != null && io[request] != true) {
        io = await tryHelper(true) ?? io;
      }
    }
    final fresh = runner, helperState = io;
    bool granted(String kind) =>
        fresh[kind] == true &&
        (helperState == null || helperState[kind] == true);
    return {
      'runner': fresh,
      'helper': helperState ?? <String, dynamic>{},
      'helper_available': helperState != null,
      'path': helperPath,
      'screen': granted('screen'),
      'input': granted('input'),
    };
  }

  List<String> get arguments => [
    '--rpc',
    if (bidirectional) '--bidirectional',
    if (host || bidirectional) ...[
      '--source',
      source,
      '--input-backend',
      inputBackend,
    ],
  ];

  String get binary {
    if (executable.trim().isNotEmpty) return executable.trim();
    final file =
        'rd-${host || bidirectional ? 'host' : 'viewer'}${Platform.isWindows ? '.exe' : ''}';
    final runner = File(Platform.resolvedExecutable).parent;
    final options = [
      if (environment['RD_NODE_DIR'] ?? Platform.environment['RD_NODE_DIR']
          case final String dir)
        File('$dir/$file'),
      if (Platform.isMacOS) File('${runner.parent.path}/Helpers/$file'),
      File('${runner.path}/$file'),
    ];
    return options
        .firstWhere((f) => f.existsSync(), orElse: () => options.first)
        .path;
  }

  String get localDataRoot {
    final e = {...Platform.environment, ...environment};
    final home = e['HOME'] ?? e['USERPROFILE'];
    return e['RD_DATA_DIR'] ??
        (Platform.isWindows
            ? '${e['LOCALAPPDATA'] ?? home}/RemoteDesktop'
            : Platform.isMacOS
            ? '$home/Library/Application Support/RemoteDesktop'
            : '${e['XDG_DATA_HOME'] ?? '$home/.local/share'}/remote-desktop');
  }

  String get identityDirectory =>
      environment['RD_IDENTITY_DIR'] ??
      Platform.environment['RD_IDENTITY_DIR'] ??
      '$localDataRoot/identity';

  Future<Map<String, String>> childEnvironment() async {
    final e = {...Platform.environment, ...environment};
    e.removeWhere(
      (key, _) =>
          key.startsWith('RD_UI_') ||
          const {
            'SEED_PASSWORD',
            'TURN_SECRET',
            'CONTROL_KEY',
            'DATABASE_URL',
            'TLS_KEY',
          }.contains(key),
    );
    if (e['RD_FORCE_TURN'] == '0' || e['RD_FORCE_TURN'] == '') {
      e.remove('RD_FORCE_TURN');
    }
    if (e['RD_STUN_URL'] == '') e.remove('RD_STUN_URL');
    e['RD_INBOX'] ??= '$localDataRoot/received';
    e['RD_IDENTITY_DIR'] ??= identityDirectory;
    if (ca.trim().isNotEmpty) {
      e['RD_CA_DER'] = ca.trim();
    } else {
      e.remove('RD_CA_DER');
    }
    for (final key in ['RD_IDENTITY_DIR', 'RD_INBOX']) {
      await Directory(e[key]!).create(recursive: true);
    }
    if (Platform.isMacOS && !e.containsKey('RD_SCREEN_HELPER')) {
      final helper = File(
        '${File(Platform.resolvedExecutable).parent.parent.path}/Helpers/rd-screen-helper',
      );
      if (await helper.exists()) e['RD_SCREEN_HELPER'] = helper.path;
    }
    return e;
  }
}

class NodeRpcClient implements NodeTransport {
  NodeRpcClient._(this._process, this.timeout) {
    _process.stdin.encoding = utf8;
    _out = _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _line,
          onError: (Object e) => _end('无效的节点输出 · $e'),
          onDone: () => _end('节点管道已关闭'),
        );
    _err = _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          if (_logs.length == 60) _logs.removeFirst();
          _logs.add(line.length > 800 ? line.substring(0, 800) : line);
        }, onError: (Object _) {});
    // Drain stdout through EOF so an exiting node can deliver its final response.
    unawaited(
      _process.stdin.done.then<void>(
        (_) {},
        onError: (Object e) {
          _end('节点输入管道已关闭 · $e');
        },
      ),
    );
  }
  NativeMedia? media;
  static Future<NodeRpcClient> start(NodeConfig config) async {
    final env = await config.childEnvironment();
    final media = !config.renderMedia || (config.host && !config.bidirectional)
        ? null
        : await NativeMedia.open();
    try {
      final node = await launch(
        config.binary,
        config.arguments,
        environment: {...env, ...?media?.environment},
      );
      node.media = media;
      return node;
    } catch (_) {
      await media?.dispose();
      rethrow;
    }
  }

  static Future<NodeRpcClient> launch(
    String executable,
    List<String> args, {
    required Map<String, String> environment,
    Duration timeout = const Duration(seconds: 35),
  }) async {
    final p = await Process.start(
      executable,
      args,
      environment: environment,
      includeParentEnvironment: false,
    );
    return NodeRpcClient._(p, timeout);
  }

  final Process _process;
  final Duration timeout;
  Future<int?> get processExitCode async {
    try {
      return await _process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      return null;
    }
  }

  late final StreamSubscription<String> _out, _err;
  final _events = StreamController<NodeEvent>.broadcast();
  final _pending = <String, Completer<Obj>>{};
  final _logs = ListQueue<String>();
  var _index = 0, _ended = false;
  Future<void>? _closing;
  @override
  Stream<NodeEvent> get events => _events.stream;
  @override
  List<String> get diagnostics => List.unmodifiable(_logs);
  void _line(String line) {
    if (_ended) return;
    try {
      final m = jsonDecode(line) as Obj;
      if (m['jsonrpc'] != '2.0') throw const FormatException('协议版本');
      if (m['method'] case final String method) {
        _events.add(NodeEvent(method, m['params'] as Obj));
        return;
      }
      final c = _pending.remove(m['id']);
      if (c == null) return;
      if (m['error'] case final Map error) {
        c.completeError(
          RpcFailure(
            error['data'] is Map
                ? error['data']['code']?.toString() ?? 'RPC'
                : 'RPC',
            error['message']?.toString() ?? '节点请求失败',
            retryAfter: switch (error['data']) {
              {'retry_after': final int seconds} => seconds,
              _ => null,
            },
          ),
        );
      } else if (m['result'] case final Obj result) {
        c.complete(result);
      } else {
        c.completeError(const RpcFailure('PROTOCOL', '响应缺少结果'));
      }
    } catch (e) {
      _end('节点协议错误 · $e');
      _process.kill();
    }
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (_ended || _closing != null) throw const RpcFailure('CLOSED', '节点已关闭');
    final id = (++_index).toString();
    final c = Completer<Obj>();
    _pending[id] = c;
    final timer = Timer(
      switch (method) {
        'platform.probe' => const Duration(minutes: 3),
        'virtual_display.create' ||
        'virtual_display.remove' => const Duration(seconds: 50),
        _ => timeout,
      },
      () {
        if (_pending.remove(id) != null) {
          c.completeError(RpcFailure('TIMEOUT', '$method 超时'));
        }
      },
    );
    try {
      _process.stdin.writeln(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'method': method,
          'params': params,
        }),
      );
      return await c.future;
    } finally {
      timer.cancel();
      _pending.remove(id);
    }
  }

  void _end(String why) {
    if (_ended) return;
    _ended = true;
    for (final c in _pending.values) {
      c.completeError(RpcFailure('CLOSED', why));
    }
    _pending.clear();
    _events.add(NodeEvent('node.exit', {'reason': why}));
    unawaited(_events.close());
    final rendering = media;
    if (rendering != null) {
      unawaited(rendering.dispose().catchError((Object _) {}));
    }
  }

  @override
  Future<void> close() => _closing ??= _stop();
  Future<void> _stop() async {
    try {
      await _process.stdin.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
    try {
      await _process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      _process.kill();
      try {
        await _process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        _process.kill(ProcessSignal.sigkill);
        await _process.exitCode;
      }
    }
    _end('节点已关闭');
    await _out.cancel();
    await _err.cancel();
    await media?.dispose();
    media = null;
  }
}
