import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/native/device_name.dart';
import 'package:remote_mobile/core/native/native_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(
    () => messenger.setMockMethodCallHandler(NativeBridge.channel, null),
  );

  test(
    'reads the OS label, preserving user text and removing control characters',
    () async {
      messenger.setMockMethodCallHandler(NativeBridge.channel, (call) async {
        expect(call.method, 'deviceDisplayName');
        return '  靖杰\n的 Pixel 9  ';
      });
      expect(await readAndroidDeviceName(), '靖杰的 Pixel 9');
    },
  );

  test(
    'rejects legacy generic names and handles unimplemented native bridges',
    () async {
      messenger.setMockMethodCallHandler(
        NativeBridge.channel,
        (_) async => ' Android 手机 ',
      );
      expect(await readAndroidDeviceName(), isNull);
      expect(isGenericAndroidName('Android手机'), isTrue);
      expect(isGenericAndroidName('Android Phone'), isTrue);
      expect(isGenericAndroidName('工作 Android 手机'), isFalse);
      messenger.setMockMethodCallHandler(
        NativeBridge.channel,
        (_) async => throw PlatformException(code: 'UNAVAILABLE'),
      );
      expect(await readAndroidDeviceName(), isNull);
    },
  );

  test('keeps legacy migration pending across an older server reconnect', () {
    final update = LegacyAndroidNameUpdate()..stage('Android 手机', 'Pixel 9');
    expect(update.pending, 'Pixel 9');
    expect(update.confirm('Pixel 9', 'Android 手机'), isFalse);
    expect(update.pending, 'Pixel 9');
    expect(update.confirm('Pixel 9', null), isFalse);
    expect(update.confirm('Pixel 9', 'Pixel 9'), isTrue);
    expect(update.pending, isNull);
    update.stage('用户自定义名称', 'Pixel 9');
    expect(update.pending, isNull);
  });

  test(
    'does not let a stale read clear a new attempt and accepts a manual label',
    () {
      final update = LegacyAndroidNameUpdate()..stage('Android 手机', 'Pixel 9');
      expect(update.confirm('Old model', '改好了'), isFalse);
      expect(update.pending, 'Pixel 9');
      expect(update.confirm('Pixel 9', '手动改名'), isTrue);
      expect(update.pending, isNull);
    },
  );
}
