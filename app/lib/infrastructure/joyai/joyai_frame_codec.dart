import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../domain/models/video_frame.dart';

/// JPEG encode/decode for the JoyAI wire protocol.
///
/// The official client sends centre-cropped JPEG frames sized to the session
/// resolution. We do the same. Work runs in a short-lived isolate so a 24 fps
/// cloud session does not block Flutter's UI/raster threads.
class JoyAiFrameCodec {
  /// Centre-crops [frame] to the session aspect ratio, resizes it to
  /// [targetWidth]×[targetHeight], and returns JPEG bytes.
  static Future<Uint8List> encodeJpeg(
    VideoFrame frame, {
    required int targetWidth,
    required int targetHeight,
    int quality = 80,
  }) async {
    final transfer = TransferableTypedData.fromList([frame.bytes]);
    return Isolate.run(() {
      return encodeJpegSync(
        transfer.materialize().asUint8List(),
        width: frame.width,
        height: frame.height,
        format: frame.format,
        targetWidth: targetWidth,
        targetHeight: targetHeight,
        quality: quality,
      );
    });
  }

  static Uint8List encodeJpegSync(
    Uint8List bytes, {
    required int width,
    required int height,
    required VideoPixelFormat format,
    required int targetWidth,
    required int targetHeight,
    int quality = 80,
  }) {
    final source = _toImage(bytes, width, height, format);
    if (source == null) {
      throw UnsupportedError(
        'JoyAI cannot encode ${format.name} frames yet.',
      );
    }
    final targetAspect = targetWidth / targetHeight;
    final sourceAspect = source.width / source.height;
    final img.Image cropped;
    if (sourceAspect > targetAspect) {
      final cropWidth = (source.height * targetAspect).round();
      final x = ((source.width - cropWidth) / 2).round().clamp(
            0,
            source.width - 1,
          );
      cropped = img.copyCrop(
        source,
        x: x,
        y: 0,
        width: cropWidth.clamp(1, source.width),
        height: source.height,
      );
    } else {
      final cropHeight = (source.width / targetAspect).round();
      final y = ((source.height - cropHeight) / 2).round().clamp(
            0,
            source.height - 1,
          );
      cropped = img.copyCrop(
        source,
        x: 0,
        y: y,
        width: source.width,
        height: cropHeight.clamp(1, source.height),
      );
    }
    final resized = img.copyResize(
      cropped,
      width: targetWidth,
      height: targetHeight,
      interpolation: img.Interpolation.average,
    );
    return img.encodeJpg(resized, quality: quality);
  }

  /// Decodes a server JPEG back to BGRA so the preview and the virtual camera
  /// both take the cheap raw-pixel path.
  static Future<VideoFrame> decodeJpeg(
    Uint8List bytes, {
    required DateTime timestamp,
  }) async {
    final transfer = TransferableTypedData.fromList([bytes]);
    final result = await Isolate.run(() {
      final decoded = decodeJpegSync(transfer.materialize().asUint8List());
      return (
        width: decoded.width,
        height: decoded.height,
        bytes: TransferableTypedData.fromList([decoded.bytes]),
      );
    });
    return VideoFrame(
      bytes: result.bytes.materialize().asUint8List(),
      width: result.width,
      height: result.height,
      format: VideoPixelFormat.bgra8888,
      timestamp: timestamp,
    );
  }

  static ({Uint8List bytes, int width, int height}) decodeJpegSync(
    Uint8List bytes,
  ) {
    final image = img.decodeJpg(bytes);
    if (image == null) {
      throw const FormatException('JoyAI returned an invalid JPEG frame.');
    }
    return (
      bytes: image.getBytes(order: img.ChannelOrder.bgra),
      width: image.width,
      height: image.height,
    );
  }

  static img.Image? _toImage(
    Uint8List bytes,
    int width,
    int height,
    VideoPixelFormat format,
  ) {
    switch (format) {
      case VideoPixelFormat.bgra8888:
        return img.Image.fromBytes(
          width: width,
          height: height,
          bytes: bytes.buffer,
          bytesOffset: bytes.offsetInBytes,
          numChannels: 4,
          order: img.ChannelOrder.bgra,
          rowStride: width * 4,
        );
      case VideoPixelFormat.rgba8888:
        return img.Image.fromBytes(
          width: width,
          height: height,
          bytes: bytes.buffer,
          bytesOffset: bytes.offsetInBytes,
          numChannels: 4,
          order: img.ChannelOrder.rgba,
          rowStride: width * 4,
        );
      case VideoPixelFormat.encodedPng:
        return img.decodeImage(bytes);
      case VideoPixelFormat.nv12:
      case VideoPixelFormat.yuv420:
        return null;
    }
  }
}
