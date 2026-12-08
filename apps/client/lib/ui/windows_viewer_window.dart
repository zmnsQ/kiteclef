import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../rpc/node_rpc_client.dart';
import '../rpc/windows_audio.dart';
import '../state/desk_controller.dart';

typedef ViewerInput = (String, Obj);

/// Only local HWND keyboard and pointer events are accepted. Commands never
/// include a path, a PID, or their own session selector.
List<ViewerInput> windowsViewerInput(Obj message, String sid) {
  if (message['window_id'] != sid || message['lease'] != 1) return const [];
  switch (message['event']) {
    case {'kind': 'release'}:
      return [
        ('input.state', {'keys': <int>[], 'buttons': <String>[]}),
      ];
    case {'kind': 'key', 'hid': final int usage, 'down': final bool down}
        when usage >= 4 && usage <= 231:
      return [
        ('input.key', {'usage': usage, 'down': down}),
      ];
    case final Obj event
        when const {
          'mouse_move',
          'mouse_drag',
          'mouse_down',
          'mouse_up',
          'scroll',
        }.contains(event['kind']):
      final x = event['nx'], y = event['ny'];
      if (x is! num ||
          y is! num ||
          !x.isFinite ||
          !y.isFinite ||
          x < 0 ||
          y < 0 ||
          x > 1 ||
          y > 1) {
        return const [];
      }
      final actions = <ViewerInput>[
        ('input.absolute', {'x': x, 'y': y}),
      ];
      final kind = event['kind'], button = event['button'];
      if (kind == 'mouse_up' || kind == 'mouse_down') {
        if (!const {'left', 'right', 'middle'}.contains(button)) {
          return const [];
        }
        actions.add((
          'input.button',
          {'button': button, 'down': kind == 'mouse_down'},
        ));
      } else if (kind == 'scroll') {
        final dx = event['dx'], dy = event['dy'];
        if (dx is! num || dy is! num || !dx.isFinite || !dy.isFinite) {
          return const [];
        }
        actions.add((
          'input.wheel',
          {
            'dx': dx.round().clamp(-120, 120),
            'dy': (-dy).round().clamp(-120, 120),
          },
        ));
      }
      return actions;
    default:
      return const [];
  }
}

/// Win32 viewer in the existing signed connection. Only the renderer is a
/// child process: it has no login, socket, token or remote file interface.
class WindowsViewerWindow {
  WindowsViewerWindow._(
    this.d,
    this.sid,
    this.attempt,
    this._proc,
    this._fallback,
  ) : _stdout = StreamIterator(_proc.stdout);

  static final _bySid = <String, WindowsViewerWindow>{};
  static final _opening = <String>{};
  static final _cancelOpening = <String>{};
  static const _maxMeta = 96 * 1024, _maxFrame = 4 * 1024 * 1024;
  final DeskController d;
  final String sid;
  final int attempt;
  final Process _proc;
  final void Function() _fallback;
  final StreamIterator<List<int>> _stdout;
  List<int> _chunk = const [];
  int _offset = 0, _drawn = -1, _geometry = 0;
  (int, int)? _raster;
  Timer? _ticker;
  StreamSubscription<Uint8List>? _pcm;
  WindowsAudioOutput? _audio;
  bool _suspending = false;
  bool _busy = false, _closed = false, _activate = true, _input = false;

  bool get _current =>
      d.sid == sid && d.sessionAttempt == attempt && !d.isSessionHost;
  bool get _canInput =>
      _current &&
      d.ready &&
      d.scopes.contains('input') &&
      d.inputDegradedReason == null &&
      !d.viewingMobile;
  Obj get _binding => {'window_id': sid, 'lease': 1};

  /// Returns the same live session to the Flutter workspace without hangup.
  static Future<void> hide(DeskController d) async {
    final sid = d.sid;
    if (sid == null) return;
    if (_opening.contains(sid)) _cancelOpening.add(sid);
    final current = _bySid[sid];
    if (current == null || !identical(current.d, d)) return;
    current._suspending = true;
    await current._releaseInput();
    await current._dispose();
  }

  static Future<bool> open(
    DeskController d,
    String title,
    void Function() fallback,
  ) async {
    final sid = d.sid, attempt = d.sessionAttempt;
    if (!Platform.isWindows || sid == null || d.isSessionHost) return false;
    if (_bySid[sid] case final existing?) {
      existing._activate = true;
      unawaited(existing._pump());
      return true;
    }
    if (!_opening.add(sid)) return true;
    WindowsViewerWindow? view;
    try {
      // Match the installed node and bundled renderer; no PATH search, no shell.
      final directory = File(Platform.resolvedExecutable).parent.path;
      final helper = File(
        '$directory${Platform.pathSeparator}rd-seamless-window.exe',
      );
      if (!await helper.exists()) return false;
      final child = await Process.start(
        helper.path,
        const ['--desktop-viewer'],
        runInShell: false,
        workingDirectory: directory,
        includeParentEnvironment: false,
        environment: {
          if (Platform.environment['SystemRoot'] case final root?)
            'SystemRoot': root,
        },
      );
      final window = WindowsViewerWindow._(d, sid, attempt, child, fallback);
      view = window;
      unawaited(child.stderr.drain<void>());
      if (!window._current || _cancelOpening.contains(sid)) {
        await window._dispose();
        return true;
      }
      final result = await window._call(
        'attach',
        extra: {
          'window': {
            'window_id': sid,
            'title': title
                .replaceAll(
                  RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'),
                  '',
                )
                .runes
                .take(90)
                .map(String.fromCharCode)
                .join(),
            'app_name': 'Kiteclef',
            'bundle_or_exe': 'local.ordinary.desktop-viewer',
            'bounds': {'x': 80, 'y': 80, 'w': 1040, 'h': 660},
            'scale': 1.0,
            'state': 'normal',
            'z_order': 0,
            'closable': true,
          },
        },
      );
      if (result['native_window_id'] is! int ||
          result['native_window_id'] == 0) {
        await window._dispose();
        return false;
      }
      if (!window._current || _cancelOpening.contains(sid)) {
        await window._dispose();
        return true;
      }
      _bySid[sid] = window;
      window._pcm = d.sound.stream.listen((bytes) {
        if (window._current && d.ready && d.scopes.contains('audio')) {
          window._audio?.add(bytes);
        }
      });
      d.addListener(window._changed);
      window._ticker = Timer.periodic(const Duration(milliseconds: 33), (_) {
        unawaited(window._pump());
      });
      window._changed();
      return true;
    } catch (_) {
      if (view != null) await view._dispose();
      return false;
    } finally {
      _opening.remove(sid);
      _cancelOpening.remove(sid);
    }
  }

  void _changed() {
    if (!_current) {
      unawaited(_dispose());
      return;
    }
    final audioAllowed = d.ready && d.scopes.contains('audio');
    if (audioAllowed && _audio == null) {
      final stream = WindowsAudioOutput(sid);
      _audio = stream;
      unawaited(stream.start(muted: d.viewerMuted).catchError((Object _) {}));
    } else if (!audioAllowed) {
      _stopAudio();
    }
    unawaited(_pump());
  }

  void _stopAudio() {
    final stream = _audio;
    _audio = null;
    if (stream != null) unawaited(stream.stop().catchError((Object _) {}));
  }

  Future<Uint8List> _read(int n) async {
    final bytes = Uint8List(n);
    var filled = 0;
    while (filled < n) {
      if (_offset == _chunk.length) {
        if (!await _stdout.moveNext()) {
          throw const FormatException('renderer closed');
        }
        _chunk = _stdout.current;
        _offset = 0;
        continue;
      }
      final take = math.min(n - filled, _chunk.length - _offset);
      bytes.setRange(filled, filled + take, _chunk, _offset);
      filled += take;
      _offset += take;
    }
    return bytes;
  }

  Future<Obj> _call(
    String method, {
    Obj extra = const {},
    List<int> body = const [],
  }) async {
    final meta = utf8.encode(
      jsonEncode({'op': method, 'binding': _binding, ...extra}),
    );
    if (body.length > _maxFrame || meta.length > _maxMeta) {
      throw const FormatException();
    }
    final length = ByteData(8)
      ..setUint32(0, meta.length)
      ..setUint32(4, body.length);
    _proc.stdin.add(length.buffer.asUint8List());
    _proc.stdin.add(meta);
    if (body.isNotEmpty) _proc.stdin.add(body);
    await _proc.stdin.flush().timeout(const Duration(seconds: 2));
    return (() async {
      final header = ByteData.sublistView(await _read(8));
      final count = header.getUint32(0);
      if (count == 0 || count > _maxMeta || header.getUint32(4) != 0) {
        throw const FormatException('invalid renderer record');
      }
      final reply = jsonDecode(utf8.decode(await _read(count)));
      if (reply case {'ok': final Obj result}) return result;
      throw const FormatException('renderer operation failed');
    })().timeout(const Duration(seconds: 2));
  }

  Future<void> _sendInput(String method, Obj params) async {
    // Re-check immediately before every action; the host also enforces grants
    // received over the current signed control channel.
    if (!_canInput || _closed || _suspending) return;
    await d.active(method, params).timeout(const Duration(seconds: 2));
  }

  Future<void> _releaseInput() async {
    if (!_input) return;
    _input = false;
    if (_canInput) {
      await d
          .active('input.state', {'keys': [], 'buttons': []})
          .timeout(const Duration(seconds: 2))
          .catchError((Object _) => <String, dynamic>{});
    }
  }

  Future<void> _pump() async {
    if (_closed || _busy || _suspending || !_current) return;
    _busy = true;
    try {
      if (_activate) {
        _activate = false;
        await _call('activate_desktop');
      }
      final event = await _call('poll');
      if (!_current || _closed || _suspending) return;
      if (event['intents'] case final List intents
          when intents.whereType<Obj>().any(
            (e) =>
                e['method'] == 'seamless.window.close' &&
                e['params'] is Obj &&
                (e['params'] as Obj)['window_id'] == sid &&
                (e['params'] as Obj)['lease'] == 1,
          )) {
        await _releaseInput();
        await _dispose();
        if (_current) await d.disconnect();
        return;
      }
      if (event['content_events'] case final List events) {
        for (final row in events.whereType<Obj>().take(97)) {
          final input = row['event'];
          if (row['kind'] == 'overflow' ||
              (input is Obj && input['kind'] == 'release')) {
            await _releaseInput();
            continue;
          }
          for (final (method, payload) in windowsViewerInput(row, sid)) {
            if (_closed || _suspending || !_canInput) break;
            _input = true;
            try {
              await _sendInput(method, payload);
            } catch (_) {
              await _releaseInput();
              break;
            }
          }
        }
      }
      final frame = d.preview.value;
      if (frame == null ||
          frame.id == _drawn ||
          frame.sid != sid ||
          !_current ||
          _closed ||
          !d.ready ||
          !d.scopes.contains('view')) {
        return;
      }
      final w = frame.width, h = frame.height;
      if (w == null ||
          h == null ||
          w <= 0 ||
          h <= 0 ||
          w > 8192 ||
          h > 8192 ||
          w * h > 12 * 1024 * 1024 ||
          frame.bytes.length > _maxFrame) {
        return;
      }
      if (_raster != (w, h)) {
        _raster = (w, h);
        _geometry++;
        await _releaseInput();
      }
      if (!_current || _closed || !d.ready || !d.scopes.contains('view')) {
        return;
      }
      await _call(
        'frame',
        extra: {
          'header': {
            ..._binding,
            'geometry': _geometry,
            'width': w,
            'height': h,
          },
        },
        body: frame.bytes,
      );
      _drawn = frame.id;
      if (_current && !_closed) {
        unawaited(
          d
              .active('preview.presented', {'frame_id': frame.id})
              .catchError((Object _) => <String, dynamic>{}),
        );
      }
    } catch (_) {
      final stillOwns = _current && !_closed && !_suspending;
      if (stillOwns) await _releaseInput();
      await _dispose();
      if (stillOwns && _current) _fallback();
    } finally {
      _busy = false;
    }
  }

  Future<void> _dispose() async {
    if (_closed) return;
    _closed = true;
    _bySid.removeWhere((_, item) => identical(item, this));
    _ticker?.cancel();
    d.removeListener(_changed);
    _stopAudio();
    await _pcm?.cancel();
    _proc.kill();
    try {
      await _stdout.cancel();
      await _proc.stdin.close().timeout(const Duration(seconds: 1));
    } catch (_) {
      // Renderer pipe has already exited; never retry or affect other SIDs.
    }
  }
}
