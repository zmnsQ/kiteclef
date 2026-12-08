import 'dart:async';

import 'package:flutter/services.dart';

import '../rpc/node_rpc_client.dart' show userActionError;
import 'desk_controller.dart';

/// Mirrors only the approved directions, and takes a fresh baseline on enable.
class SessionClipboard {
  SessionClipboard(this.d) {
    d.addListener(_changed);
    _changed();
    _timer = Timer.periodic(const Duration(milliseconds: 650), (_) => _sync());
  }
  final DeskController d;
  late final Timer _timer;
  bool _busy = false, _disposed = false, _initialized = false;
  String? _last, _scopeKey;
  Object? _seen;
  void dispose() {
    _disposed = true;
    d.removeListener(_changed);
    _timer.cancel();
  }

  String? get _current =>
      !_disposed &&
          d.ready &&
          d.clipboardSync &&
          d.clipboardAutoIsolated &&
          (d.canSend('clipboard') || d.canReceive('clipboard'))
      ? '${d.sid}/${d.canSend('clipboard')}/${d.canReceive('clipboard')}'
      : null;
  String? _trackScope() {
    final scope = _current;
    if (_scopeKey != scope) {
      _scopeKey = scope;
      _initialized = false;
      _last = null;
    }
    if (scope == null) {
      _seen = d.clips.where((v) => v['inbound'] == true).firstOrNull;
    }
    return scope;
  }

  void _changed() {
    final scope = _trackScope();
    if (scope != null &&
        (!_initialized ||
            !identical(
              _seen,
              d.clips.where((v) => v['inbound'] == true).firstOrNull,
            ))) {
      unawaited(_sync());
    }
  }

  Future<void> _sync() async {
    final scope = _trackScope();
    if (_busy || scope == null) return;
    _busy = true;
    try {
      if (!_initialized) {
        final baseline = d.canSend('clipboard')
            ? (await Clipboard.getData(Clipboard.kTextPlain))?.text
            : null;
        if (_current != scope) return;
        _last = baseline;
        _initialized = true;
      }
      final inbound = d.clips.where((v) => v['inbound'] == true).firstOrNull;
      if (d.canReceive('clipboard') &&
          inbound != null &&
          !identical(_seen, inbound)) {
        _seen = inbound;
        _last = inbound['text'] as String;
        await Clipboard.setData(ClipboardData(text: _last!));
      }
      if (_current != scope || !d.canSend('clipboard')) return;
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (_current == scope && text != null && text != _last) {
        _last = text;
        if (text.runes.length <= 2048) await d.clipboard(text);
      }
    } catch (e) {
      if (_current == scope) {
        d.clipboardSync = false;
        d.changed();
        d.alert(userActionError(e), kind: NoticeKind.error);
      }
    } finally {
      _busy = false;
    }
  }
}
