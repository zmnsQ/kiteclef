import 'dart:async';

import 'package:flutter/services.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';

/// Win32 renders this panel in the existing process. Dart owns the authenticated
/// tool controller and translates only actions from the latest rendered rows.
class WindowsUsbToolWindow {
  WindowsUsbToolWindow._(this.id, this.d, this.current, this.onClose);
  static const _channel = MethodChannel('dev.remotedesktop/windows-usb-tool');
  static final _byPeer = <String, WindowsUsbToolWindow>{};
  static int _serial = 0;

  final int id;
  final DeskController d;
  final bool Function() current;
  final Future<void> Function() onClose;
  final List<(Obj, String?, Obj)> _rows = [];
  Timer? _timer;
  int _revision = 0, _mutation = 0;
  bool _closed = false, _busy = false, _reading = false;
  Obj _status = {};
  String? _error;
  bool get _ready =>
      current() &&
      d.sid != null &&
      d.ready &&
      d.scopes.contains('usb') &&
      d.sessionExtensions.contains('usb');

  static Future<bool> open({
    required String peer,
    required String title,
    required DeskController controller,
    required bool Function() current,
    required Future<void> Function() onClose,
  }) async {
    final prior = _byPeer[peer];
    if (prior != null && prior.current() && !prior._closed) {
      await _channel.invokeMethod<void>('focus', {'id': prior.id});
      return true;
    }
    if (prior != null) {
      await prior._dispose();
    }
    final panel = WindowsUsbToolWindow._(++_serial, controller, current, onClose);
    _byPeer[peer] = panel;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments;
      if (args is! Map) return;
      final matching = _byPeer.values.where((w) => w.id == args['id']).firstOrNull;
      if (matching == null || matching._closed) return;
      switch (call.method) {
        case 'closed':
          await matching._dispose(notifyNative: false, disconnect: true);
        case 'refresh':
          await matching._load(refresh: true);
        case 'toggle':
          if (args['revision'] == matching._revision) {
            await matching._run('publish', {
              'enabled': matching._status['published'] != true,
            });
          }
        case 'act':
          final i = args['row'];
          if (args['revision'] != matching._revision ||
              i is! int || i < 0 || i >= matching._rows.length) {
            return;
          }
          final (_, op, params) = matching._rows[i];
          if (op != null) await matching._run(op, params);
      }
    });
    try {
      if (await _channel.invokeMethod<bool>('open', {'id': panel.id, 'title': title}) != true) {
        await panel._dispose(notifyNative: false);
        return false;
      }
    } on MissingPluginException {
      await panel._dispose(notifyNative: false);
      return false;
    } on PlatformException {
      await panel._dispose(notifyNative: false);
      return false;
    }
    if (panel._closed) return true;
    controller.addListener(panel._changed);
    panel._timer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(panel._load());
    });
    panel._changed();
    return true;
  }

  void _changed() {
    if (!_closed) unawaited(_load(refresh: _status.isEmpty));
  }

  Future<void> _dispose({bool notifyNative = true, bool disconnect = false}) async {
    if (_closed) return;
    _closed = true;
    _byPeer.removeWhere((_, w) => identical(w, this));
    _timer?.cancel();
    d.removeListener(_changed);
    if (notifyNative) {
      try {
        await _channel.invokeMethod<void>('hide', {'id': id});
      } on PlatformException {
        // The engine may be tearing down.
      }
    }
    if (disconnect && current()) await onClose();
  }

  Future<void> _load({bool refresh = false}) async {
    if (_closed || _reading || _busy) return;
    if (!_ready) {
      _status = {};
      await _render();
      return;
    }
    _reading = true;
    final stamp = _mutation;
    try {
      final value = await d.active(refresh ? 'usb.refresh' : 'usb.status');
      if (_ready && !_closed && !_busy && stamp == _mutation) {
        _status = value;
        _error = null;
      }
    } catch (e) {
      if (!_closed && current() && stamp == _mutation) {
        _error = userActionError(e);
      }
    } finally {
      _reading = false;
    }
    if (!_closed && !_busy) await _render();
  }

  Future<void> _run(String op, Obj params) async {
    if (_closed || _busy || !_ready) return;
    _mutation++;
    _busy = true;
    _error = null;
    try {
      await _render();
      if (!_closed && _ready) {
        final value = await d.active('usb.$op', params);
        if (!_closed && _ready) _status = value;
      }
    } catch (e) {
      if (!_closed && current()) _error = userActionError(e);
    } finally {
      _busy = false;
    }
    if (!_closed) await _render();
  }

  Future<void> _render() async {
    final local = _status['local'] as Map?;
    final canShare = local?['can_export'] == true;
    final canMount = local?['can_import'] == true;
    final now = <(Obj, String?, Obj)>[];
    bool listed(String name, String id) =>
        _status[name] is List && (_status[name] as List).contains(id);
    void rows(Object? raw, bool here) {
      if (raw is! List) return;
      for (final row in raw.whereType<Map>().take(128)) {
        final key = row['bus_id'];
        final name = row['name'] is String ? row['name'] as String : 'USB 设备';
        final mounts = _status['mounts'];
        final mount = mounts is List && key is String
            ? mounts.whereType<Map>().where((m) =>
                m['bus_id'] == key &&
                m['direction'] == (here ? 'export' : 'import')).firstOrNull
            : null;
        final state = switch (mount?['state']) {
          'attached' => '已挂载',
          'detaching' => '正在释放',
          'negotiating' => '正在连接',
          _ => key is String && listed('waiting', key) ? '等待对方' : '',
        };
        String? op;
        var button = '不可操作';
        if (key is String) {
          final binding = local?['export_binding'];
          if (here && listed('offered', key)) {
            op = 'unshare';
            button = '收回共享';
          } else if (!here && (listed('imports', key) || listed('waiting', key))) {
            op = 'unmount';
            button = listed('waiting', key) ? '取消请求' : '安全卸载';
          } else if (here && canShare &&
              (binding is! Map || binding[key] != 'unavailable')) {
            op = 'offer';
            button = '共享给对端';
          } else if (!here && canMount) {
            op = 'mount';
            button = '挂载到本机';
          }
        }
        now.add((
          {
            'label': '${here ? "本机 → 对端" : "对端 → 本机"} · $name · ${state.isEmpty ? button : state}',
            'button': button,
            'enabled': _ready && !_busy && op != null,
          },
          op,
          {'bus_id': key, if (op == 'mount') 'expected_offer': row['offer']},
        ));
      }
    }

    if (_ready) {
      rows(local?['devices'], true);
      rows(_status['remote'], false);
    }
    final next = now.map((r) => r.$1).toList(growable: false);
    final changed = now.length != _rows.length ||
        List.generate(now.length, (i) => i).any((i) {
          if (i >= _rows.length) return true;
          final a = now[i], b = _rows[i];
          return a.$1['label'] != b.$1['label'] ||
              a.$1['enabled'] != b.$1['enabled'] ||
              a.$2 != b.$2 ||
              a.$3['bus_id'] != b.$3['bus_id'] ||
              a.$3['expected_offer'] != b.$3['expected_offer'];
        });
    if (changed) {
      _rows
        ..clear()
        ..addAll(now);
      _revision++;
    }
    try {
      await _channel.invokeMethod<void>('update', {
        'id': id,
        'revision': _revision,
        'rows': next,
        'status': _error ??
            (!_ready
                ? (current() ? '正在连接 USB · 不启动远程画面' : 'USB 连接已结束')
                : _status['last_error'] != null
                ? '驱动未能完成操作，请检查占用与驱动。'
                : '本机导出${canShare ? "可用" : "未就绪"} · 本机挂载${canMount ? "可用" : "未就绪"}'),
        'toggle': _status['published'] == true ? '停止展示目录' : '向对端展示目录',
        'available': _ready && !_busy,
      });
    } on PlatformException {
      // Closing may race with the last paint. No device action is retried.
    }
  }
}
