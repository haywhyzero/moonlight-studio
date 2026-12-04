import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/video_frame.dart';
import 'package:moonlight_studio/infrastructure/virtual_camera/moonlight_camera_writer.dart';
import 'package:moonlight_studio/infrastructure/virtual_camera/moonlight_virtual_camera_provider.dart';

class _RecordingSink implements CameraFrameSink {
  final List<({Uint8List bytes, int width, int height})> writes = [];
  int heartbeats = 0;
  bool closed = false;

  @override
  void heartbeat() {
    heartbeats++;
  }

  @override
  void write({
    required Uint8List bytes,
    required int width,
    required int height,
    DateTime? timestamp,
  }) {
    // Copy so a later provider write cannot change what a test asserted.
    writes.add((bytes: Uint8List.fromList(bytes), width: width, height: height));
  }

  @override
  void close() {
    closed = true;
  }
}

void main() {
  // The provider refuses to start on non-Windows before it reaches the sink.
  final skip = Platform.isWindows ? false : 'Windows-only virtual camera path';

  Future<(MoonlightVirtualCameraProvider, _RecordingSink)> startedProvider({
    bool verticalFlip = true,
  }) async {
    final sink = _RecordingSink();
    final provider = MoonlightVirtualCameraProvider(
      registrationCheck: () => true,
      sinkFactory: () => sink,
      verticalFlip: verticalFlip,
    );
    await provider.initialize();
    await provider.start();
    return (provider, sink);
  }

  VideoFrame frameFromRows(List<List<int>> rows) {
    final bytes = <int>[];
    for (final row in rows) {
      bytes.addAll(row);
    }
    return VideoFrame(
      bytes: Uint8List.fromList(bytes),
      width: rows.first.length ~/ 4,
      height: rows.length,
      format: VideoPixelFormat.bgra8888,
      timestamp: DateTime(2026),
    );
  }

  group('MoonlightVirtualCameraProvider orientation', () {
    test('flips only the bytes written to the virtual camera', () async {
      final (provider, sink) = await startedProvider();
      addTearDown(provider.dispose);

      const rowA = [10, 11, 12, 255, 20, 21, 22, 255];
      const rowB = [30, 31, 32, 255, 40, 41, 42, 255];
      final frame = frameFromRows([rowA, rowB]);
      final previewBytes = Uint8List.fromList(frame.bytes);

      await provider.pushFrame(frame);

      expect(sink.writes, hasLength(1));
      // External output is row-reversed so the DirectShow filter's bottom-up
      // write lands top-down for Google Meet.
      expect(sink.writes.single.bytes, [...rowB, ...rowA]);
      // The frame shared with the preview is untouched.
      expect(frame.bytes, previewBytes);
      expect(frame.bytes, [...rowA, ...rowB]);
    }, skip: skip);

    test('does not flip when verticalFlip is disabled', () async {
      final (provider, sink) = await startedProvider(verticalFlip: false);
      addTearDown(provider.dispose);

      const rowA = [1, 2, 3, 255, 4, 5, 6, 255];
      const rowB = [7, 8, 9, 255, 10, 11, 12, 255];
      final frame = frameFromRows([rowA, rowB]);

      await provider.pushFrame(frame);

      expect(sink.writes.single.bytes, [...rowA, ...rowB]);
    }, skip: skip);

    test('converts RGBA to flipped BGRA without mutating the input', () async {
      final (provider, sink) = await startedProvider();
      addTearDown(provider.dispose);

      // RGBA rows: r,g,b,a.
      const rowTop = [1, 2, 3, 255, 4, 5, 6, 255];
      const rowBottom = [7, 8, 9, 255, 10, 11, 12, 255];
      final frame = VideoFrame(
        bytes: Uint8List.fromList([...rowTop, ...rowBottom]),
        width: 2,
        height: 2,
        format: VideoPixelFormat.rgba8888,
        timestamp: DateTime(2026),
      );
      final original = Uint8List.fromList(frame.bytes);

      await provider.pushFrame(frame);

      // BGRA bytes for the bottom row come first, then the top row.
      expect(
        sink.writes.single.bytes,
        [
          9, 8, 7, 255, 12, 11, 10, 255,
          3, 2, 1, 255, 6, 5, 4, 255,
        ],
      );
      expect(frame.bytes, original);
    }, skip: skip);
  });
}
