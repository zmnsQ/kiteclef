import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class TrayBridge extends ChangeNotifier {
  TrayBridge({this.channel = const MethodChannel('dev.remotedesktop/tray')});
  final MethodChannel channel;
  bool closeToTray = true, available = false;
  bool _disposed = false;
  (bool, bool, bool)? _last;

  Future<void> initialize({
    required Future<void> Function() toggleIncoming,
    required Future<void> Function() checkUpdates,
  }) async {
    channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'toggleIncoming':
          await toggleIncoming();
        case 'checkUpdates':
          await checkUpdates();
        default:
          throw MissingPluginException(call.method);
      }
    });
    try {
      final enabled = await channel.invokeMethod<bool>('getCloseToTray');
      if (!_disposed && enabled != null) {
        closeToTray = enabled;
        available = true;
        notifyListeners();
      }
    } on MissingPluginException {
      // Linux and Flutter test embeddings can run without a system tray.
    } on PlatformException {
      // The native shell can be temporarily unavailable.
    }
  }

  Future<void> sync({
    required bool online,
    required bool incoming,
    required bool canToggle,
  }) async {
    final next = (online, incoming, canToggle);
    if (!available || _disposed || next == _last) return;
    _last = next;
    try {
      await channel.invokeMethod<void>('sync', {
        'online': online,
        'incoming': incoming,
        'canToggle': canToggle,
      });
    } on PlatformException {
      _last = null;
    }
  }

  Future<void> setCloseToTray(bool value) async {
    final enabled = await channel.invokeMethod<bool>('setCloseToTray', value);
    if (enabled != null && !_disposed) {
      closeToTray = enabled;
      notifyListeners();
    }
  }

  Future<void> openLink(Uri url) async {
    if (url.scheme != 'https' || url.host.isEmpty || url.userInfo.isNotEmpty) {
      throw const FormatException('更新链接无效');
    }
    await channel.invokeMethod<void>('openHttps', url.toString());
  }

  @override
  void dispose() {
    _disposed = true;
    channel.setMethodCallHandler(null);
    super.dispose();
  }
}
