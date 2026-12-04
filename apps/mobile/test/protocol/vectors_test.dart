import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/core/protocol/contract.g.dart' show wireShapes;
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/core/protocol/wire.dart';

void main() {
  final vectors = jsonDecode(File('../../protocol/v1/vectors.json').readAsStringSync()) as Json;
  final register = vectors['register'] as Json;
  final frames = (vectors['signaling'] as List).cast<Json>();
  final keys = vectors['device_keys'] as Json;
  test('ready accepts typed desktop feature flags and validates hash and unknown fields', () {
    final original = vectors['channel_ready'] as Json;
    final payload = original['payload'] as Json;
    void check(Json fields) => validateChannelFrame({
      ...original,
      'payload': {...payload, ...fields},
    });
    check({'input_degradation': true, 'gamepad_hotplug': false});
    expect(() => check({'input_degradation': 1}), throwsFormatException);
    expect(() => check({'answer_hash': 'bad', 'gamepad_hotplug': true}), throwsFormatException);
    expect(() => check({'unknown_grant': true}), throwsFormatException);
  });
  test('generated instance metadata matches the current REST contract', () {
    final api = jsonDecode(File('../../protocol/v1/openapi.json').readAsStringSync());
    expect(jsonDecode(wireShapes['Instance']!), api['components']['schemas']['Instance']);
  });
  test('REST and signaling use the official nine-scope contract', () {
    final spec = jsonDecode(File('../../protocol/v1/openapi.json').readAsStringSync());
    final scopes = spec['components']['schemas']['Scopes'] as Json;
    expect(scopes['items']['enum'], containsAll(['terminal', 'seamless']));
    expect(scopes['maxItems'], 9);
    expect(jsonDecode(wireShapes['Scopes']!), scopes);
    for (final (name, field) in [
      ('CodeRequest', 'scopes'),
      ('Grant', 'scopes'),
      ('AclEntry', 'scopes'),
      ('Invite', 'scopes'),
      ('Accept', 'granted'),
    ]) {
      expect(jsonDecode(wireShapes[name]!)['properties'][field], scopes, reason: '$name.$field');
    }
    validateShape('Scopes', scopes['items']['enum']);
    for (final invalid in [
      ['terminal', 'seamless'],
      ['view', 'terminal', 'terminal'],
      ['view', 'unknown'],
    ]) {
      expect(() => validateShape('Scopes', invalid), throwsFormatException);
    }
  });
  test('device registration verifies and reproduces independent Ed25519 vector', () async {
    final request = register['request'] as Json;
    final identity = await DeviceIdentity.restore({
      'id': request['device_id'],
      'key_version': 1,
      'seed': raw64(List.generate(32, (i) => i)),
    });
    expect(identity.publicKey, request['public_key']);
    expect(await identity.prove(register['signed_body']), request['proof']);
    expect(
      await verifyDeviceProof(register['signed_body'], identity.publicKey, request['proof']),
      isTrue,
    );
  });
  test('four peer signatures, hashes, scope and SDP fingerprint binding', () async {
    for (final (i, frame) in frames.indexed) {
      validateSignal(frame);
      expect(await verifySignedFrame(frame, keys[frame['from']]), isTrue);
      expect(await frameHash(frame), vectors['frame_hashes'][i]);
      final tampered = {...frame, 'generation': 2};
      expect(await verifySignedFrame(tampered, keys[frame['from']]), isFalse);
      if (frame['type'].startsWith('rtc.')) {
        final cert = base64Url.decode(base64Url.normalize(vectors['dtls_cert_der'][frame['from']]));
        final fp = hexBytes((await Sha256().hash(cert)).bytes);
        expect(frame['payload']['fingerprint_sha256'], fp);
        validateSdpFingerprint(frame['payload']['sdp'], fp);
        expect(
          () => validateSdpFingerprint(frame['payload']['sdp'], '00' * 32),
          throwsA(isA<ProtocolException>()),
        );
      }
    }
  });
  test('channel ready and binary transfer round-trip match wire bytes', () {
    validateChannelFrame(vectors['channel_ready']);
    final fixture = vectors['file_chunk'] as Json;
    final raw = fixture['wire_hex'] as String;
    final data = Uint8List.fromList([
      for (var i = 0; i < raw.length; i += 2) int.parse(raw.substring(i, i + 2), radix: 16),
    ]);
    final chunk = FileChunk.decode(data);
    expect(chunk.sessionId, fixture['sid']);
    expect(chunk.generation, fixture['generation']);
    expect(chunk.offset, fixture['offset']);
    expect(chunk.fileId, fixture['file_id']);
    expect(hexBytes(chunk.content), fixture['content_hex']);
    expect(chunk.encode(), data);
  });
  test('RFC 8785 sorting, binary64, strict encodings and duplicate rejection', () {
    expect(canonicalJson({'\u20ac': 1, '\r': 0, '\ud83d\ude00': 2}), r'{"\r":0,"€":1,"😀":2}');
    expect(
      canonicalJson([1e30, 4.50, 2e-3, 1e-27, -0.0, 1e-7, 1e-6]),
      '[1e+30,4.5,0.002,1e-27,0,1e-7,0.000001]',
    );
    expect(() => decodeWire(r'{"a":1,"\u0061":2}'), throwsFormatException);
    expect(() => canonicalJson('\ud800'), throwsFormatException);
    expect(() => readRaw64('YQ==', 1), throwsFormatException);
    expect(() => validateSignal({...frames.first, 'unknown': true}), throwsFormatException);
  });
}
