import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'update_checker.dart';

enum MacUpdatePhase { idle, downloading, ready, restarting }

/// Owned by the application so a download continues when its dialog is closed.
class MacUpdate extends ChangeNotifier {
  MacUpdate({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('dev.remotedesktop/updater') {
    _channel.setMethodCallHandler(_notification);
  }

  final MethodChannel _channel;
  DesktopRelease? release;
  MacUpdatePhase phase = MacUpdatePhase.idle;
  int received = 0, total = -1;
  String? error;
  DesktopRelease? get pending => phase == MacUpdatePhase.idle ? null : release;
  bool _disposed = false;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _notification(MethodCall call) async {
    if (call.method != 'progress' || phase != MacUpdatePhase.downloading) {
      return;
    }
    final args = call.arguments;
    if (args is! Map || args['received'] is! int || args['total'] is! int) {
      return;
    }
    final bytes = args['received'] as int;
    if (bytes < received) return;
    received = bytes;
    total = args['total'] as int;
    _changed();
  }

  Future<void> prepare(DesktopRelease next) async {
    if (phase == MacUpdatePhase.downloading ||
        phase == MacUpdatePhase.restarting ||
        next.download == null) {
      return;
    }
    release = next;
    error = null;
    received = 0;
    total = -1;
    phase = MacUpdatePhase.downloading;
    _changed();
    try {
      final ok = await _channel.invokeMethod<bool>('prepare', {
        'url': next.download.toString(),
        'version': next.version.replaceFirst(RegExp(r'^v'), ''),
      });
      if (ok != true) throw const FormatException();
      phase = MacUpdatePhase.ready;
    } catch (e) {
      phase = MacUpdatePhase.idle;
      error = e is PlatformException && e.message?.isNotEmpty == true
          ? e.message
          : '更新未能下载并校验，请重试。';
    }
    _changed();
  }

  Future<void> install() async {
    if (phase != MacUpdatePhase.ready || release == null) return;
    error = null;
    phase = MacUpdatePhase.restarting;
    _changed();
    try {
      await _channel.invokeMethod<void>('install', {
        'version': release!.version.replaceFirst(RegExp(r'^v'), ''),
      });
    } catch (e) {
      phase = MacUpdatePhase.ready;
      error = e is PlatformException && e.message?.isNotEmpty == true
          ? e.message
          : '未能重启更新，请重试。';
      _changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _channel.setMethodCallHandler(null);
    super.dispose();
  }
}
