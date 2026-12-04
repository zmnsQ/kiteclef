import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'feature_calls.dart';

// A kernel driver and a physical USB peripheral are replaced with standard
// USB/IP protocol endpoints. Both bridges, peer authentication and DTLS are real.
class _Reader {
  _Reader(Socket s) : it = StreamIterator(s);
  final StreamIterator<Uint8List> it;
  final q = Queue<int>();
  Future<Uint8List> read(int count) async {
    while (q.length < count) {
      if (!await it.moveNext().timeout(const Duration(seconds: 8))) {
        throw const SocketException('USB/IP stream closed');
      }
      q.addAll(it.current);
    }
    return Uint8List.fromList(List.generate(count, (_) => q.removeFirst()));
  }
}

Uint8List _header(int op, {int status = 0}) {
  final b = ByteData(8)
    ..setUint16(0, 0x0111)
    ..setUint16(2, op)
    ..setUint32(4, status);
  return b.buffer.asUint8List();
}

class UsbFixture {
  UsbFixture._(this.server, this.bus, this.number);
  final ServerSocket server;
  final String bus;
  final int number;
  final peers = <Socket>{};
  final errors = <Object>[];
  final exchanges = <int>[];
  final trace = <String>[];
  static Future<UsbFixture> start(String bus, int n) async {
    final f = UsbFixture._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      bus,
      n,
    );
    f.server.listen((s) async {
      f.peers.add(s);
      f.trace.add('accepted');
      try {
        await f._handle(s);
      } catch (e) {
        f.errors.add(e);
        f.trace.add('error: $e');
      } finally {
        f.peers.remove(s);
        s.destroy();
      }
    });
    return f;
  }

  String get address => '127.0.0.1:${server.port}';
  Uint8List get _device {
    final b = Uint8List(312);
    b.setAll(0, ascii.encode('/fixture/$bus'));
    b.setAll(256, ascii.encode(bus));
    final d = ByteData.sublistView(b)
      ..setUint32(288, 1)
      ..setUint32(292, number)
      ..setUint32(296, 3)
      ..setUint16(300, 0x1234)
      ..setUint16(302, 0x90 + number)
      ..setUint16(304, 0x100);
    d.setUint8(309, 1);
    d.setUint8(310, 1);
    return b;
  }

  Future<void> _handle(Socket s) async {
    final r = _Reader(s);
    final h = ByteData.sublistView(await r.read(8));
    trace.add('request ${h.getUint16(2).toRadixString(16)}');
    expect(h.getUint16(0), 0x0111);
    if (h.getUint16(2) == 0x8005) {
      s.add([..._header(5), 0, 0, 0, 1, ..._device]);
      await s.flush();
      trace.add('list-replied');
      return;
    }
    expect(h.getUint16(2), 0x8003);
    final id = String.fromCharCodes(
      (await r.read(32)).takeWhile((x) => x != 0),
    );
    expect(id, bus);
    s.add([..._header(3), ..._device]);
    await s.flush();
    trace.add('device-replied');
    final request = ByteData.sublistView(await r.read(48));
    expect(request.getUint32(0), 1);
    final size = request.getUint32(24);
    expect(size, 4);
    final reply = ByteData(48)
      ..setUint32(0, 3)
      ..setUint32(4, request.getUint32(4))
      ..setUint32(24, 4)
      ..setInt32(32, -1);
    s.add([...reply.buffer.asUint8List(), number, 15, 23, 255]);
    await s.flush();
    trace.add('import-replied');
    exchanges.add(number);
    // The local test next withdraws the bus while the device remains attached.
    while (await r.it.moveNext()) {}
  }

  Future<void> close() async {
    for (final p in peers.toList()) {
      p.destroy();
    }
    await server.close();
  }
}

Future<void> exerciseUsb(
  FeatureRpc host,
  FeatureRpc viewer,
  UsbFixture a,
  UsbFixture b,
) async {
  await host('usb.refresh');
  await viewer('usb.refresh');
  Future<Map<String, dynamic>> until(
    FeatureRpc call,
    bool Function(Map<String, dynamic>) predicate,
  ) async {
    for (var i = 0; i < 90; i++) {
      final data = await call('usb.status');
      if (predicate(data)) return data;
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
    throw StateError('USB/IP session did not converge');
  }

  for (final pair in [(host, viewer, a), (viewer, host, b)]) {
    final (owner, client, fixture) = pair;
    expect((await client('usb.status'))['remote'], isEmpty);
    await expectLater(
      client('usb.mount', {'bus_id': fixture.bus}),
      throwsA(anything),
    );
    await owner('usb.publish', {'enabled': true});
    await until(
      client,
      (v) => (v['remote'] as List).any(
        (d) => d['bus_id'] == fixture.bus && d['offer'] == null,
      ),
    );
    await client('usb.mount', {'bus_id': fixture.bus, 'expected_offer': null});
    await until(owner, (v) => (v['requests'] as List).contains(fixture.bus));
    await client('usb.unmount', {'bus_id': fixture.bus});
    await until(owner, (v) => (v['requests'] as List).isEmpty);
    await client('usb.mount', {'bus_id': fixture.bus, 'expected_offer': null});
    await until(owner, (v) => (v['requests'] as List).contains(fixture.bus));
    await owner('usb.decline', {'bus_id': fixture.bus});
    await until(client, (v) => (v['waiting'] as List).isEmpty);
    await owner('usb.offer', {'bus_id': fixture.bus});
    final listing = await until(
      client,
      (v) => (v['remote'] as List).any(
        (d) => d['bus_id'] == fixture.bus && d['offer'] != null,
      ),
    );
    final offer = (listing['remote'] as List).singleWhere(
      (d) => d['bus_id'] == fixture.bus,
    )['offer'];
    await expectLater(
      client('usb.mount', {
        'bus_id': fixture.bus,
        'expected_offer': '00000000-0000-4000-8000-000000000000',
      }),
      throwsA(anything),
    );
    final state = await client('usb.mount', {
      'bus_id': fixture.bus,
      'expected_offer': offer,
    });
    final driver = await Socket.connect(
      InternetAddress.loopbackIPv4,
      state['test_driver_port'] as int,
    );
    try {
      final r = _Reader(driver);
      final bus = Uint8List(32)..setAll(0, ascii.encode(fixture.bus));
      driver.add([..._header(0x8003), ...bus]);
      await driver.flush();
      Uint8List importHeader;
      try {
        importHeader = await r.read(8);
      } catch (error) {
        final localStatus = await client('usb.status')
            .catchError((Object e) => <String, dynamic>{'status_error': '$e'});
        final remoteStatus = await owner('usb.status')
            .catchError((Object e) => <String, dynamic>{'status_error': '$e'});
        fail(
          'USB/IP import response timeout (${fixture.bus}): $error; '
          'fixture peers=${fixture.peers.length}, trace=${fixture.trace}, '
          'errors=${fixture.errors}, exchanges=${fixture.exchanges}; '
          'local usb.status=$localStatus; remote usb.status=$remoteStatus',
        );
      }
      expect(importHeader, _header(3));
      await r.read(312);
      final urb = ByteData(48)
        ..setUint32(0, 1)
        ..setUint32(4, 33)
        ..setUint32(8, 65536 + fixture.number)
        ..setUint32(12, 1)
        ..setUint32(16, 1)
        ..setUint32(24, 4)
        ..setInt32(32, -1);
      driver.add(urb.buffer.asUint8List());
      await driver.flush();
      final reply = ByteData.sublistView(await r.read(48));
      expect(reply.getUint32(0), 3);
      expect(reply.getUint32(4), 33);
      expect(await r.read(4), [fixture.number, 15, 23, 255]);
      await until(
        owner,
        (v) => (v['mounts'] as List).any((m) => m['state'] == 'attached'),
      );
      await client('usb.unmount', {'bus_id': fixture.bus});
      await until(
        owner,
        (v) => (v['mounts'] as List).isEmpty && (v['offered'] as List).isEmpty,
      );
      expect(
        await r.it.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(fixture.exchanges, contains(fixture.number));
    } finally {
      driver.destroy();
    }
    expect(fixture.errors, isEmpty);
  }
}
