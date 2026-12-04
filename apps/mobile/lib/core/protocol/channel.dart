import 'dart:convert';
import 'dart:typed_data';
import 'wire.dart';

/// Call after checking the channel label, consent scope, sid and generation.
void validateChannelFrame(Json frame) {
  validateShape('ChannelEnvelope', frame);
  var payload = frame['payload'];
  if (frame['type'] == 'session.ready' && payload is Json) {
    // Desktop peers may announce these optional features before negotiation.
    // Mobile understands their types but never advertises either extension.
    final ready = Json.of(payload);
    for (final flag in ['input_degradation', 'gamepad_hotplug']) {
      if (ready.containsKey(flag) && ready.remove(flag) is! bool) {
        throw const FormatException('Invalid optional readiness flag');
      }
    }
    payload = ready;
  }
  validateShape('channel/${frame['type']}', payload);
  if (utf8.encode(jsonEncode(frame)).length > 16384) {
    throw const FormatException('Channel frame too large');
  }
}

class FileChunk {
  const FileChunk(this.sessionId, this.generation, this.fileId, this.offset, this.content);
  final String sessionId, fileId;
  final int generation, offset;
  final Uint8List content;
  static const headerLength = 45;
  Uint8List encode() {
    if (!validDeviceId(sessionId) ||
        !validDeviceId(fileId) ||
        generation < 1 ||
        generation > 0x7fffffff ||
        offset < 0 ||
        content.isEmpty ||
        content.length > 12288) {
      throw const FormatException('Invalid file chunk');
    }
    final result = Uint8List(headerLength + content.length);
    final fields = ByteData.sublistView(result);
    result[0] = 1;
    void putId(int index, String id) {
      final compact = id.replaceAll('-', '');
      for (var i = 0; i < 16; i++) {
        result[index + i] = int.parse(compact.substring(i * 2, i * 2 + 2), radix: 16);
      }
    }

    putId(1, sessionId);
    fields.setUint32(17, generation);
    putId(21, fileId);
    fields.setUint64(37, offset);
    result.setRange(headerLength, result.length, content);
    return result;
  }

  factory FileChunk.decode(Uint8List data) {
    if (data.length <= headerLength || data.length > headerLength + 12288 || data.first != 1) {
      throw const FormatException('Invalid file chunk');
    }
    final fields = ByteData.sublistView(data);
    String id(int index) {
      final s = hexBytes(Uint8List.sublistView(data, index, index + 16));
      final uuid =
          '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-${s.substring(16, 20)}-${s.substring(20)}';
      if (!validDeviceId(uuid)) throw const FormatException('Invalid chunk ID');
      return uuid;
    }

    final gen = fields.getUint32(17), offset = fields.getUint64(37);
    if (gen < 1 || gen > 0x7fffffff || offset < 0) {
      throw const FormatException('Invalid file chunk range');
    }
    return FileChunk(id(1), gen, id(21), offset, Uint8List.sublistView(data, headerLength));
  }
}
