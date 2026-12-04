import 'dart:convert';
import 'dart:typed_data';

import '../../domain/models/engine_config.dart';
import '../../domain/models/video_frame.dart';
import '../../domain/services/frame_codec.dart';
import 'worker_ipc_client.dart';

/// Which wire version an engine uses for video frames.
///
/// Workers accept both on the same port, so this can be switched per engine
/// with the `transport` setting: `binary` (default, protocol v2) or `json`
/// (protocol v1, kept as a fallback and for A/B measurements).
enum FrameTransport { binary, json }

FrameTransport frameTransportFromConfig(EngineConfig config) =>
    config.getOr<String>('transport', 'binary') == 'json'
        ? FrameTransport.json
        : FrameTransport.binary;

/// Sends one video frame to a worker.
///
/// [header] must contain `type`/`seq` and any engine-specific fields. In
/// binary mode it also gets `width`, `height`, and `format`; the payload is
/// the raw BGRA buffer. Frames that are not raw BGRA (for example an encoded
/// PNG coming from another engine) fall back to the v1 PNG+base64 path even
/// when binary mode is selected, because re-labelling compressed bytes as raw
/// pixels would corrupt them.
void sendWorkerFrame(
  WorkerIpcClient ipc, {
  required Map<String, dynamic> header,
  required VideoFrame frame,
  required FrameTransport transport,
}) {
  final canSendRaw = frame.format == VideoPixelFormat.bgra8888;
  if (transport == FrameTransport.binary && canSendRaw) {
    ipc.sendFrame({
      ...header,
      'width': frame.width,
      'height': frame.height,
      'format': 'bgra8888',
    }, frame.bytes);
    return;
  }
  ipc.send({
    ...header,
    'payload_b64': base64Encode(FrameCodec.toPngBytes(frame)),
  });
}

/// Reads a video result from a worker message.
///
/// Binary results carry a raw BGRA payload plus `width`/`height`/`format`;
/// v1 results carry `payload_b64` PNG bytes. Missing dimensions fall back to
/// the source frame's size.
VideoFrame decodeWorkerFrame(
  Map<String, dynamic> message,
  VideoFrame sourceFrame,
) {
  final payload = message['payload'];
  if (payload is Uint8List) {
    final width = (message['width'] as num?)?.toInt() ?? sourceFrame.width;
    final height = (message['height'] as num?)?.toInt() ?? sourceFrame.height;
    final format = _formatFromMessage(message['format']);
    if (format == VideoPixelFormat.bgra8888 &&
        payload.length != width * height * 4) {
      throw FormatException(
        'BGRA payload is ${payload.length} bytes; expected '
        '${width * height * 4} for ${width}x$height.',
      );
    }
    return VideoFrame(
      // Copy: web_socket_channel may hand us a view with a non-zero offset,
      // and decoder APIs such as decodeImageFromPixels want a standalone
      // buffer.
      bytes: Uint8List.fromList(payload),
      width: width,
      height: height,
      format: format,
      timestamp: sourceFrame.timestamp,
    );
  }

  if (payload is List<int>) {
    return VideoFrame(
      bytes: Uint8List.fromList(payload),
      width: (message['width'] as num?)?.toInt() ?? sourceFrame.width,
      height: (message['height'] as num?)?.toInt() ?? sourceFrame.height,
      format: _formatFromMessage(message['format']),
      timestamp: sourceFrame.timestamp,
    );
  }

  final encoded = message['payload_b64'];
  if (encoded is! String) {
    throw const FormatException('Worker result contained no frame payload.');
  }
  return VideoFrame(
    bytes: base64Decode(encoded),
    width: (message['width'] as num?)?.toInt() ?? sourceFrame.width,
    height: (message['height'] as num?)?.toInt() ?? sourceFrame.height,
    format: VideoPixelFormat.encodedPng,
    timestamp: sourceFrame.timestamp,
  );
}

VideoPixelFormat _formatFromMessage(Object? value) {
  switch (value) {
    case 'bgra8888':
      return VideoPixelFormat.bgra8888;
    case 'rgba8888':
      return VideoPixelFormat.rgba8888;
    case 'png':
    case null:
      return VideoPixelFormat.encodedPng;
    default:
      throw FormatException('Unsupported worker frame format: $value');
  }
}
