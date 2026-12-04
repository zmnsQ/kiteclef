import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Local installation and repair on the Windows device that receives gamepads.
class WindowsGamepadDriver {
  WindowsGamepadDriver({required this.isWindows, required this.runHelper});

  static final local = WindowsGamepadDriver(
    isWindows: Platform.isWindows,
    runHelper: _runBundledHelper,
  );
  static const _security = MethodChannel('dev.remotedesktop/process-security');

  final bool isWindows;
  final Future<ProcessResult> Function(String operation) runHelper;
  Future<String>? _installation;

  static Future<ProcessResult> _runBundledHelper(String operation) {
    final helper = File(Platform.resolvedExecutable).parent.uri
        .resolve('rd-gamepad-win.exe')
        .toFilePath(windows: true);
    return Process.run(
      helper,
      [operation],
      runInShell: false,
      stdoutEncoding: utf8,
    );
  }

  Future<Map<String, dynamic>> _run(String operation) async {
    if (!isWindows) return {};
    final elevated = await _security.invokeMethod<Object?>('isElevated');
    if (elevated != false) return {if (elevated == true) 'status': 'elevated'};
    final result = await runHelper(operation);
    final message = jsonDecode(result.stdout as String);
    if (message is! Map<String, dynamic> || message['driver'] != 'ViGEmBus') {
      return {};
    }
    return {...message, 'exit': result.exitCode};
  }

  Future<String> probe() async {
    try {
      // A settings panel opened during startup should show the new driver state.
      await _installation;
      final result = await _run('--probe');
      if (result['status'] == 'elevated') return 'elevated';
      if (result['exit'] != 0) return 'unavailable';
      if (result['available'] == true) return 'ready';
      if (result['available'] == false && result['install_supported'] == true) {
        return 'missing';
      }
    } on Exception {
      return 'unavailable';
    }
    return 'unavailable';
  }

  /// Setup and portable launches share the native helper's per-version record.
  Future<String> ensure() => _start('--ensure-driver');

  Future<String> install() async {
    final pending = _installation;
    if (pending != null) {
      final result = await pending;
      if (result != 'already_attempted') return result;
    }
    return _start('--install-driver');
  }

  Future<String> _start(String operation) =>
      _installation ??= _install(operation)
          .whenComplete(() => _installation = null);

  Future<String> _install(String operation) async {
    try {
      final result = await _run(operation);
      if (result['status'] == 'elevated') return 'elevated';
      if (result.isEmpty) return 'unavailable';
      return switch ((result['exit'], result['status'])) {
        (0, 'ready') => 'ready',
        (0, 'already_attempted') => 'already_attempted',
        (1223, 'cancelled') => 'cancelled',
        (3010, 'restart') => 'restart',
        (2, 'installer_unavailable') => 'installer_unavailable',
        _ => 'failed',
      };
    } on MissingPluginException {
      return 'unavailable';
    } on PlatformException {
      return 'unavailable';
    } on Exception {
      return 'failed';
    }
  }
}
