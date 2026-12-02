import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../core/protocol/wire.dart' show Json, decodeWire;

/// Wire constants from crates/terminal/src/protocol.rs.
const terminalChannel = 'rd.term.v1';
const terminalDataLimit = 16 * 1024;
const _requestLimit = 24 * 1024;
const terminalResponseLimit = 128 * 1024;

class TerminalException implements Exception {
  const TerminalException(this.code, this.message);
  final String code, message;
  @override
  String toString() => message;
}

class TerminalTab {
  const TerminalTab({
    required this.id,
    required this.number,
    required this.title,
    required this.shell,
    required this.cwd,
    required this.cols,
    required this.rows,
    required this.attached,
    required this.uptimeMs,
    required this.state,
    this.exitCode,
    this.failure,
    required this.firstSeq,
    required this.nextSeq,
  });

  final String id, title, shell, cwd, state;
  final int number, cols, rows, uptimeMs, firstSeq, nextSeq;
  final int? exitCode;
  final String? failure;

  /// Host-wide attachment status. The transport separately tracks this client's attachment.
  final bool attached;

  factory TerminalTab.fromJson(Json m) {
    final state = m['state'];
    if (state is! Json ||
        !const {'running', 'exited', 'failed'}.contains(state['state'])) {
      throw const FormatException('终端状态无效');
    }
    final first = _uint(m['first_seq']), next = _uint(m['next_seq']);
    if (first > next || m['attached'] is! bool) {
      throw const FormatException('终端状态无效');
    }
    final exit = state['state'] == 'exited' ? state['code'] : null;
    if (state['state'] == 'exited' &&
        (exit is! int || exit < -2147483648 || exit > 2147483647)) {
      throw const FormatException('终端退出码无效');
    }
    return TerminalTab(
      id: _termId(m['term_id']),
      number: _uint(m['number']),
      title: m['title'] as String,
      shell: m['shell'] as String,
      cwd: m['cwd'] as String,
      cols: _dimension(m['cols']),
      rows: _dimension(m['rows']),
      attached: m['attached'],
      uptimeMs: _uint(m['uptime_ms']),
      state: state['state'],
      exitCode: exit as int?,
      failure: state['state'] == 'failed' ? state['message'] as String : null,
      firstSeq: first,
      nextSeq: next,
    );
  }
}

class TerminalOutput {
  TerminalOutput({
    required this.id,
    this.seq,
    Uint8List? bytes,
    this.truncated = false,
    this.ended = false,
    this.error,
  }) : bytes = bytes ?? Uint8List(0);
  final String id;
  final int? seq;
  final Uint8List bytes;
  final bool truncated, ended;
  final String? error;
}

final _uuid = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
);
String _termId(dynamic id) {
  if (id is! String || !_uuid.hasMatch(id)) {
    throw const FormatException('终端标识无效');
  }
  return id;
}

int _uint(dynamic value) {
  if (value is! int || value < 0) throw const FormatException('终端数字无效');
  return value;
}

int _dimension(dynamic value) {
  if (value is! int || value < 1 || value > 32767) {
    throw const FormatException('终端尺寸无效');
  }
  return value;
}

String _title(String value) {
  if (value.trim().isEmpty ||
      utf8.encode(value).length > 256 ||
      RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(value)) {
    throw const FormatException('终端标题无效');
  }
  return value;
}

class _Request {
  _Request(this.op, this.expected, this.tab, this.cursor);
  final String op, expected;
  final String? tab;
  final int? cursor;
  final reply = Completer<Json>();
}

/// Viewer-side protocol adapter. Opening a channel sends no terminal request.
/// Call write only for fresh, user-originated foreground input. Operations are
/// correlated once, with no reconnect replay or implicit retry of PTY mutations.
class TerminalTransport {
  TerminalTransport({
    required Future<void> Function(String wire) sendWire,
    required this._authorized,
    this._inForeground,
    void Function()? onProtocolFailure,
    Duration responseTimeout = const Duration(seconds: 10),
  }) : _send = sendWire,
       _onFailure = onProtocolFailure,
       _timeout = responseTimeout;
  final Future<void> Function(String wire) _send;
  final bool Function() _authorized;
  final bool Function()? _inForeground;
  final void Function()? _onFailure;
  final Duration _timeout;
  final _available = StreamController<bool>.broadcast(),
      _events = StreamController<TerminalOutput>.broadcast();
  final _pending = <int, _Request>{};
  final _cursors = <String, int>{};
  final _changingAttachments = <String>{};
  final _writing = <String>{};
  bool _connected = false, _disposed = false;
  int _connectionEpoch = 0;
  int _nextId = 0;
  bool get available => !_disposed && _connected && _authorized();
  Stream<bool> get availability => _available.stream;
  Stream<TerminalOutput> get events => _events.stream;

  /// Called only by the authenticated RTC owner on channel/permission changes.
  void setConnected(bool open) {
    if (_disposed) return;
    final next = open && _authorized();
    if (next == _connected) return;
    _connected = next;
    if (!next) _release(const TerminalException('closed', '终端连接已断开'));
    _available.add(next);
  }

  void _release(Object error) {
    _connectionEpoch++;
    _cursors.clear();
    _changingAttachments.clear();
    _writing.clear();
    final requests = _pending.values.toList();
    _pending.clear();
    for (final req in requests) {
      if (!req.reply.isCompleted) req.reply.completeError(error);
    }
  }

  void _fail(Object error) {
    if (_disposed || !_connected) return;
    _connected = false;
    _release(error);
    _available.add(false);
    _onFailure?.call();
  }

  Future<Json> _request(
    String op,
    String expected, {
    String? id,
    Json fields = const {},
    int? cursor,
  }) async {
    if (op != 'term.detach' && _inForeground?.call() == false) {
      throw const TerminalException('permission_denied', '请在前台操作终端');
    }
    if (!available) {
      throw const TerminalException('permission_denied', '当前会话未开放终端');
    }
    if (_pending.length >= 32) {
      throw const TerminalException('busy', '请稍候再进行终端操作');
    }
    if (_nextId == 0xffffffff) {
      throw const TerminalException('closed', '请重新连接终端');
    }
    if (id != null) _termId(id);
    final n = ++_nextId;
    final raw = jsonEncode({
      'v': terminalChannel,
      'id': n,
      'op': op,
      'term_id': ?id,
      ...fields,
    });
    if (utf8.encode(raw).length > _requestLimit) {
      throw const FormatException('终端请求过大');
    }
    final req = _Request(op, expected, id, cursor);
    _pending[n] = req;
    final reply = req.reply.future.timeout(
      _timeout,
      onTimeout: () {
        final e = const TerminalException('timeout', '终端没有及时响应，请重新连接');
        _fail(e);
        throw e;
      },
    );
    // Send and receive have independent completion queues. Register the reply
    // listener first, including for immediate native-channel teardown.
    unawaited(
      Future<void>.sync(() => _send(raw)).then<void>(
        (_) {},
        onError: (Object error) {
          if (identical(_pending[n], req) && !req.reply.isCompleted) {
            _fail(error);
          }
        },
      ),
    );
    try {
      return await reply;
    } finally {
      _pending.remove(n);
    }
  }

  Future<List<TerminalTab>> list() async {
    final result = await _request('term.list', 'term.list');
    return (result['tabs'] as List)
        .map((e) => TerminalTab.fromJson(e as Json))
        .toList(growable: false);
  }

  Future<TerminalTab> open({
    String? title,
    String? cwd,
    int cols = 80,
    int rows = 24,
  }) async => TerminalTab.fromJson(
    (await _request(
      'term.open',
      'term.info',
      fields: {
        if (title != null) 'title': _title(title),
        'cwd': ?cwd,
        'cols': _dimension(cols),
        'rows': _dimension(rows),
      },
    ))['term'],
  );
  Future<TerminalTab> attach(String termId, {int? sinceSeq}) async {
    final epoch = _connectionEpoch;
    _termId(termId);
    if (sinceSeq != null) _uint(sinceSeq);
    if (!_changingAttachments.add(termId)) {
      throw const TerminalException('busy', '正在切换终端');
    }
    try {
      return TerminalTab.fromJson(
        (await _request(
          'term.attach',
          'term.info',
          id: termId,
          cursor: sinceSeq,
          fields: {'since_seq': ?sinceSeq},
        ))['term'],
      );
    } finally {
      if (epoch == _connectionEpoch) _changingAttachments.remove(termId);
    }
  }

  Future<void> detach(String termId) async {
    await _endSubscription(termId, 'term.detach');
  }

  Future<void> closeTab(String termId) async {
    await _endSubscription(termId, 'term.close');
  }

  Future<void> _endSubscription(String id, String op) async {
    final epoch = _connectionEpoch;
    _termId(id);
    if (!_changingAttachments.add(id)) {
      throw const TerminalException('busy', '正在切换终端');
    }
    try {
      await _request(op, 'term.ack', id: id);
    } finally {
      if (epoch == _connectionEpoch) _changingAttachments.remove(id);
    }
  }

  Future<TerminalTab> resize(String termId, int cols, int rows) async =>
      TerminalTab.fromJson(
        (await _request(
          'term.resize',
          'term.info',
          id: termId,
          fields: {'cols': _dimension(cols), 'rows': _dimension(rows)},
        ))['term'],
      );
  Future<TerminalTab> rename(String termId, String title) async =>
      TerminalTab.fromJson(
        (await _request(
          'term.rename',
          'term.info',
          id: termId,
          fields: {'title': _title(title)},
        ))['term'],
      );
  Future<TerminalTab> status(String termId) async => TerminalTab.fromJson(
    (await _request('term.status', 'term.info', id: termId))['term'],
  );
  Future<void> write(String termId, Uint8List data) async {
    final epoch = _connectionEpoch;
    if (!available) {
      throw const TerminalException('permission_denied', '当前会话未开放终端');
    }
    if (!_cursors.containsKey(termId) ||
        _changingAttachments.contains(termId)) {
      throw const TerminalException('not_attached', '先连接此终端标签');
    }
    if (data.isEmpty || data.length > terminalDataLimit) {
      throw const FormatException('单次终端输入须为 1 至 16384 字节');
    }
    if (!_writing.add(termId)) {
      throw const TerminalException('busy', '正在等待上一段终端输入的确认');
    }
    try {
      await _request(
        'term.data',
        'term.ack',
        id: termId,
        fields: {'data': base64Encode(data)},
      );
    } finally {
      if (epoch == _connectionEpoch) _writing.remove(termId);
    }
  }

  void receive(String wire) {
    if (!available) return;
    try {
      if (wire.length > terminalResponseLimit ||
          utf8.encode(wire).length > terminalResponseLimit) {
        throw const FormatException('终端响应过大');
      }
      final f = decodeWire(wire);
      if (f['v'] != terminalChannel) throw const FormatException('未知的终端协议版本');
      final op = f['op'] as String;
      final id = f['id'];
      if (id == null) {
        _output(op, f);
        return;
      }
      if (id is! int || id < 0 || id > 0xffffffff) {
        throw const FormatException('终端响应编号无效');
      }
      final req = _pending[id];
      if (req == null || req.reply.isCompleted) return;
      if (op == 'term.error') {
        if (req.op == 'term.data' &&
            const {
              'permission_denied',
              'not_attached',
              'closed',
              'not_found',
            }.contains(f['code'])) {
          _cursors.remove(req.tab);
        }
        req.reply.completeError(
          TerminalException(f['code'] as String, f['message'] as String),
        );
        return;
      }
      if (op != req.expected) throw const FormatException('终端响应类型不匹配');
      if (op == 'term.info') {
        final tab = TerminalTab.fromJson(f['term'] as Json);
        if (req.tab != null && tab.id != req.tab) {
          throw const FormatException('终端标签不匹配');
        }
        if (req.op == 'term.attach') {
          if (!tab.attached || (req.cursor ?? tab.firstSeq) > tab.nextSeq) {
            throw const FormatException('终端订阅确认无效');
          }
          _cursors[tab.id] = req.cursor ?? tab.firstSeq;
        }
      } else if (op == 'term.list') {
        final tabs = f['tabs'] as List;
        final ids = <String>{};
        for (final t in tabs) {
          if (!ids.add(TerminalTab.fromJson(t as Json).id)) {
            throw const FormatException('重复终端标签');
          }
        }
      } else if (op == 'term.ack') {
        if (_termId(f['term_id']) != req.tab) {
          throw const FormatException('终端确认属于其他标签');
        }
        if (req.op == 'term.detach' || req.op == 'term.close') {
          _cursors.remove(req.tab);
        }
      }
      req.reply.complete(f);
    } catch (e) {
      _fail(e);
    }
  }

  void _output(String op, Json f) {
    if (op == 'term.error' && f['term_id'] == null) {
      throw TerminalException(f['code'] as String, f['message'] as String);
    }
    final id = _termId(f['term_id']);
    final expected = _cursors[id];
    if (expected == null) return;
    if (op == 'term.end' || op == 'term.error') {
      _cursors.remove(id);
      _events.add(
        TerminalOutput(
          id: id,
          ended: true,
          error: op == 'term.error' ? f['message'] as String : null,
        ),
      );
      return;
    }
    if (op != 'term.data') throw const FormatException('未知的终端消息');
    final seq = _uint(f['seq']),
        encoded = f['data'] as String,
        truncated = f['truncated'] as bool;
    if (encoded.length > ((terminalDataLimit + 2) ~/ 3) * 4) {
      throw const FormatException('终端数据过大');
    }
    final bytes = base64Decode(encoded);
    if (bytes.isEmpty ||
        bytes.length > terminalDataLimit ||
        base64Encode(bytes) != encoded ||
        seq < expected ||
        (seq > expected && !truncated)) {
      throw const FormatException('终端输出或游标无效');
    }
    final next = seq + bytes.length;
    if (next <= seq) throw const FormatException('终端游标超过范围');
    _cursors[id] = next;
    _events.add(
      TerminalOutput(id: id, seq: seq, bytes: bytes, truncated: truncated),
    );
  }

  void dispose() {
    if (_disposed) return;
    setConnected(false);
    _disposed = true;
    unawaited(_events.close());
    unawaited(_available.close());
  }
}
