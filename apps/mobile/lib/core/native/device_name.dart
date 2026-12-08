import 'package:flutter/services.dart';
import 'native_bridge.dart';

bool isGenericAndroidName(String name) => const {
  '',
  'android',
  'android手机',
  'androidphone',
}.contains(name.toLowerCase().replaceAll(RegExp(r'\s+'), ''));

Future<String?> readAndroidDeviceName() async {
  try {
    final value = await NativeBridge.channel.invokeMethod<String>(
      'deviceDisplayName',
    );
    if (value == null) return null;
    final clean = String.fromCharCodes(
      value.runes.where((c) => c >= 32 && (c < 127 || c > 159)).take(64),
    ).trim();
    return isGenericAndroidName(clean) ? null : clean;
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

/// Keep retrying a legacy name only while the directory still shows a
/// placeholder. An older server can open the socket without changing the name.
final class LegacyAndroidNameUpdate {
  String? pending;

  void stage(String? registered, String suggested) {
    pending =
        registered != null &&
            isGenericAndroidName(registered) &&
            !isGenericAndroidName(suggested)
        ? suggested
        : null;
  }

  bool confirm(String attempt, String? registered) {
    if (pending != attempt ||
        registered == null ||
        isGenericAndroidName(registered)) {
      return false;
    }
    pending = null;
    return true;
  }
}
