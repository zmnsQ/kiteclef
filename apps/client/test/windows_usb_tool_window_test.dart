import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/windows_usb_tool_window.dart';

class _UsbDesk extends DeskController {
  _UsbDesk(String peerId) {
    peer = peerId;
    sid = 'session-$peerId';
    ready = true;
    sessionCapability = 'usb';
    sessionExtensions = {'usb'};
    scopes = {'usb'};
  }
  final commands = <(String, Obj)>[];

  @override
  Future<Obj> active(String method, [Obj params = const {}]) async {
    commands.add((method, params));
    return {
      'local': {
        'can_import': true,
        'can_export': false,
        'devices': [],
      },
      'remote': [
        {'name': '测试设备', 'bus_id': '1-4', 'offer': 'offer-token'},
      ],
    };
  }
}

void main() {
  testWidgets('native events stay with the rendered peer and revision', (
    t,
  ) async {
    const channel = MethodChannel('dev.remotedesktop/windows-usb-tool');
    final messenger = t.binding.defaultBinaryMessenger;
    final opens = <int>[];
    final focuses = <int>[];
    final updates = <int, Map>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final id = args['id'] as int;
      switch (call.method) {
        case 'open':
          opens.add(id);
          return true;
        case 'focus':
          focuses.add(id);
        case 'update':
          updates[id] = args;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final a = _UsbDesk('a'), b = _UsbDesk('b');
    final ended = <String>[];

    Future<bool> open(_UsbDesk desk, String peer) => WindowsUsbToolWindow.open(
      peer: peer,
      title: peer,
      controller: desk,
      current: () => true,
      onClose: () async { ended.add(peer); },
    );

    Future<void> send(String method, int id, [Map extras = const {}]) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, {'id': id, ...extras})),
        (_) {},
      );
      await t.pump();
    }

    expect(await open(a, 'a'), isTrue);
    expect(await open(a, 'a'), isTrue);
    expect(await open(b, 'b'), isTrue);
    await t.pump();
    expect(opens, hasLength(2));
    expect(focuses, [opens.first]);
    final idA = opens.first, idB = opens.last;
    final version = updates[idA]!['revision'] as int;
    await send('act', idA, {'revision': version - 1, 'row': 0});
    expect(a.commands.where((r) => r.$1 == 'usb.mount'), isEmpty);
    await send('act', idA, {'revision': version, 'row': 0});
    expect(a.commands.where((r) => r.$1 == 'usb.mount').single.$2, {
      'bus_id': '1-4',
      'expected_offer': 'offer-token',
    });
    expect(b.commands.where((r) => r.$1 == 'usb.mount'), isEmpty);
    await send('closed', idA);
    await send('closed', idA);
    expect(ended, ['a']);
    final versionB = updates[idB]!['revision'];
    await send('act', idB, {'revision': versionB, 'row': 0});
    expect(b.commands.where((r) => r.$1 == 'usb.mount'), hasLength(1));
    await send('closed', idB);
    expect(ended, ['a', 'b']);
    a.dispose();
    b.dispose();
  });
}
