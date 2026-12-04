import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/domain/models/video_frame.dart';
import 'package:moonlight_studio/infrastructure/ipc/binary_frame_codec.dart';
import 'package:moonlight_studio/infrastructure/ipc/frame_transport.dart';

void main() {
  group('BinaryFrameCodec', () {
    test('round-trips a header and payload', () {
      final payload = Uint8List.fromList(List.generate(32, (i) => i));
      final raw = BinaryFrameCodec.encode(
        {'type': 'frame', 'seq': 7, 'width': 2, 'height': 4},
        payload,
      );

      final decoded = BinaryFrameCodec.decode(raw);

      expect(decoded.header['type'], 'frame');
      expect(decoded.header['seq'], 7);
      expect(decoded.payload, payload);
    });

    test('supports an empty payload', () {
      final decoded = BinaryFrameCodec.decode(
        BinaryFrameCodec.encode({'type': 'shutdown'}),
      );

      expect(decoded.payload, isEmpty);
    });

    test('rejects a truncated message', () {
      expect(
        () => BinaryFrameCodec.decode(Uint8List.fromList([1, 0])),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a header longer than the message', () {
      final raw = Uint8List(8);
      ByteData.sublistView(raw).setUint32(0, 100, Endian.little);
      raw.setRange(4, 6, utf8.encode('{}'));

      expect(
        () => BinaryFrameCodec.decode(raw),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects an empty header', () {
      final raw = Uint8List(4);
      expect(
        () => BinaryFrameCodec.decode(raw),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('frame transport', () {
    test('defaults to binary and honours an explicit json setting', () {
      expect(frameTransportFromConfig(const EngineConfig()),
          FrameTransport.binary);
      expect(
        frameTransportFromConfig(
          const EngineConfig({'transport': 'json'}),
        ),
        FrameTransport.json,
      );
    });

    test('reads a raw BGRA result with real dimensions', () {
      final source = _frame(640, 360, VideoPixelFormat.bgra8888);
      final payload = Uint8List(4 * 2 * 3)..fillRange(0, 24, 9);

      final output = decodeWorkerFrame({
        'type': 'result',
        'seq': 1,
        'width': 2,
        'height': 3,
        'format': 'bgra8888',
        'payload': payload,
      }, source);

      expect(output.width, 2);
      expect(output.height, 3);
      expect(output.format, VideoPixelFormat.bgra8888);
      expect(output.bytes, payload);
      expect(output.timestamp, source.timestamp);
    });

    test('rejects a raw BGRA result whose size does not match its dimensions',
        () {
      final source = _frame(640, 360, VideoPixelFormat.bgra8888);

      expect(
        () => decodeWorkerFrame({
          'type': 'result',
          'width': 512,
          'height': 512,
          'format': 'bgra8888',
          'payload': Uint8List(16),
        }, source),
        throwsA(isA<FormatException>()),
      );
    });

    test('still reads a v1 base64 PNG result', () {
      final source = _frame(640, 360, VideoPixelFormat.bgra8888);
      final output = decodeWorkerFrame({
        'type': 'result',
        'seq': 1,
        'width': 512,
        'height': 512,
        'payload_b64': base64Encode([1, 2, 3]),
      }, source);

      expect(output.width, 512);
      expect(output.height, 512);
      expect(output.format, VideoPixelFormat.encodedPng);
      expect(output.bytes, [1, 2, 3]);
    });
  });
}

VideoFrame _frame(int width, int height, VideoPixelFormat format) => VideoFrame(
      bytes: Uint8List(width * height * 4),
      width: width,
      height: height,
      format: format,
      timestamp: DateTime(2026, 11, 17),
    );
