import 'dart:convert';
import 'dart:typed_data';

/// One decoded protocol-v2 message: a JSON header plus a raw payload.
class DecodedFrame {
  final Map<String, dynamic> header;
  final Uint8List payload;

  const DecodedFrame(this.header, this.payload);
}

/// Binary worker frame transport (protocol v2).
///
/// Wire format, mirroring `python/common/protocol/frames.py`:
///
/// ```
/// [u32 header length, little-endian][UTF-8 JSON header][payload bytes]
/// ```
///
/// Video payloads are raw BGRA buffers, so the client never PNG-encodes or
/// base64-expands a frame on the hot path. Text JSON messages are still
/// accepted by workers for protocol v1 (selectable via the engine setting
/// `transport: json`).
class BinaryFrameCodec {
  static const int maxHeaderBytes = 64 * 1024;
  static const int maxPayloadBytes = 64 * 1024 * 1024;

  /// Builds a v2 binary message. The returned buffer owns its bytes.
  static Uint8List encode(
    Map<String, dynamic> header, [
    Uint8List? payload,
  ]) {
    final headerBytes = utf8.encode(jsonEncode(header));
    if (headerBytes.length > maxHeaderBytes) {
      throw ArgumentError(
        'Header is ${headerBytes.length} bytes; limit is $maxHeaderBytes.',
      );
    }
    final body = payload ?? Uint8List(0);
    if (body.length > maxPayloadBytes) {
      throw ArgumentError(
        'Payload is ${body.length} bytes; limit is $maxPayloadBytes.',
      );
    }

    final message = Uint8List(4 + headerBytes.length + body.length);
    ByteData.sublistView(message).setUint32(0, headerBytes.length, Endian.little);
    message.setRange(4, 4 + headerBytes.length, headerBytes);
    message.setRange(4 + headerBytes.length, message.length, body);
    return message;
  }

  /// Decodes a v2 binary message. Throws [FormatException] on malformed input.
  static DecodedFrame decode(List<int> raw) {
    if (raw.length < 4) {
      throw const FormatException(
        'Binary message is shorter than the 4-byte header length.',
      );
    }
    final data = raw is Uint8List ? raw : Uint8List.fromList(raw);
    final headerLength =
        ByteData.sublistView(data).getUint32(0, Endian.little);
    if (headerLength == 0) {
      throw const FormatException('Binary message has an empty header.');
    }
    if (headerLength > maxHeaderBytes) {
      throw FormatException(
        'Header length $headerLength exceeds the $maxHeaderBytes-byte limit.',
      );
    }
    final headerEnd = 4 + headerLength;
    if (headerEnd > data.length) {
      throw const FormatException(
        'Binary message is shorter than its declared header.',
      );
    }
    final payload = Uint8List.sublistView(data, headerEnd);
    if (payload.length > maxPayloadBytes) {
      throw FormatException(
        'Payload length ${payload.length} exceeds the '
        '$maxPayloadBytes-byte limit.',
      );
    }

    final header = jsonDecode(utf8.decode(Uint8List.sublistView(
      data,
      4,
      headerEnd,
    )));
    if (header is! Map<String, dynamic>) {
      throw const FormatException(
        'Binary header must decode to a JSON object.',
      );
    }
    return DecodedFrame(header, payload);
  }
}
