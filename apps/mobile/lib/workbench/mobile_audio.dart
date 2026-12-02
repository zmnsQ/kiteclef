import 'dart:async';

import 'package:webview_flutter/webview_flutter.dart';

import '../core/native/native_bridge.dart';

/// Per-session permission gate for the app-owned RTC document. The host configures
/// the WebView navigation allowlist and calls setEnabled only from its local HUD.
class MobileAudioGate {
  MobileAudioGate({
    required this.canSend,
    required this.setTrack,
    this.requestPermission = NativeBridge.requestMicrophone,
  });

  final bool Function() canSend;
  final Future<bool> Function(bool) setTrack;
  final Future<bool> Function() requestPermission;

  int _generation = 0;
  bool _permissionWindow = false, _closed = false;
  bool enabled = false;
  Future<bool>? _opening;

  bool accepts(Set<WebViewPermissionResourceType> resources) =>
      !_closed &&
      _permissionWindow &&
      canSend() &&
      resources.length == 1 &&
      resources.contains(WebViewPermissionResourceType.microphone);

  void onPermissionRequest(WebViewPermissionRequest request) {
    unawaited(accepts(request.types) ? request.grant() : request.deny());
  }

  Future<bool> setEnabled(bool value) {
    if (!value) {
      _opening = null;
      return _setEnabled(false);
    }
    final pending = _opening;
    if (pending != null) return pending;
    late Future<bool> opening;
    opening = _setEnabled(true).whenComplete(() {
      if (identical(_opening, opening)) _opening = null;
    });
    return _opening = opening;
  }

  Future<bool> _setEnabled(bool value) async {
    if (_closed) return false;
    final generation = ++_generation;
    _permissionWindow = false;
    if (!value) {
      enabled = false;
      await setTrack(false);
      return false;
    }
    if (!canSend()) throw StateError('当前会话未协商麦克风上行');
    if (enabled) return true;
    final approved = await requestPermission();
    if (_closed || generation != _generation) return false;
    if (!approved) throw StateError('系统未授权使用麦克风');
    if (!canSend()) throw StateError('音频授权已结束');
    _permissionWindow = true;
    try {
      final started = await setTrack(true);
      if (_closed || generation != _generation) return false;
      if (!canSend()) {
        await setTrack(false);
        return false;
      }
      enabled = started;
      return enabled;
    } catch (_) {
      if (!_closed && generation == _generation) {
        // A late WebView permission dialog may complete after the command timed
        // out. Invalidate the pending acquisition inside the page as well.
        try {
          await setTrack(false);
        } catch (_) {}
      }
      rethrow;
    } finally {
      if (generation == _generation) _permissionWindow = false;
    }
  }

  /// The media track ended, or the document moved to the background.
  void didStop() {
    _generation++;
    _opening = null;
    _permissionWindow = enabled = false;
  }

  /// A native permission dialog can outlive the foreground activity. Ignore
  /// its late result and release any capture already started in the WebView.
  Future<void> suspend() async {
    if (_closed || (_opening == null && !enabled)) return;
    await setEnabled(false);
  }

  /// Session teardown must also call window.mobileAudio.close() before closing
  /// the peer connection; it synchronously stops any active capturing track.
  void close() {
    _closed = true;
    didStop();
  }
}
