import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/native/native_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final records = <String, String>{};
  setUp(() {
    calls.clear();
    records.clear();
    messenger.setMockMethodCallHandler(NativeBridge.channel, (call) async {
      calls.add(call);
      final args = call.arguments as Map? ?? {};
      switch (call.method) {
        case 'readSecret':
          return records[args['key']];
        case 'writeSecret':
          records[args['key'] as String] = args['value'] as String;
          return null;
        case 'deleteSecret':
          records.remove(args['key']);
          return null;
        case 'peripherals':
          return [
            {'id': '12', 'name': '测试手柄', 'kind': 'gamepad'},
          ];
        case 'pickFile':
          return null;
        case 'requestMicrophone':
          return false;
        case 'openVideo':
          return 91;
        case 'pushH264':
        case 'playPcm':
          return false;
        default:
          return null;
      }
    });
  });
  tearDown(
    () => messenger.setMockMethodCallHandler(NativeBridge.channel, null),
  );

  test(
    'vault operations retain account boundaries and support deletion',
    () async {
      await NativeBridge.writeSecret('host-a/account-1', 'one');
      await NativeBridge.writeSecret('host-b/account-1', 'two');
      expect(await NativeBridge.readSecret('host-a/account-1'), 'one');
      await NativeBridge.deleteSecret('host-a/account-1');
      expect(await NativeBridge.readSecret('host-a/account-1'), isNull);
      expect(await NativeBridge.readSecret('host-b/account-1'), 'two');
    },
  );

  test('checked media format and native backpressure', () async {
    await expectLater(
      NativeBridge.openVideo(width: 0, height: 10),
      throwsRangeError,
    );
    final id = await NativeBridge.openVideo(width: 1280, height: 720);
    expect(id, 91);
    expect(
      await NativeBridge.pushH264(id, Uint8List.fromList([0, 0, 1, 5]), 2000),
      isFalse,
    );
    expect(calls.last.arguments['ptsUs'], 2000);
    await expectLater(NativeBridge.playPcm(Uint8List(3)), throwsArgumentError);
    expect(await NativeBridge.playPcm(Uint8List(4)), isFalse);
    await NativeBridge.closeVideo(id);
    expect(calls.last.arguments, {'textureId': id});
  });

  test('native discovery and denied or cancelled operations', () async {
    final p = (await NativeBridge.peripherals()).single;
    expect([p.id, p.name, p.kind], ['12', '测试手柄', 'gamepad']);
    expect(await NativeBridge.pickFile(), isNull);
    expect(await NativeBridge.requestMicrophone(), isFalse);
    await expectLater(
      NativeBridge.rumbleGamepad('missing', low: -1, high: 0, durationMs: 100),
      throwsArgumentError,
    );
    await NativeBridge.stopScreenShare();
    expect(calls.last.method, 'stopScreenShare');
  });

  test(
    'missing platform yields empty device list and refuses secret storage',
    () async {
      messenger.setMockMethodCallHandler(NativeBridge.channel, null);
      expect(await NativeBridge.peripherals(), isEmpty);
      await expectLater(
        NativeBridge.writeSecret('account', 'x'),
        throwsA(isA<MissingPluginException>()),
      );
    },
  );
}
