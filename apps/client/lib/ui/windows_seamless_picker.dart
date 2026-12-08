import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import '../state/desk_notice.dart';
import 'terminal.dart' show toolTitle;

typedef _PickerRow = (String id, String label);

String _pickerLabel(Object? value, String fallback, {int max = 98}) {
  final clean = toolTitle(value, fallback)
      .replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), ' ')
      .trim();
  return String.fromCharCodes(
    (clean.isEmpty ? fallback : clean).runes.take(max),
  );
}

/// Text for an attached window uses only known status fields. Do not pass a
/// peer's diagnostic string (which may contain private paths) to native UI.
String? windowsSeamlessInputHint(Obj status) {
  final attached = status['attached'];
  if (status['enabled'] != true || attached is! List || attached.isEmpty) {
    return null;
  }
  if (status['input_permission'] == false) {
    return '目前只能看。请在被控端检查系统的辅助功能和输入权限。';
  }
  if (status['control'] == false || status['direct_input'] == false) {
    return '目前只能看。被控端未开启该窗口的操作权限。';
  }
  final reason = status['reason'];
  if (reason is String && reason.trim().isNotEmpty) {
    return '被控端未执行刚才的窗口操作。请确认目标窗口还在，或关闭后重新打开该窗口。';
  }
  return null;
}

/// The HWND renderer only receives labels and indices, never window IDs.
/// A new inventory invalidates any queued action from a previous list.
class WindowsSeamlessRows {
  List<_PickerRow> _rows = const [];
  int revision = 0;

  List<String> get labels => _rows.map((row) => row.$2).toList(growable: false);

  void replace(Obj status) {
    final attached = {
      if (status['attached'] case final List list)
        for (final item in list.whereType<Obj>()) item['window_id'],
    };
    final seen = <String>{};
    final next = <_PickerRow>[];
    if ((status['enabled'], status['windows']) case (true, final List list)) {
      for (final item in list.whereType<Obj>().take(128)) {
        final id = item['window_id'];
        if (id is! String ||
            id.isEmpty ||
            id.length > 180 ||
            attached.contains(id) ||
            !seen.add(id)) {
          continue;
        }
        next.add((
          id,
          '${_pickerLabel(item['app_name'], '共享应用', max: 32)} · ${_pickerLabel(item['title'], '窗口', max: 64)}',
        ));
      }
    }
    var unchanged = _rows.length == next.length;
    for (var i = 0; unchanged && i < next.length; i++) {
      unchanged = _rows[i] == next[i];
    }
    if (unchanged) return;
    _rows = next;
    revision++;
  }

  String? resolve(Object? rev, Object? index) =>
      rev is int &&
          rev == revision &&
          index is int &&
          index >= 0 &&
          index < _rows.length
      ? _rows[index].$1
      : null;
}

/// Separate native selector. It is not the remote media surface. The node
/// still owns the authenticated session plus each actually opened app window.
class WindowsSeamlessPicker {
  WindowsSeamlessPicker._(this.d, this.peer, this.attempt, this._proc)
    : _stdout = StreamIterator(_proc.stdout);

  static const _limit = 96 * 1024;
  static final _active = <DeskController, WindowsSeamlessPicker>{};
  static final _opening = <DeskController>{};
  final DeskController d;
  final String peer;
  final int attempt;
  final Process _proc;
  final StreamIterator<List<int>> _stdout;
  final WindowsSeamlessRows _rows = WindowsSeamlessRows();
  Timer? _timer;
  List<int> _chunk = const [];
  int _offset = 0;
  bool _busy = false, _closed = false, _focus = false;
  DateTime? _lastRefresh;
  String? _lastRender, _operationError, _inputHint;
  String? _firstSid;

  bool get _ownsAttempt => d.toolWindowAlive && d.sessionAttempt == attempt;
  bool get _current => _ownsAttempt && !d.isSessionHost && d.peer == peer;
  bool get _authorized =>
      _current &&
      d.ready &&
      d.sid != null &&
      (_firstSid == null || _firstSid == d.sid) &&
      d.scopes.contains('seamless') &&
      d.sessionExtensions.contains('rd.seamless.v1');

  static Future<bool> open(
    DeskController d, {
    required String peer,
    required String title,
  }) async {
    if (!Platform.isWindows ||
        !d.toolWindowAlive ||
        d.isSessionHost ||
        d.peer != peer) {
      return false;
    }
    final attempt = d.sessionAttempt;
    if (_active[d] case final existing?) {
      if (existing.peer == peer && existing.attempt == attempt) {
        existing._focus = true;
        unawaited(existing._pump());
        return true;
      }
      await existing._dispose();
    }
    if (!_opening.add(d)) return true;
    WindowsSeamlessPicker? view;
    try {
      final directory = File(Platform.resolvedExecutable).parent.path;
      final helper = File(
        '$directory${Platform.pathSeparator}rd-seamless-window.exe',
      );
      if (!await helper.exists()) return false;
      final proc = await Process.start(
        helper.path,
        const ['--seamless-picker'],
        runInShell: false,
        workingDirectory: directory,
        includeParentEnvironment: false,
        environment: {
          if (Platform.environment['SystemRoot'] case final root?)
            'SystemRoot': root,
        },
      );
      final window = WindowsSeamlessPicker._(d, peer, attempt, proc);
      view = window;
      unawaited(proc.stderr.drain<void>());
      final opened = await window._call('open', {
        'title': _pickerLabel(title, '融合桌面'),
      });
      if (opened['native_window_id'] is! int ||
          opened['native_window_id'] == 0) {
        await window._dispose();
        return false;
      }
      if (!window._ownsAttempt) {
        await window._dispose();
        return true;
      }
      _active[d] = window;
      window._timer = Timer.periodic(
        const Duration(milliseconds: 180),
        (_) => unawaited(window._pump()),
      );
      unawaited(window._pump());
      return true;
    } catch (_) {
      await view?._dispose();
      return false;
    } finally {
      _opening.remove(d);
    }
  }

  Future<Uint8List> _read(int count) async {
    final out = Uint8List(count);
    var total = 0;
    while (total < count) {
      if (_offset == _chunk.length) {
        if (!await _stdout.moveNext()) {
          throw const FormatException('picker closed');
        }
        _chunk = _stdout.current;
        _offset = 0;
        continue;
      }
      final take = math.min(count - total, _chunk.length - _offset);
      out.setRange(total, total + take, _chunk, _offset);
      _offset += take;
      total += take;
    }
    return out;
  }

  Future<Obj> _call(String op, [Obj args = const {}]) async {
    final data = utf8.encode(jsonEncode({'op': op, ...args}));
    if (data.isEmpty || data.length > _limit) {
      throw const FormatException('invalid picker request');
    }
    _proc.stdin.add(
      (ByteData(8)..setUint32(0, data.length)).buffer.asUint8List(),
    );
    _proc.stdin.add(data);
    const deadline = Duration(seconds: 2);
    await _proc.stdin.flush().timeout(deadline);
    return (() async {
      final header = ByteData.sublistView(await _read(8));
      final length = header.getUint32(0);
      if (length == 0 || length > _limit || header.getUint32(4) != 0) {
        throw const FormatException('invalid picker response');
      }
      final reply = jsonDecode(utf8.decode(await _read(length)));
      if (reply is! Obj || reply['ok'] != true) {
        throw const FormatException('picker operation failed');
      }
      return reply;
    })().timeout(deadline);
  }

  Future<void> _refresh() async {
    _lastRefresh = DateTime.now();
    if (!_authorized) {
      _rows.replace({});
      _inputHint = null;
      return;
    }
    final sid = d.sid!;
    _firstSid ??= sid;
    final status = await d
        .active('seamless.status')
        .timeout(const Duration(seconds: 3));
    final current = _authorized && sid == d.sid ? status : <String, dynamic>{};
    _rows.replace(current);
    _inputHint = windowsSeamlessInputHint(current);
  }

  Future<void> _render() async {
    final status = !_current
        ? d.toolEndMessage(attempt, peer, 'seamless') ?? '本次工具连接已结束'
        : !d.ready
        ? '正在连接，请稍候'
        : !_authorized
        ? '对方节点未提供本次融合桌面访问'
        : _operationError ??
              _inputHint ??
              (_rows.labels.isEmpty ? '等待对方共享新窗口' : '选择窗口后点击独立打开');
    final payload = <String, dynamic>{
      'revision': _rows.revision,
      'status': _pickerLabel(status, '融合桌面'),
      'rows': _rows.labels,
      'can_open': _authorized && _rows.labels.isNotEmpty,
    };
    final encoded = jsonEncode(payload);
    if (encoded == _lastRender) return;
    await _call('update', payload);
    _lastRender = encoded;
  }

  Future<void> _attach(Object? revision, Object? index) async {
    if (!_authorized) return;
    final selected = _rows.resolve(revision, index);
    final sid = d.sid;
    if (selected == null) return;
    try {
      await _refresh();
      if (!_authorized ||
          d.sid != sid ||
          _rows.resolve(revision, index) != selected) {
        return;
      }
      await d
          .active('seamless.window.attach', {'window_id': selected})
          .timeout(const Duration(seconds: 4));
      _operationError = null;
      await _refresh();
    } catch (e) {
      _operationError = userActionError(e);
    }
  }

  Future<void> _pump() async {
    if (_busy || _closed) return;
    _busy = true;
    try {
      if (!_ownsAttempt) {
        await _dispose();
        return;
      }
      if (_focus) {
        _focus = false;
        await _call('focus');
      }
      if (!_authorized ||
          _lastRefresh == null ||
          DateTime.now().difference(_lastRefresh!) >=
              const Duration(seconds: 1)) {
        try {
          await _refresh();
        } catch (e) {
          _rows.replace({});
          _inputHint = null;
          _operationError = userActionError(e);
        }
      }
      await _render();
      final result = await _call('poll');
      switch (result['intent']) {
        case {'kind': 'open', 'revision': final revision, 'index': final index}:
          await _attach(revision, index);
          await _render();
        case {'kind': 'refresh'}:
          _lastRefresh = null;
          _operationError = null;
        case {'kind': 'end'}:
          if (_current && d.sessionCapability == 'seamless')
            await d.disconnect();
          await _dispose();
        case {'kind': 'closed'}:
          // Closing the selection panel does not close either remote app.
          await _dispose();
      }
    } catch (_) {
      if (_ownsAttempt) {
        d.alert('独立融合桌面窗口已关闭。可从设备页重新打开。', kind: NoticeKind.warning);
      }
      await _dispose();
    } finally {
      _busy = false;
    }
  }

  Future<void> _dispose() async {
    if (_closed) return;
    _closed = true;
    _active.removeWhere((_, item) => identical(item, this));
    _timer?.cancel();
    _proc.kill();
    try {
      await _stdout.cancel();
      await _proc.stdin.close().timeout(const Duration(seconds: 1));
    } catch (_) {
      // Only the private selector process is disposed, not the signed session.
    }
  }
}
