import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:remote_mobile/core/native/native_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/management/management.dart';
import 'package:remote_mobile/management/browser.dart';
import 'package:remote_mobile/management/physical_pads.dart';
import 'package:remote_mobile/session/rtc_session.dart';

class _Peer extends ChangeNotifier implements RtcSession {
  _Peer(this.host, this.sid);
  @override
  final bool host;
  @override
  final String sid;
  @override
  bool ready = true;
  void stateChanged() => notifyListeners();
  @override
  bool ended = false;
  final id = newId();
  String? failure;
  @override
  final Set<String> grants = {'file.read', 'file.write'};
  @override
  final data = StreamController<Json>.broadcast();
  @override
  final binary = StreamController<Uint8List>.broadcast();
  late _Peer other;
  @override
  String get peer => other.id;
  @override
  String get peerName => host ? '手机' : '工作站';
  int n = 0, chunks = 0;
  @override
  int generation = 1;
  @override
  bool gamepadAvailable = true;
  final feedback = StreamController<Uint8List>.broadcast();
  final sentPads = <Uint8List>[];
  @override
  Stream<Uint8List> get gamepadFeedback => feedback.stream;
  @override
  Future<void> sendGamepad(Uint8List bytes) async {
    sentPads.add(bytes);
  }

  @override
  bool fsAvailable = true;
  @override
  bool livePermissions = false;
  int fileEpoch = 0;
  @override
  int permissionEpoch(String group) => group == 'file' ? fileEpoch : 0;
  @override
  Future<void> Function()? onFileRevoked;
  Completer<void>? holdAck;
  bool holdReached = false, dropFs = false;
  Future<void> revoke() async {
    ++fileEpoch;
    grants.removeAll({'file.read', 'file.write'});
    fsAvailable = false;
    notifyListeners();
    await onFileRevoked?.call();
  }

  void restore() {
    ++fileEpoch;
    grants.addAll({'file.read', 'file.write'});
    notifyListeners();
  }

  bool dropFileResult = false;
  final fs = StreamController<Json>.broadcast();
  @override
  Stream<Json> get fsEvents => fs.stream;
  @override
  Future<void> sendFs(Json msg) async {
    if (!dropFs) other.fs.add(msg);
  }

  @override
  Future<void> send(String type, Json payload) async {
    if (dropFileResult && type == "file.result") return;
    if (holdAck != null &&
        type == 'file.accept' &&
        payload['next_offset'] > 0) {
      holdReached = true;
      await holdAck!.future;
    }
    other.data.add({
      'v': 1,
      'type': type,
      'sid': sid,
      'generation': generation,
      'id': newId(),
      'seq': ++n,
      if (livePermissions) 'permission_epoch': fileEpoch,
      'payload': payload,
    });
  }

  @override
  Future<void> sendChunk(Uint8List bytes) async {
    chunks++;
    other.binary.add(bytes);
  }

  @override
  void fail(String reason) {
    failure = reason;
    ended = true;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> until(bool Function() check) async {
  final end = DateTime.now().add(const Duration(seconds: 6));
  while (!check()) {
    if (DateTime.now().isAfter(end)) fail('state timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late ManagementController a, b;
  late _Peer x, y;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rd-mobile-file-test');
    a = ManagementController('a', documents: () async => temp.path);
    b = ManagementController('b', documents: () async => temp.path);
    await Future.wait([a.initialized, b.initialized]);
    final sid = newId();
    x = _Peer(false, sid);
    y = _Peer(true, sid);
    x.other = y;
    y.other = x;
    a.attach(x);
    b.attach(y);
  });
  tearDown(() async {
    a.dispose();
    b.dispose();
    await x.data.close();
    await y.data.close();
    await x.binary.close();
    await y.binary.close();
    await x.fs.close();
    await y.fs.close();
    await x.feedback.close();
    await y.feedback.close();
    await Future.wait([a.pendingStorage, b.pendingStorage]);
    await temp.delete(recursive: true);
  });
  test(
    'both directions use bound wire chunks, ack offsets, integrity and explicit receipt',
    () async {
      x.generation = 2;
      y.generation = 2;
      for (final pair in [(a, b, x), (b, a, y)]) {
        final bytes = Uint8List.fromList(
          List.generate(31701, (i) => (i * 7) % 256),
        );
        final name = pair.$1 == a ? '文稿.txt' : '相册.bin';
        final file = File('${temp.path}/$name');
        await file.writeAsBytes(bytes);
        await pair.$1.queue(await pair.$1.importCopy(file));
        await until(() => pair.$2.pendingOffers == 1);
        final incoming = pair.$2.transfers.first;
        expect(pair.$3.chunks, 0);
        await pair.$2.accept(incoming);
        await until(
          () =>
              pair.$1.transfers.first.state == TransferState.complete &&
              pair.$2.library.any((f) => f.uri.pathSegments.last == name),
        );
        expect(pair.$3.chunks, 3);
        expect(await File(incoming.path!).readAsBytes(), bytes);
        expect(incoming.done, 31701);
      }
      final loaded = ManagementController(
        'b',
        documents: () async => temp.path,
      );
      await loaded.initialized;
      expect(
        loaded.transfers.where((t) => t.state == TransferState.complete),
        hasLength(2),
      );
      loaded.dispose();
    },
  );
  test(
    'rejection advances waiting outgoing queue, zero-length file commits',
    () async {
      final doc = await a.importCopy(
        await File('${temp.path}/zero.txt').writeAsString(''),
      );
      await a.queue(doc);
      await a.queue(doc);
      await until(() => b.pendingOffers == 1);
      final first = b.transfers.first;
      await b.reject(first);
      await until(() => b.pendingOffers == 1 && b.transfers.first != first);
      expect(a.transfers.last.state, TransferState.rejected);
      await b.accept(b.transfers.first);
      await until(() => a.transfers.first.state == TransferState.complete);
      expect(x.chunks, 0);
      expect(b.transfers.first.size, 0);
    },
  );
  test(
    'rejects traversal names, ungranted uploads and forged offsets',
    () async {
      final safe = await a.importCopy(
        await File('${temp.path}/sample').writeAsString('test'),
      );
      x.grants.remove('file.write');
      await expectLater(a.queue(safe), throwsStateError);
      await x.send('file.offer', {
        'file_id': newId(),
        'name': '../bad',
        'size': 4,
        'sha256': sha256.convert(utf8.encode('test')).toString(),
      });
      await until(() => y.ended);
      expect(b.pendingOffers, 0);
      expect(b.library, isEmpty);
    },
  );
  test(
    'rejects wrong chunk offset even after user grants a valid offer',
    () async {
      final id = newId();
      await x.send('file.offer', {
        'file_id': id,
        'name': 'ok',
        'size': 4,
        'sha256': sha256.convert(utf8.encode('test')).toString(),
      });
      await until(() => b.pendingOffers == 1);
      await b.accept(b.transfers.first);
      // Send directly to the receiving binary stream; the outbound harness is not a sender in this test.
      y.binary.add(
        FileChunk(y.sid, 1, id, 2, Uint8List.fromList([1, 2])).encode(),
      );
      await until(() => y.ended);
      expect(b.library, isEmpty);
    },
  );
  test('rejects content mismatch and publishes no corrupt file', () async {
    // Manual counterpart feeds corrupt content after explicit receipt.
    a.attach(null);
    final id = newId();
    await x.send('file.offer', {
      'file_id': id,
      'name': 'payload.txt',
      'size': 4,
      'sha256': sha256.convert(utf8.encode('test')).toString(),
    });
    await until(() => b.pendingOffers == 1);
    await b.accept(b.transfers.first);
    await x.sendChunk(
      FileChunk(
        x.sid,
        1,
        id,
        0,
        Uint8List.fromList(utf8.encode('oops')),
      ).encode(),
    );
    await until(() => b.transfers.first.done == 4);
    await x.send('file.commit', {'file_id': id});
    await until(() => b.transfers.first.state == TransferState.failed);
    expect(b.library, isEmpty);
  });
  test(
    'validates direction/listener conflicts and restores rule preferences per account',
    () async {
      await a.addRule('预览', 8080, 80, true);
      await a.addRule('回传', 8080, 80, false);
      await a.setRuleEnabled(a.rules.first, true);
      await expectLater(a.addRule('冲突', 8080, 8888, true), throwsStateError);
      await expectLater(a.addRule('无效', 0, 88, true), throwsStateError);
      final recon = ManagementController('a', documents: () async => temp.path);
      await recon.initialized;
      expect(recon.rules.map((r) => r.enabled), [true, false]);
      expect(b.rules, isEmpty);
      recon.dispose();
    },
  );
  test(
    'browses the peer share root and its virtual folder under signed FS capability',
    () async {
      await b.importCopy(
        await File('${temp.path}/工单.txt').writeAsString('hello'),
      );
      await a.browse();
      expect(a.remoteEntries!.map((e) => e['path']), contains(importedFolder));
      await a.browse(importedFolder);
      expect(a.remoteEntries!.single['path'], '$importedFolder/工单.txt');
      expect(a.remoteEntries!.single['size'], 5);
      x.fsAvailable = false;
      await expectLater(a.browse(), throwsStateError);
      x.fsAvailable = true;
      x.grants.remove('file.read');
      await expectLater(a.browse(), throwsStateError);
    },
  );
  test(
    'directory requests cannot escape the virtual share or dereference symlinks',
    () async {
      final src = await File('${temp.path}/doc.txt').writeAsString('hello');
      final shared = await b.importCopy(src);
      await Link('${shared.parent.path}/private-link').create(src.path);
      await a.browse(importedFolder);
      expect(a.remoteEntries!.map((e) => e['path']), [
        '$importedFolder/doc.txt',
      ]);
      await expectLater(a.browse('../'), throwsStateError);
      await x.sendFs({
        'method': 'fs.list',
        'params': {'path': '../../'},
      });
      await until(() => y.ended);
      expect(await src.readAsString(), 'hello');
    },
  );
  test(
    'peer cannot browse with the wrong signed direction of file permission',
    () async {
      y.grants.remove('file.read');
      await x.sendFs({
        'method': 'fs.list',
        'params': {'path': ''},
      });
      await until(() => y.ended);
    },
  );
  test(
    'physical slots send opt-in native axes, motors and release on background',
    () async {
      final inputs = StreamController<Json>.broadcast();
      final motors = <Json>[];
      final pads = PhysicalPads(
        () {},
        inputs: () => inputs.stream,
        rumble:
            (
              String id, {
              required double low,
              required double high,
              required int durationMs,
            }) async {
              motors.add({
                'id': id,
                'low': low,
                'high': high,
                'ms': durationMs,
              });
              return true;
            },
      );
      pads.didChangeAppLifecycleState(AppLifecycleState.resumed);
      pads.attach(x);
      await expectLater(pads.enable('p1'), throwsStateError);
      x.grants.add('input');
      x.gamepadAvailable = false;
      await expectLater(pads.enable('p1'), throwsStateError);
      expect(x.sentPads, isEmpty);
      x.gamepadAvailable = true;
      for (final key in ['p1', 'p2', 'p3']) {
        await pads.enable(key);
      }
      await expectLater(pads.enable('p4'), throwsStateError);
      expect(x.sentPads.where((p) => p[0] == 0x10).map((p) => p[1]), [1, 2, 3]);
      inputs.add({
        'id': 'p2',
        'buttons': 1 | (1 << 7) | (1 << 10),
        'lx': 1.0,
        'ly': -.5,
        'rx': 0.0,
        'ry': 0.0,
        'rt': 1.0,
        'lt': .5,
      });
      await until(
        () => x.sentPads.any(
          (p) =>
              p[0] == 0x11 &&
              p[1] == 2 &&
              ByteData.sublistView(p).getUint16(10) == 0x1010,
        ),
      );
      final state = ByteData.sublistView(
        x.sentPads.lastWhere((p) => p[0] == 0x11 && p[1] == 2),
      );
      expect(state.getInt16(12), 32767);
      expect(state.getInt16(14), 16384);
      expect(state.getUint8(21), 255);
      expect(state.getUint8(22), 1);
      final feedback = ByteData(16)
        ..setUint8(0, 0x13)
        ..setUint8(1, 2)
        ..setUint32(2, state.getUint32(2))
        ..setUint32(6, 3)
        ..setUint16(10, 32768)
        ..setUint16(12, 65535)
        ..setUint16(14, 250);
      x.feedback.add(feedback.buffer.asUint8List());
      x.feedback.add(feedback.buffer.asUint8List());
      await until(() => motors.isNotEmpty);
      expect(motors.single['id'], 'p2');
      expect(motors.single['high'], 1.0);
      inputs.add({'id': 'p2', 'disconnected': true});
      await until(() => pads.slotOf('p2') == null);
      await pads.enable('p4');
      expect(pads.slotOf('p4'), 2);
      x.feedback.add(feedback.buffer.asUint8List());
      pads.didChangeAppLifecycleState(AppLifecycleState.paused);
      await until(() => x.sentPads.where((p) => p[0] == 0x12).length == 4);
      expect(motors.where((v) => v['ms'] == 250), hasLength(1));
      pads.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(pads.slotOf('p4'), isNull);
      pads.dispose();
      await inputs.close();
    },
  );
  test(
    'recovers a lost final receipt by reoffering the same file id without overwriting',
    () async {
      final file = await a.importCopy(
        await File('${temp.path}/final.txt').writeAsString('already committed'),
      );
      y.dropFileResult = true;
      await a.queue(file);
      await until(() => b.pendingOffers == 1);
      await b.accept(b.transfers.first);
      await until(
        () =>
            b.transfers.first.state == TransferState.complete &&
            b.library.isNotEmpty,
      );
      final t = a.transfers.first;
      expect(t.state, TransferState.verifying);
      final sent = x.chunks;
      a.attach(null);
      b.attach(null);
      a.attach(x);
      b.attach(y);
      y.dropFileResult = false;
      await a.retry(t);
      await until(() => b.pendingOffers == 1);
      await b.accept(b.transfers.first);
      await until(() => t.state == TransferState.complete);
      expect(x.chunks, sent);
      expect(b.library, hasLength(1));
      expect(await b.library.single.readAsString(), 'already committed');
    },
  );
  test(
    'file revoke waits for in-flight chunk IO, clears partials and retires pre-revoke IDs',
    () async {
      a.attach(null);
      y.livePermissions = true;
      x.livePermissions = true;
      final id = newId(), bytes = Uint8List.fromList([1, 2, 3, 4]);
      final offer = {
        'file_id': id,
        'name': 'drawing.pdf',
        'size': 4,
        'sha256': sha256.convert(bytes).toString(),
      };
      await x.send('file.offer', offer);
      await until(() => b.pendingOffers == 1);
      await b.accept(b.transfers.first);
      final partial = File(b.transfers.first.path!);
      y.holdAck = Completer<void>();
      await x.sendChunk(
        FileChunk(x.sid, 1, id, 0, Uint8List.fromList([1, 2])).encode(),
      );
      await until(() => y.holdReached);
      var drained = false;
      final barrier = y.revoke().then((_) {
        drained = true;
      });
      expect(b.transfers.first.state, TransferState.revoked);
      expect(b.canSend, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 2));
      expect(drained, isFalse);
      y.holdAck!.complete();
      await barrier;
      expect(await partial.parent.exists(), isFalse);
      y.holdAck = null;
      y.restore();
      x.fileEpoch = y.fileEpoch;
      await x.send('file.offer', offer);
      await x.sendChunk(
        FileChunk(x.sid, 1, id, 2, Uint8List.fromList([3, 4])).encode(),
      );
      await x.send('file.commit', {'file_id': id});
      await x.send('file.offer', {...offer, 'file_id': newId()});
      await until(() => b.pendingOffers == 1);
      expect(b.transfers.first.id, isNot(id));
      expect(b.transfers.where((t) => t.id == id), hasLength(1));
      expect(y.ended, isFalse);
    },
  );
  test(
    'revocation during SHA-256 verification never publishes file and invalidates the directory',
    () async {
      a.attach(null);
      y.livePermissions = true;
      x.livePermissions = true;
      final bytes = Uint8List.fromList([1, 2, 3]), id = newId();
      await x.send('file.offer', {
        'file_id': id,
        'name': 'final.pdf',
        'size': 3,
        'sha256': sha256.convert(bytes).toString(),
      });
      await until(() => b.pendingOffers == 1);
      final t = b.transfers.first;
      await b.accept(t);
      final parent = File(t.path!).parent;
      await x.sendChunk(FileChunk(x.sid, 1, id, 0, bytes).encode());
      await until(() => t.done == 3);
      y.dropFs = true;
      final pending = expectLater(b.browse(), throwsStateError);
      Future<void>? barrier;
      bool started = false;
      void revokeAtVerify() {
        if (!started && t.state == TransferState.verifying) {
          started = true;
          barrier = y.revoke();
        }
      }

      b.addListener(revokeAtVerify);
      await x.send('file.commit', {'file_id': id});
      await until(() => barrier != null);
      await barrier;
      await pending;
      b.removeListener(revokeAtVerify);
      expect(t.state, TransferState.revoked);
      expect(b.pendingOffers, 0);
      expect(await parent.exists(), isFalse);
      expect(b.remoteEntries, isNull);
      y.restore();
      y.fsAvailable = true;
      expect(b.canBrowse, isFalse);
      expect(b.library, isEmpty);
    },
  );
  testWidgets('file and queue tabs show actual count and consent actions', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TransferPage(controller: b, room: y),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('本机文件'), findsOneWidget);
    expect(find.text('文件库为空'), findsOneWidget);
    await tester.tap(find.text('队列'));
    await tester.pumpAndSettle();
    expect(find.text('队列已清空'), findsOneWidget);
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('还没有传输记录'), findsOneWidget);
  });
  testWidgets('file actions honor role, peer, direction and revocation', (
    tester,
  ) async {
    y.grants.remove('file.read');
    b.transfers.add(
      FileTransfer(
        'other',
        'different-peer.txt',
        0,
        '',
        true,
        'other',
        '其他',
        TransferState.complete,
      ),
    );
    b.transfers.add(
      FileTransfer(
        'mine',
        'current-peer.txt',
        0,
        '',
        false,
        y.peer,
        y.peerName,
        TransferState.complete,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TransferPage(controller: b, room: y),
        ),
      ),
    );
    expect(find.text('发送文件'), findsNothing);
    expect(find.text('已获准接收文件'), findsOneWidget);
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('current-peer.txt'), findsOneWidget);
    expect(find.text('different-peer.txt'), findsNothing);
    y.grants.clear();
    y.stateChanged();
    await tester.pump();
    expect(find.text('本次文件共享已结束'), findsOneWidget);
    expect(find.text('current-peer.txt'), findsNothing);
    b.attach(x);
    y.restore();
    await tester.pump();
    expect(find.text('本次文件共享已结束'), findsOneWidget);
  });
  testWidgets(
    'hardware switches require a viewer, signed input and open pad channel',
    (tester) async {
      final inventory = <Map<String, String>>[
        {'id': 'usb-1', 'kind': 'usb', 'name': 'USB Disk'},
        {'id': 'pad-1', 'kind': 'gamepad', 'name': 'Xbox Wireless Controller'},
      ];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        NativeBridge.channel,
        (call) async => inventory,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(NativeBridge.channel, null),
      );
      Widget panel(ManagementController manager, _Peer room) => MaterialApp(
        home: Scaffold(
          body: SessionGamepads(
            key: ObjectKey(room),
            controller: manager,
            room: room,
          ),
        ),
      );
      y.grants.add('input');
      await tester.pumpWidget(panel(b, y));
      await tester.pump();
      expect(find.byType(SwitchListTile), findsNothing);
      await tester.pumpWidget(panel(a, x));
      await tester.pump();
      expect(find.byType(SwitchListTile), findsNothing);
      x.grants.add('input');
      x.gamepadAvailable = false;
      x.stateChanged();
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(SwitchListTile), findsNothing);
      x.gamepadAvailable = true;
      x.stateChanged();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('Xbox Wireless Controller'), findsOneWidget);
      expect(find.text('USB Disk'), findsNothing);
      inventory.removeLast();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.byType(SwitchListTile), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
