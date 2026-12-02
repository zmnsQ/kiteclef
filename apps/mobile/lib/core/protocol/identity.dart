import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'wire.dart';

const _deviceDomain = 'remoteDesktop/v1/device';
const _signalDomain = 'remoteDesktop/v1/signal';
final _algorithm = Ed25519();
List<int> _message(String domain, Json value) => [
  ...ascii.encode(domain),
  0,
  ...utf8.encode(canonicalJson(value)),
];
Future<String> frameHash(Json fullSignedFrame) async =>
    hexBytes((await Sha256().hash(utf8.encode(canonicalJson(fullSignedFrame)))).bytes);

class DeviceIdentity {
  DeviceIdentity._(this.id, this.publicKey, this.keyVersion, this._seed, this._pair);
  final String id, publicKey;
  final int keyVersion;
  final List<int> _seed;
  final SimpleKeyPair _pair;
  static Future<DeviceIdentity> generate({String? id, int keyVersion = 1}) async {
    final key = await _algorithm.newKeyPair();
    return _make(id ?? newId(), keyVersion, await key.extractPrivateKeyBytes(), key);
  }

  static Future<DeviceIdentity> restore(Json json) async {
    final seed = readRaw64(json['seed'] as String, 32);
    return _make(
      json['id'] as String,
      json['key_version'] as int,
      seed,
      await _algorithm.newKeyPairFromSeed(seed),
    );
  }

  static Future<DeviceIdentity> _make(
    String id,
    int version,
    List<int> seed,
    SimpleKeyPair pair,
  ) async {
    if (!validDeviceId(id) || version < 1) throw const FormatException('Invalid device identity');
    return DeviceIdentity._(
      id,
      raw64((await pair.extractPublicKey()).bytes),
      version,
      List.unmodifiable(seed),
      pair,
    );
  }

  /// Contains the private key. Store only in the platform's secure storage.
  Json toJson() => {'id': id, 'seed': raw64(_seed), 'key_version': keyVersion};
  Future<String> _sign(String domain, Json body) async =>
      raw64((await _algorithm.sign(_message(domain, body), keyPair: _pair)).bytes);
  Future<String> prove(Json body) => _sign(_deviceDomain, body);
  Future<Json> signFrame(Json frame) async {
    final unsigned = Json.of(frame)..remove('sig');
    return {...unsigned, 'sig': await _sign(_signalDomain, unsigned)};
  }
}

Future<bool> _verify(String domain, Json body, String key, String proof) async {
  final public = SimplePublicKey(readRaw64(key, 32), type: KeyPairType.ed25519);
  return _algorithm.verify(
    _message(domain, body),
    signature: Signature(readRaw64(proof, 64), publicKey: public),
  );
}

Future<bool> verifyDeviceProof(Json body, String key, String proof) =>
    _verify(_deviceDomain, body, key, proof);
Future<bool> verifySignedFrame(Json frame, String key) async {
  final unsigned = Json.of(frame)..remove('sig');
  return _verify(_signalDomain, unsigned, key, frame['sig'] as String);
}
