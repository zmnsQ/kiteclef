import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import '../core/native/native_bridge.dart';
import '../core/protocol/mobile_client.dart';
import '../session/rtc_session.dart';
import 'browser.dart';
import 'physical_pads.dart';

const _maxBytes = 1 << 30;
const _chunkSize = 12288;

enum TransferState {
  queued,
  offered,
  awaiting,
  running,
  paused,
  verifying,
  complete,
  rejected,
  interrupted,
  revoked,
  failed,
}

class FileTransfer {
  FileTransfer(
    this.id,
    this.name,
    this.size,
    this.digest,
    this.upload,
    this.peer,
    this.peerName,
    this.state, {
    this.path,
    DateTime? time,
  }) : time = time ?? DateTime.now();
  final String id, name, digest, peer, peerName;
  final bool upload;
  final int size;
  final DateTime time;
  String? path;
  TransferState state;
  int done = 0;
  int? outstanding;
  String? detail;
  bool get terminal => [
    TransferState.complete,
    TransferState.rejected,
    TransferState.interrupted,
    TransferState.revoked,
    TransferState.failed,
  ].contains(state);
  Json get offer => {
    'file_id': id,
    'name': name,
    'size': size,
    'sha256': digest,
  };
  Json get record => {
    ...offer,
    'upload': upload,
    if (upload && path != null)
      'source_slot': File(path!).parent.path.split('/').last,
    'peer': peer,
    'peerName': peerName,
    'state': state.name,
    'done': done,
    'time': time.toIso8601String(),
  };
  static FileTransfer fromRecord(Json row) {
    final t = FileTransfer(
      row['file_id'],
      row['name'],
      row['size'],
      row['sha256'],
      row['upload'],
      row['peer'],
      row['peerName'],
      TransferState.values.byName(row['state']),
      time: DateTime.parse(row['time']),
    );
    t.done = row['done'];
    return t;
  }
}

class PortRule {
  PortRule(
    this.id,
    this.name,
    this.local,
    this.remote,
    this.fromLocal, {
    this.enabled = false,
  });
  final String id, name;
  final int local, remote;
  final bool fromLocal;
  bool enabled;
  Json get record => {
    'id': id,
    'name': name,
    'local': local,
    'remote': remote,
    'fromLocal': fromLocal,
    'enabled': enabled,
  };
}

class _FileAccessChanged extends StateError {
  _FileAccessChanged() : super('文件授权已改变');
}

class _FileLease {
  _FileLease(this.room, this.valid) : epoch = room.permissionEpoch('file');
  final RtcSession room;
  final bool Function() valid;
  final int epoch;
  void check() {
    if (!valid() ||
        !room.ready ||
        room.ended ||
        room.permissionEpoch('file') != epoch) {
      throw _FileAccessChanged();
    }
  }

  Future<T> wait<T>(Future<T> future) async {
    try {
      final value = await future;
      check();
      return value;
    } catch (_) {
      check();
      rethrow;
    }
  }

  Future<void> send(String type, Json payload) {
    check();
    return wait(room.send(type, payload));
  }

  Future<String> digest(File file) async {
    check();
    final stream = file.openRead().map((chunk) {
      check();
      return chunk;
    });
    return (await wait(sha256.bind(stream).first)).toString();
  }
}

class ManagementController extends ChangeNotifier {
  ManagementController(
    String accountScope, {
    Future<String> Function()? documents,
  }) : _scope = sha256.convert(utf8.encode(accountScope)).toString(),
       _documents = documents ?? NativeBridge.documentsPath {
    initialized = _init().catchError((Object e) {
      error = '无法读取本机文件';
      _changed();
    });
  }
  late final PhysicalPads pads = PhysicalPads(_changed);
  final String _scope;
  final Future<String> Function() _documents;
  late final Future<void> initialized;
  Directory? _workspace;
  bool _disposed = false;
  RtcSession? _room;
  StreamSubscription<Json>? _frames;
  StreamSubscription<Uint8List>? _chunks;
  StreamSubscription<Json>? _fs;
  String remotePath = '', remoteError = '';
  List<Json>? remoteEntries;
  Completer<void>? _listing;
  String? _requestedPath;
  bool _fsTimedOut = false, _fsRetired = false;
  final _seenIds = <String>{}, _retiredIds = <String>{};
  RtcSession? _draining;
  _FileLease _lease(RtcSession s) => _FileLease(
    s,
    () => identical(_room, s) && !identical(_draining, s) && !_disposed,
  );
  bool _retired(String id, String peer) =>
      _retiredIds.contains(id) ||
      transfers.any(
        (t) => t.id == id && t.peer == peer && t.state == TransferState.revoked,
      );
  Future<void> _fileOperation(
    Future<void> Function(RtcSession, _FileLease) run,
  ) {
    final room = _room;
    if (room == null || identical(_draining, room)) {
      return Future.error(_FileAccessChanged());
    }
    final lease = _lease(room);
    return _serial(() async {
      lease.check();
      await run(room, lease);
    });
  }

  Future<bool> importForSend() async {
    final s = _room;
    if (s == null || !canSend) throw StateError('未授权发送文件');
    final lease = _lease(s);
    final file = await lease.wait(importFile());
    if (file == null) return false;
    lease.check();
    await queue(file);
    return true;
  }

  bool get canBrowse =>
      !_fsRetired &&
      _room != null &&
      _room!.fsAvailable &&
      _allows(_room!, false);
  bool get browsing => _listing != null;
  bool get advertisesFs => !_fsRetired && _room?.fsAvailable == true;

  Future<void> browse([String path = '']) async {
    final room = _room;
    if (room == null || !canBrowse) throw StateError('当前会话未授予目录浏览权限');
    if (!SharedLibrary.safePath(path, rootAllowed: true)) {
      throw StateError('目录路径无效');
    }
    if (_fsTimedOut) throw StateError('先重新连接设备，再读取目录');
    if (_listing != null) throw StateError('正在读取目录');
    final lease = _lease(room);
    final done = Completer<void>();
    _listing = done;
    _requestedPath = path;
    remoteError = '';
    _changed();
    final reply = done.future.timeout(const Duration(seconds: 8));
    // Register an error listener before sending so a simultaneous disconnect
    // cannot surface a completion error before this method reaches await.
    unawaited(reply.catchError((Object _) {}));
    try {
      await lease.wait(
        room.sendFs({
          'method': 'fs.list',
          'params': {'path': path},
        }),
      );
      await lease.wait(reply);
    } on TimeoutException {
      _fsTimedOut = true;
      remoteError = '目录请求超时，重新连接后可重试';
      rethrow;
    } finally {
      if (identical(_listing, done)) {
        _listing = null;
        _requestedPath = null;
        _changed();
      }
    }
  }

  Future<void> _fsMessage(
    RtcSession room,
    Json message,
    _FileLease lease,
  ) async {
    if (_fsRetired || !room.fsAvailable || room.ended || !room.ready) return;
    if (message.containsKey('method')) {
      if (!_allows(room, true)) throw StateError('对端未获本机文件读取授权');
      final params = message['params'];
      if (message.length != 2 ||
          message['method'] != 'fs.list' ||
          params is! Json ||
          params.length != 1 ||
          params['path'] is! String) {
        throw const FormatException('仅支持读取共享目录');
      }
      final entries = await lease.wait(
        SharedLibrary(
          Directory('${_base.path}/Files'),
        ).list(params['path'], check: lease.check),
      );
      if (identical(_room, room) && _allows(room, true)) {
        await lease.wait(room.sendFs({'result': 'entries', 'data': entries}));
      }
    } else {
      final pending = _listing, path = _requestedPath;
      if (pending == null ||
          pending.isCompleted ||
          path == null ||
          !_allows(room, false)) {
        return;
      }
      remoteEntries = SharedLibrary.readEntries(message, path);
      remotePath = path;
      pending.complete();
      _changed();
    }
  }

  final transfers = <FileTransfer>[], rules = <PortRule>[];
  final library = <File>[];
  String? error;
  Future<void> _operations = Future.value();
  Future<void> _writes = Future.value();
  int _pendingEvents = 0;
  String? get peerName => _room?.ended == false ? _room?.peerName : null;
  int get pendingOffers => transfers
      .where(
        (t) =>
            t.peer == _room?.peer &&
            !t.upload &&
            t.state == TransferState.awaiting,
      )
      .length;
  bool get canSend => _room != null && _allows(_room!, true);
  bool get canReceive => _room != null && _allows(_room!, false);
  bool hasFileAccess(RtcSession room) =>
      identical(_room, room) && (canSend || canReceive);
  bool canForwardPads(RtcSession room) =>
      identical(_room, room) && pads.canForward;

  bool _allows(RtcSession s, bool send) =>
      !identical(_draining, s) &&
      !s.ended &&
      s.ready &&
      s.grants.contains(s.host == send ? 'file.read' : 'file.write');
  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _init() async {
    final root = await _documents();
    final workspace = Directory('$root/RemoteDesktop/$_scope');
    await workspace.create(recursive: true);
    final normalized = await workspace.resolveSymbolicLinks();
    final realRoot = await Directory(root).resolveSymbolicLinks();
    if (normalized != '$realRoot/RemoteDesktop/$_scope') {
      throw StateError('无效的文稿目录');
    }
    _workspace = Directory(normalized);
    final state = File('$normalized/.management.json');
    if (await FileSystemEntity.type(state.path, followLinks: false) ==
        FileSystemEntityType.file) {
      final data = jsonDecode(await state.readAsString()) as Json;
      for (final item in (data['history'] ?? []) as List) {
        final t = FileTransfer.fromRecord(Json.from(item));
        if (!t.terminal) t.state = TransferState.interrupted;
        final slot = item['source_slot'];
        if (t.upload &&
            slot is String &&
            (validDeviceId(slot) || RegExp(r'^[0-9a-f]{64}$').hasMatch(slot)) &&
            _validName(t.name)) {
          t.path = '$normalized/Files/$slot/${t.name}';
        }
        transfers.add(t);
      }
      for (final row in (data['rules'] ?? []) as List) {
        rules.add(
          PortRule(
            row['id'],
            row['name'],
            row['local'],
            row['remote'],
            row['fromLocal'],
            enabled: row['enabled'] == true,
          ),
        );
      }
    }
    await refreshLibrary();
    _changed();
  }

  Directory get _base => _workspace ?? (throw StateError('本机文稿未就绪'));
  Future<void> _persist() {
    if (_workspace == null) return Future.value();
    final snapshot = jsonEncode({
      'history': transfers.take(120).map((t) => t.record).toList(),
      'rules': rules.map((r) => r.record).toList(),
    });
    final file = File('${_base.path}/.management.json');
    _writes = _writes.catchError((Object _) {}).then((_) async {
      final tmp = File('${file.path}.${newId()}');
      await tmp.writeAsString(snapshot, flush: true);
      await tmp.rename(file.path);
    });
    return _writes;
  }

  Future<void> refreshLibrary() async {
    final workspace = _workspace;
    if (workspace == null) return;
    final dir = Directory('${workspace.path}/Files');
    await dir.create(recursive: true);
    if (await dir.resolveSymbolicLinks() != dir.path) {
      throw StateError('无效的文件夹');
    }
    final found = <File>[];
    await for (final child in dir.list(followLinks: false)) {
      if (child is! Directory) continue;
      await for (final entry in child.list(followLinks: false)) {
        if (entry is File && !entry.uri.pathSegments.last.startsWith('.')) {
          found.add(entry);
        }
      }
    }
    found.sort(
      (a, b) => a.uri.pathSegments.last.compareTo(b.uri.pathSegments.last),
    );
    library
      ..clear()
      ..addAll(found);
    _changed();
  }

  Future<File?> importFile() async {
    await initialized;
    final path = await NativeBridge.pickFile();
    if (path == null) return null;
    return importCopy(File(path));
  }

  Future<File> importCopy(File source) async {
    await initialized;
    final name = source.uri.pathSegments.last;
    if (!_validName(name) || await source.length() > _maxBytes) {
      throw StateError('文件名无效或文件超过 1 GiB');
    }
    final dir = Directory('${_base.path}/Files/${newId()}');
    await dir.create(recursive: true);
    if (await dir.resolveSymbolicLinks() != dir.path) {
      throw StateError('无效的目标路径');
    }
    final part = File('${dir.path}/.import');
    await source.copy(part.path);
    final saved = await part.rename('${dir.path}/$name');
    await refreshLibrary();
    return saved;
  }

  static bool _validName(String name) =>
      name.trim().isNotEmpty &&
      !name.startsWith('.') &&
      utf8.encode(name).length <= 200 &&
      !name.contains(RegExp(r'[/:\\\x00-\x1f\x7f]'));

  void attach(RtcSession? room) {
    if (identical(_room, room) || _disposed) return;
    _detach();
    _room = room;
    pads.attach(room);
    if (room == null || room.ended) return;
    room.onFileRevoked = () => _revokeFile(room);
    room.addListener(_sessionState);
    _fs = room.fsEvents.listen(
      (message) => _enqueue(room, (lease) => _fsMessage(room, message, lease)),
    );
    _frames = room.data.stream.listen((f) {
      if ((f['type'] as String?)?.startsWith('file.') == true) {
        final id = f['payload']?['file_id'];
        if (id is String) {
          if (_retired(id, room.peer)) return;
          if (f['type'] == 'file.offer') _seenIds.add(id);
        }
        _enqueue(room, (lease) => _handle(room, f, lease));
      }
    });
    _chunks = room.binary.stream.listen(
      (bytes) => _enqueue(room, (lease) => _chunk(room, bytes, lease)),
    );
  }

  Future<void> _revokeFile(RtcSession room) {
    if (!identical(room, _room)) return Future.value();
    _draining = room;
    _fsRetired = true;
    final doomed = transfers
        .where(
          (t) =>
              t.peer == room.peer &&
              (!t.terminal ||
                  (t.state == TransferState.interrupted ||
                      t.state == TransferState.failed)),
        )
        .toList();
    _retiredIds.addAll(_seenIds);
    _retiredIds.addAll(doomed.map((t) => t.id));
    _seenIds.clear();
    for (final t in doomed) {
      t.state = TransferState.revoked;
      t.outstanding = null;
    }
    final listing = _listing;
    _listing = null;
    _requestedPath = null;
    remotePath = '';
    remoteEntries = null;
    remoteError = '';
    if (listing != null && !listing.isCompleted) {
      listing.completeError(_FileAccessChanged());
    }
    _changed();
    // This barrier only joins locally queued work. Never wait for a response from
    // the peer while the RTC layer is waiting to acknowledge this revocation.
    return _serial(() async {
      for (final t in doomed.where((t) => !t.upload)) {
        if (_workspace == null) continue;
        final dir = _receiptDirectory(t);
        if (await FileSystemEntity.type(dir.path, followLinks: false) !=
                FileSystemEntityType.directory ||
            await dir.resolveSymbolicLinks() != dir.path) {
          continue;
        }
        final part = File('${dir.path}/.partial');
        if (await FileSystemEntity.type(part.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await part.delete();
        }
        if (await dir.list(followLinks: false).isEmpty) await dir.delete();
      }
      await _persist();
      if (identical(_draining, room)) _draining = null;
      _changed();
    });
  }

  Directory _receiptDirectory(FileTransfer t) {
    final key = sha256
        .convert(
          utf8.encode('${t.peer}/${t.id}/${t.digest}/${t.size}/${t.name}'),
        )
        .toString();
    return Directory('${_base.path}/Files/$key');
  }

  void _sessionState() {
    if (_room?.ended == true) {
      _detach();
    }
    _changed();
  }

  void _detach() {
    _room?.onFileRevoked = null;
    _room?.removeListener(_sessionState);
    _seenIds.clear();
    _retiredIds.clear();
    _fsRetired = false;
    _draining = null;
    pads.attach(null);
    unawaited(_fs?.cancel());
    _fs = null;
    final pending = _listing;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('会话已结束'));
    }
    _listing = null;
    _requestedPath = null;
    _fsTimedOut = false;
    remoteEntries = null;
    remotePath = '';
    remoteError = '';
    _room = null;
    unawaited(_frames?.cancel());
    unawaited(_chunks?.cancel());
    _frames = null;
    _chunks = null;
    bool dirty = false;
    for (final t in transfers.where((t) => !t.terminal)) {
      t.state = TransferState.interrupted;
      dirty = true;
    }
    if (dirty) {
      unawaited(
        _persist().catchError((Object _) {
          error = '历史记录保存失败';
        }),
      );
      _changed();
    }
  }

  Future<void> _serial(Future<void> Function() run) {
    final result = _operations.then((_) => run());
    _operations = result.catchError((Object _) {});
    return result;
  }

  void _enqueue(RtcSession room, Future<void> Function(_FileLease) run) {
    if (identical(_draining, room)) return;
    final lease = _lease(room);
    if (++_pendingEvents > 128) {
      _pendingEvents--;
      room.fail('文件通道请求过多');
      return;
    }
    unawaited(
      _serial(() async {
        await initialized;
        if (!identical(room, _room) || room.ended) return;
        try {
          lease.check();
          await run(lease);
        } on _FileAccessChanged {
          return;
        } catch (e) {
          error = '文件通道数据或磁盘操作失败';
          room.fail(error!);
          _changed();
        }
      }).whenComplete(() => _pendingEvents--),
    );
  }

  FileTransfer? _lookup(String id, bool upload) => transfers
      .where((t) => t.id == id && t.upload == upload && !t.terminal)
      .firstOrNull;
  Future<void> queue(File f) => _fileOperation((s, lease) async {
    await lease.wait(initialized);
    if (!_allows(s, true)) throw StateError('请连接具备发送权限的设备');
    if (!library.any((entry) => entry.path == f.path) ||
        await lease.wait(f.resolveSymbolicLinks()) != f.path) {
      throw StateError('请选择本机文件库中的文件');
    }
    if (transfers.where((t) => !t.terminal).length >= 64) {
      throw StateError('传输队列已满');
    }
    final stat = await lease.wait(f.stat());
    if (stat.type != FileSystemEntityType.file || stat.size > _maxBytes) {
      throw StateError('文件超过 1 GiB 或不可读取');
    }
    final hash = await lease.digest(f);
    if (s != _room || !_allows(s, true)) throw StateError('会话已结束');
    transfers.insert(
      0,
      FileTransfer(
        newId(),
        f.uri.pathSegments.last,
        stat.size,
        hash,
        true,
        s.peer,
        s.peerName,
        TransferState.queued,
        path: f.path,
      ),
    );
    _changed();
    await lease.wait(_persist());
    await _next(s, lease);
  });
  bool canRetry(FileTransfer t) =>
      canSend &&
      t.upload &&
      t.peer == _room?.peer &&
      t.path != null &&
      [TransferState.interrupted, TransferState.failed].contains(t.state);
  Future<void> retry(FileTransfer t) => _fileOperation((s, lease) async {
    if (!canRetry(t)) throw StateError('请重新连接原设备后重试');
    final f = File(t.path!);
    if (!library.any((e) => e.path == f.path) ||
        await lease.wait(f.resolveSymbolicLinks()) != f.path ||
        await lease.wait(f.length()) != t.size ||
        await lease.digest(f) != t.digest) {
      throw StateError('来源文件已移动或修改，请重新选择');
    }
    if (s != _room || !canRetry(t)) throw StateError('会话已结束');
    t.state = TransferState.queued;
    t.outstanding = null;
    t.detail = null;
    _changed();
    await lease.wait(_persist());
    await _next(s, lease);
  });
  Future<void> _next(RtcSession s, _FileLease lease) async {
    lease.check();
    if (s != _room || !_allows(s, true)) return;
    if (transfers.any(
      (t) => t.upload && !t.terminal && t.state != TransferState.queued,
    )) {
      return;
    }
    final t = transfers.reversed
        .where(
          (t) =>
              t.upload && t.state == TransferState.queued && t.peer == s.peer,
        )
        .firstOrNull;
    if (t == null) return;
    t.state = TransferState.offered;
    _changed();
    try {
      _seenIds.add(t.id);
      await lease.send('file.offer', t.offer);
    } on _FileAccessChanged {
      rethrow;
    } catch (_) {
      t.state = TransferState.failed;
      _changed();
      await lease.wait(_persist());
      rethrow;
    }
  }

  Future<void> _handle(RtcSession s, Json f, _FileLease lease) async {
    validateChannelFrame(f);
    if (f['sid'] != s.sid || f['generation'] != s.generation) {
      throw StateError('会话已变更');
    }
    final type = f['type'] as String,
        p = f['payload'] as Json,
        id = p['file_id'] as String;
    if (_retired(id, s.peer)) return;
    if (s.livePermissions && (f['permission_epoch'] ?? 0) != lease.epoch) {
      return;
    }
    if (!_allows(s, type == 'file.result' || type == 'file.accept')) {
      throw StateError('文件方向未获准');
    }
    switch (type) {
      case 'file.offer':
        if (!_validName(p['name']) || p['size'] > _maxBytes) {
          throw StateError('文件信息无效');
        }
        final old = _lookup(id, false);
        if (old != null) {
          if (old.digest != p['sha256'] ||
              old.size != p['size'] ||
              old.name != p['name']) {
            throw StateError('文件信息已改变');
          }
          if (old.state == TransferState.running) await _ack(s, old, lease);
          return;
        }
        if (transfers.any((t) => !t.upload && !t.terminal)) {
          await lease.send('file.result', {
            'file_id': id,
            'status': 'rejected',
          });
          return;
        }
        transfers.insert(
          0,
          FileTransfer(
            id,
            p['name'],
            p['size'],
            p['sha256'],
            false,
            s.peer,
            s.peerName,
            TransferState.awaiting,
          ),
        );
        _changed();
      case 'file.accept':
        final t = _lookup(id, true);
        if (t == null) throw StateError('未知的发送任务');
        final offset = p['next_offset'] as int;
        if (offset < 0 ||
            offset > t.size ||
            (t.state != TransferState.offered && t.outstanding != offset)) {
          throw StateError('接收偏移无效');
        }
        t.done = offset;
        if (t.state != TransferState.paused) await _sendNext(s, t, lease);
        _changed();
      case 'file.commit':
        final t = _lookup(id, false);
        if (t == null || t.state != TransferState.running || t.done != t.size) {
          throw StateError('尚未收齐文件');
        }
        t.state = TransferState.verifying;
        _changed();
        final partial = File(t.path!);
        final ok = await lease.digest(partial) == t.digest;
        final alreadyPublished = partial.uri.pathSegments.last == t.name;
        if (ok && !alreadyPublished) {
          final dest = File('${partial.parent.path}/${t.name}');
          if (await lease.wait(
                FileSystemEntity.type(dest.path, followLinks: false),
              ) !=
              FileSystemEntityType.notFound) {
            throw StateError('目标文件已存在');
          }
          lease.check();
          // Atomic publication is synchronous with the granted epoch on this isolate.
          partial.renameSync(dest.path);
          t.path = dest.path;
        } else if (!ok && !alreadyPublished) {
          await lease.wait(partial.delete());
        }
        t.state = ok ? TransferState.complete : TransferState.failed;
        if (!ok) t.detail = '校验失败';
        await lease.send('file.result', {
          'file_id': id,
          'status': ok ? 'complete' : 'failed',
        });
        await lease.wait(_persist());
        await lease.wait(refreshLibrary());
        _changed();
      case 'file.result':
        final t = _lookup(id, true);
        if (t == null) throw StateError('未知的文件结果');
        if (p['status'] == 'complete' && t.state != TransferState.verifying) {
          throw StateError('文件尚未确认');
        }
        t.state = switch (p['status']) {
          'complete' => TransferState.complete,
          'rejected' => TransferState.rejected,
          _ => TransferState.failed,
        };
        _changed();
        await lease.wait(_persist());
        await _next(s, lease);
    }
  }

  Future<void> _sendNext(RtcSession s, FileTransfer t, _FileLease lease) async {
    if (t.done == t.size) {
      t.state = TransferState.verifying;
      await lease.send('file.commit', {'file_id': t.id});
      return;
    }
    final handle = await File(t.path!).open();
    try {
      lease.check();
      await lease.wait(handle.setPosition(t.done));
      final count = math.min(_chunkSize, t.size - t.done);
      final data = await lease.wait(handle.read(count));
      if (data.length != count) throw StateError('来源文件已改变');
      t.state = TransferState.running;
      t.outstanding = t.done + count;
      lease.check();
      await lease.wait(
        s.sendChunk(
          FileChunk(s.sid, s.generation, t.id, t.done, data).encode(),
        ),
      );
    } finally {
      await handle.close();
    }
  }

  Future<void> pause(FileTransfer t) => _fileOperation((s, lease) async {
    if (t.state == TransferState.running && t.upload) {
      t.state = TransferState.paused;
      _changed();
    }
  });
  Future<void> resume(FileTransfer t) => _fileOperation((s, lease) async {
    if (!_allows(s, true) || t.state != TransferState.paused) {
      return;
    }
    t.state = TransferState.running;
    if (t.done == t.outstanding) await _sendNext(s, t, lease);
    _changed();
  });
  Future<void> accept(FileTransfer t) => _fileOperation((s, lease) async {
    if (!_allows(s, false) ||
        t.state != TransferState.awaiting ||
        t.peer != s.peer) {
      throw StateError('接收请求已失效');
    }
    final dir = _receiptDirectory(t);
    await lease.wait(dir.create(recursive: true));
    if (await lease.wait(dir.resolveSymbolicLinks()) != dir.path) {
      throw StateError('无效的接收路径');
    }
    final dest = File('${dir.path}/${t.name}');
    final target = await lease.wait(
      FileSystemEntity.type(dest.path, followLinks: false),
    );
    if (target != FileSystemEntityType.notFound) {
      if (target != FileSystemEntityType.file ||
          await lease.wait(dest.length()) != t.size ||
          await lease.digest(dest) != t.digest) {
        throw StateError('接收位置存在其他文件');
      }
      // The receiver published these exact bytes before the final response was
      // lost. Finish the repeated handshake without overwriting its copy.
      t.path = dest.path;
      t.done = t.size;
      t.state = TransferState.running;
      _changed();
      await _ack(s, t, lease);
      return;
    }
    final partial = File('${dir.path}/.partial');
    final kind = await lease.wait(
      FileSystemEntity.type(partial.path, followLinks: false),
    );
    if (kind == FileSystemEntityType.notFound) {
      await lease.wait(partial.create(exclusive: true));
    } else if (kind != FileSystemEntityType.file) {
      throw StateError('接收路径不可用');
    }
    final length = await lease.wait(partial.length());
    if (length > t.size) throw StateError('本地暂存大小无效');
    t.path = partial.path;
    t.done = length;
    t.state = TransferState.running;
    _changed();
    await _ack(s, t, lease);
  });
  Future<void> reject(FileTransfer t) => _fileOperation((s, lease) async {
    if (t.state != TransferState.awaiting) return;
    await lease.send('file.result', {'file_id': t.id, 'status': 'rejected'});
    t.state = TransferState.rejected;
    _changed();
    await lease.wait(_persist());
  });
  Future<void> _chunk(RtcSession s, Uint8List bytes, _FileLease lease) async {
    if (!_allows(s, false)) throw StateError('未授权接收');
    final chunk = FileChunk.decode(bytes), t = _lookup(chunk.fileId, false);
    if (_retired(chunk.fileId, s.peer)) return;
    if (t == null ||
        chunk.sessionId != s.sid ||
        chunk.generation != s.generation ||
        t.state != TransferState.running ||
        chunk.offset != t.done ||
        chunk.content.length > t.size - t.done) {
      throw StateError('文件块顺序或范围错误');
    }
    await lease.wait(
      File(
        t.path!,
      ).writeAsBytes(chunk.content, mode: FileMode.append, flush: true),
    );
    t.done += chunk.content.length;
    await _ack(s, t, lease);
    _changed();
  }

  Future<void> _ack(RtcSession s, FileTransfer t, _FileLease lease) =>
      lease.send('file.accept', {'file_id': t.id, 'next_offset': t.done});

  Future<void> addRule(
    String name,
    int local,
    int remote,
    bool fromLocal,
  ) async {
    await initialized;
    if (name.trim().isEmpty ||
        name.length > 48 ||
        local < 1 ||
        local > 65535 ||
        remote < 1 ||
        remote > 65535) {
      throw StateError('请填写名称及有效端口（1–65535）');
    }
    if (rules.any(
      (r) =>
          r.fromLocal == fromLocal &&
          (fromLocal ? r.local == local : r.remote == remote),
    )) {
      throw StateError('此方向的监听端口已被使用');
    }
    if (rules.length >= 64) throw StateError('最多可保存 64 条规则');
    rules.add(PortRule(newId(), name.trim(), local, remote, fromLocal));
    await _persist();
    _changed();
  }

  Future<void> setRuleEnabled(PortRule rule, bool enable) async {
    rule.enabled = enable;
    await _persist();
    _changed();
  }

  Future<void> removeRule(PortRule rule) async {
    rules.remove(rule);
    await _persist();
    _changed();
  }

  @override
  void dispose() {
    _disposed = true;
    _detach();
    pads.dispose();
    super.dispose();
  }

  /// Detach can enqueue the final interrupted-transfer record. Wait for that
  /// record before a test removes the temporary documents directory.
  @visibleForTesting
  Future<void> get pendingStorage async {
    await _operations;
    await _writes;
  }
}
