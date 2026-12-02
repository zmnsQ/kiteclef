import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:terminal_view/terminal_view.dart' as vt;

import 'terminal_transport.dart';

class _OutputSink implements Sink<String> {
  _OutputSink(this.addText);

  final void Function(String) addText;

  @override
  void add(String data) => addText(data);

  @override
  void close() {}
}

/// Retains a tab's VT parser, partial UTF-8 bytes and replay cursor together.
class TerminalPane {
  TerminalPane(this.info, this.onInput, this.onResize) {
    _reset();
  }

  TerminalTab info;
  final ValueChanged<String> onInput;
  final void Function(int, int) onResize;
  late vt.Terminal screen;
  late ByteConversionSink _decoder;
  bool attached = false;
  bool ended = false;
  bool missingHistory = false;
  bool _decoding = false;
  int? nextByte;
  String? outputError;

  void _reset() {
    screen = vt.Terminal(
      maxLines: 3000,
      onOutput: (text) {
        // Report only user input. Parser responses to replayed device output
        // must never become fresh input on a restored session.
        if (!_decoding) onInput(text);
      },
      onResize: (cols, rows, _, _) => onResize(cols, rows),
    );
    _decoder = const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(_OutputSink(screen.write));
  }

  void receive(int start, Uint8List bytes, bool truncated) {
    final cursor = nextByte;
    _decoding = true;
    try {
      if (truncated || (cursor != null && start > cursor)) {
        final width = screen.viewWidth;
        final height = screen.viewHeight;
        _decoder.close();
        screen.dispose();
        _reset();
        screen.resize(width, height);
        missingHistory = true;
      } else if (cursor != null && start < cursor) {
        if (start + bytes.length <= cursor) return;
        bytes = Uint8List.sublistView(bytes, cursor - start);
        start = cursor;
      }
      _decoder.add(bytes);
      nextByte = start + bytes.length;
    } finally {
      _decoding = false;
    }
  }

  void finish() {
    if (ended) return;
    ended = true;
    _decoding = true;
    try {
      _decoder.close();
    } finally {
      _decoding = false;
    }
  }

  void dispose() {
    finish();
    screen.dispose();
  }
}

/// A workspace belongs to one authenticated RTC session. No terminal is opened
/// on navigation. A device inventory lookup has no process-side effects.
class TerminalWorkspaceModel extends ChangeNotifier {
  TerminalWorkspaceModel(this.transport) {
    available = transport.available;
    _events = transport.events.listen(_receive);
    _availability = transport.availability.listen(_connection);
    if (available) unawaited(refresh());
  }

  final TerminalTransport transport;
  late final StreamSubscription<TerminalOutput> _events;
  late final StreamSubscription<bool> _availability;
  final _panes = <String, TerminalPane>{};
  final _tabs = <String, TerminalTab>{};
  final _observedAt = <String, DateTime>{};
  late bool available;
  bool busy = false;
  bool ctrl = false;
  String? problem;
  String? selectedId;
  bool _disposed = false;
  bool _foreground = true;
  int _generation = 0;
  int _inputGeneration = 0;
  Future<void> _writes = Future.value();
  Timer? _resizeTimer;

  List<TerminalTab> get tabs =>
      _tabs.values.toList()..sort((a, b) => a.number.compareTo(b.number));
  List<TerminalPane> get opened => _panes.values.toList(growable: false);
  TerminalPane? get selected => _panes[selectedId];
  bool get writable =>
      _foreground &&
      available &&
      !busy &&
      selected?.attached == true &&
      selected?.ended == false &&
      selected?.info.state == 'running';

  Duration uptime(TerminalTab tab, DateTime now) {
    final age = now.difference(_observedAt[tab.id] ?? now).inMilliseconds;
    return Duration(
      milliseconds:
          tab.uptimeMs +
          (available && tab.state == 'running' && age > 0 ? age : 0),
    );
  }

  void foreground(bool active) {
    if (_foreground == active) return;
    _foreground = active;
    _cancelInput();
    notifyListeners();
    if (active && available) unawaited(refresh());
  }

  void _cancelInput() {
    _inputGeneration++;
    ctrl = false;
    _resizeTimer?.cancel();
  }

  void _connection(bool online) {
    if (_disposed || available == online) return;
    available = online;
    _generation++;
    _cancelInput();
    busy = false;
    for (final pane in _panes.values) {
      pane.attached = false;
    }
    notifyListeners();
    if (online && _foreground) unawaited(refresh());
  }

  bool _live(int epoch) =>
      !_disposed && epoch == _generation && available && transport.available;

  Future<bool> _run(Future<void> Function(int) action) async {
    if (busy ||
        !available ||
        !transport.available ||
        !_foreground ||
        _disposed) {
      return false;
    }
    final epoch = _generation;
    busy = true;
    problem = null;
    notifyListeners();
    try {
      await action(epoch);
      return _live(epoch);
    } catch (_) {
      if (_live(epoch)) problem = '终端操作未完成，请刷新后重试';
      return false;
    } finally {
      if (_live(epoch)) {
        busy = false;
        notifyListeners();
      }
    }
  }

  void _record(TerminalTab tab) {
    _tabs[tab.id] = tab;
    _observedAt[tab.id] = DateTime.now();
    _panes[tab.id]?.info = tab;
  }

  void _removePane(String id) {
    _panes.remove(id)?.dispose();
    if (selectedId == id) {
      _cancelInput();
      selectedId = _panes.keys.lastOrNull;
    }
  }

  Future<bool> refresh() => _run((epoch) async {
    final tabs = await transport.list();
    if (!_live(epoch)) return;
    final present = tabs.map((tab) => tab.id).toSet();
    for (final id in _panes.keys.toList()) {
      if (!present.contains(id)) _removePane(id);
    }
    _tabs.clear();
    _observedAt.removeWhere((id, _) => !present.contains(id));
    for (final tab in tabs) {
      _record(tab);
    }
    // A new link reattaches only tabs explicitly opened on this page.
    for (final pane in opened) {
      if (!_live(epoch)) return;
      if (!pane.attached && !pane.ended) await _attach(pane, epoch);
    }
  });

  TerminalPane _pane(TerminalTab tab) => _panes.putIfAbsent(
    tab.id,
    () => TerminalPane(
      tab,
      (text) => _type(tab.id, text),
      (cols, rows) => _resize(tab.id, cols, rows),
    ),
  );

  Future<void> _attach(TerminalPane pane, int epoch) async {
    final info = await transport.attach(pane.info.id, sinceSeq: pane.nextByte);
    if (!_live(epoch)) {
      // If navigation disposed the page while the attach ACK was pending,
      // release the new subscription without closing the host's process.
      if (_disposed && transport.available) {
        await transport.detach(info.id).catchError((Object _) {});
      }
      return;
    }
    pane.attached = true;
    pane.outputError = null;
    _record(info);
  }

  Future<bool> create() => _run((epoch) async {
    final tab = await transport.open();
    if (!_live(epoch)) return;
    _record(tab);
    _select(tab.id);
    await _attach(_pane(tab), epoch);
  });

  Future<bool> select(String id) => _run((epoch) async {
    final tab = _tabs[id];
    if (tab == null) return;
    _select(id);
    final pane = _pane(tab);
    if (!pane.attached && !pane.ended) await _attach(pane, epoch);
  });

  void _select(String id) {
    if (selectedId != id) _cancelInput();
    selectedId = id;
  }

  Future<bool> rename(String id, String title) => _run((epoch) async {
    final info = await transport.rename(id, title);
    if (_live(epoch)) _record(info);
  });

  Future<bool> leave(List<String> ids, {required bool stop}) async {
    // A severed connection has already released its subscriptions.
    if (!available && !stop) {
      for (final id in ids) {
        _removePane(id);
      }
      notifyListeners();
      return true;
    }
    return _run((epoch) async {
      for (final id in List.of(ids)) {
        if (!_live(epoch)) return;
        if (stop) {
          await transport.closeTab(id);
          if (!_live(epoch)) return;
          _tabs.remove(id);
          _observedAt.remove(id);
        } else if (_panes[id]?.attached == true) {
          await transport.detach(id);
          if (!_live(epoch)) return;
        }
        _removePane(id);
      }
    });
  }

  void toggleCtrl() {
    if (!writable) return;
    ctrl = !ctrl;
    notifyListeners();
  }

  Future<void> pasteFrom(Future<String?> Function() readClipboard) async {
    if (!writable) return;
    final token = _inputGeneration;
    try {
      final text = await readClipboard();
      if (!_disposed && token == _inputGeneration && text != null) paste(text);
    } catch (_) {
      if (!_disposed && token == _inputGeneration) {
        problem = '剪贴板暂不可用';
        notifyListeners();
      }
    }
  }

  void paste(String text) {
    if (!writable || text.isEmpty) return;
    if (ctrl) toggleCtrl();
    selected!.screen.paste(text);
  }

  void _type(String id, String text) {
    if (id != selectedId || !writable || text.isEmpty) return;
    if (ctrl) {
      ctrl = false;
      notifyListeners();
      if (text.length == 1) {
        final c = text.toUpperCase().codeUnitAt(0);
        if (c >= 64 && c <= 95) text = String.fromCharCode(c & 31);
        if (c == 63) text = '\x7f';
      }
    }
    final bytes = utf8.encode(text);
    final token = _inputGeneration;
    final pane = selected;
    _writes = _writes.then((_) async {
      for (var offset = 0; offset < bytes.length; offset += terminalDataLimit) {
        if (_disposed ||
            token != _inputGeneration ||
            !writable ||
            !transport.available ||
            selected != pane) {
          return;
        }
        final end = (offset + terminalDataLimit).clamp(0, bytes.length);
        try {
          await transport.write(id, Uint8List.sublistView(bytes, offset, end));
        } catch (_) {
          if (!_disposed && token == _inputGeneration) {
            _cancelInput();
            problem = '输入未获确认，请检查远端后再继续';
            notifyListeners();
          }
          return;
        }
      }
    });
  }

  void _resize(String id, int cols, int rows) {
    if (id != selectedId || cols <= 0 || rows <= 0 || !available) return;
    _resizeTimer?.cancel();
    final epoch = _generation;
    _resizeTimer = Timer(const Duration(milliseconds: 120), () async {
      final pane = _panes[id];
      if (!_live(epoch) ||
          selectedId != id ||
          pane?.attached != true ||
          pane!.ended ||
          !_foreground ||
          (pane.info.cols == cols && pane.info.rows == rows)) {
        return;
      }
      try {
        final info = await transport.resize(id, cols, rows);
        if (_live(epoch) && _panes[id] == pane) _record(info);
      } catch (_) {
        if (_live(epoch)) {
          problem = '窗口尺寸未同步';
          notifyListeners();
        }
      }
    });
  }

  void _receive(TerminalOutput event) {
    final pane = _panes[event.id];
    if (_disposed || !available || pane == null) return;
    if (event.error != null) {
      pane.attached = false;
      pane.outputError = '输出已中断，请刷新后重新连接';
      notifyListeners();
      return;
    }
    if (event.ended) {
      pane.finish();
      notifyListeners();
      unawaited(_status(pane, _generation));
    } else if (event.seq != null && !pane.ended) {
      final oldScreen = pane.screen;
      pane.receive(event.seq!, event.bytes, event.truncated);
      if (oldScreen != pane.screen) notifyListeners();
    }
  }

  Future<void> _status(TerminalPane pane, int epoch) async {
    try {
      final tab = await transport.status(pane.info.id);
      if (!_live(epoch) || _panes[tab.id] != pane) return;
      _record(tab);
      notifyListeners();
    } catch (_) {
      if (_live(epoch)) {
        problem = '进程已结束，退出状态暂未获取';
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelInput();
    unawaited(_availability.cancel());
    unawaited(_events.cancel());
    for (final pane in _panes.values) {
      if (available && transport.available && pane.attached) {
        unawaited(transport.detach(pane.info.id).catchError((Object _) {}));
      }
      pane.dispose();
    }
    super.dispose();
  }
}
