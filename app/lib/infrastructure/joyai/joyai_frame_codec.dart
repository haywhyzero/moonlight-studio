import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../domain/models/video_frame.dart';
import 'turbojpeg_ffi.dart';

/// JPEG encode/decode for the JoyAI wire protocol.
///
/// The official client sends centre-cropped JPEG frames sized to the session
/// resolution. We do the same. Work runs in long-lived worker isolates so a
/// 15-24 fps cloud session does not block Flutter's UI/raster threads and
/// does not pay the isolate-spawn cost (hundreds of ms) on every frame.
class JoyAiFrameCodec {
  static const int _poolSize = 2;

  static final List<_CodecWorker> _encodeWorkers = [];
  static final List<_CodecWorker> _decodeWorkers = [];
  static int _encodeNext = 0;
  static int _decodeNext = 0;
  static int _workerSerial = 0;

  static Future<_CodecWorker> _acquire(bool encode) async {
    final pool = encode ? _encodeWorkers : _decodeWorkers;
    if (pool.length < _poolSize) {
      final serial = _workerSerial++;
      pool.add(
          await _CodecWorker._spawn('codec-$serial-${encode ? 'e' : 'd'}'));
    }
    var next = encode ? _encodeNext : _decodeNext;
    final worker = pool[next % pool.length];
    if (encode) {
      _encodeNext = (next + 1) % pool.length;
    } else {
      _decodeNext = (next + 1) % pool.length;
    }
    await worker._sem.acquire();
    return worker;
  }

  static void _release(_CodecWorker worker) => worker._sem.release();

  /// Tears down every worker isolate (tests, app shutdown).
  static Future<void> shutdownWorkers() async {
    for (final w in [..._encodeWorkers, ..._decodeWorkers]) {
      w.dispose();
    }
    _encodeWorkers.clear();
    _decodeWorkers.clear();
    _encodeNext = 0;
    _decodeNext = 0;
    _workerSerial = 0;
  }

  /// Centre-crops [frame] to the session aspect ratio, resizes it to
  /// [targetWidth]×[targetHeight], and returns JPEG bytes.
  static Future<Uint8List> encodeJpeg(
    VideoFrame frame, {
    required int targetWidth,
    required int targetHeight,
    int quality = 80,
  }) async {
    final worker = await _acquire(true);
    try {
      final transfer = TransferableTypedData.fromList([frame.bytes]);
      final result = await worker._send({
        'op': 'encode',
        'transfer': transfer,
        'width': frame.width,
        'height': frame.height,
        'format': frame.format.index,
        'targetWidth': targetWidth,
        'targetHeight': targetHeight,
        'quality': quality,
      });
      return result as Uint8List;
    } finally {
      _release(worker);
    }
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
      // Linear (bilinear) is ~2× faster than average and visually identical
      // at these downscale ratios.
      interpolation: img.Interpolation.linear,
    );
    return img.encodeJpg(resized, quality: quality);
  }

  /// Decodes a server JPEG back to BGRA so the preview and the virtual camera
  /// both take the cheap raw-pixel path.
  static Future<VideoFrame> decodeJpeg(
    Uint8List bytes, {
    required DateTime timestamp,
  }) async {
    final worker = await _acquire(false);
    try {
      final transfer = TransferableTypedData.fromList([bytes]);
      final result = await worker._send({
        'op': 'decode',
        'transfer': transfer,
      }) as ({int width, int height, Uint8List bytes});
      return VideoFrame(
        bytes: result.bytes,
        width: result.width,
        height: result.height,
        format: VideoPixelFormat.bgra8888,
        timestamp: timestamp,
      );
    } finally {
      _release(worker);
    }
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

/// A long-lived codec isolate with a one-slot semaphore. [TransferableTypedData]
/// moves frame bytes in and out without copying, so the per-frame cost is the
/// actual encode/decode work, not isolate spawn.
class _CodecWorker {
  _CodecWorker._(this._receivePort) {
    _receivePort.listen(_onMessage);
  }

  /// Completes when the isolate announces its control SendPort.
  final Completer<void> _handshake = Completer<void>();
  late final SendPort _port;
  final ReceivePort _receivePort;
  final _Semaphore _sem = _Semaphore(1);
  final Map<int, Completer<Object?>> _pending = {};
  int _nextId = 1;

  static Future<_CodecWorker> _spawn(String name) async {
    final receive = ReceivePort();
    final worker = _CodecWorker._(receive);
    await Isolate.spawn<_CodecSpawnArgs>(
      _workerMain,
      (hostPort: receive.sendPort, name: name),
      errorsAreFatal: true,
      debugName: name,
    );
    // The isolate announces itself by sending its SendPort over the
    // control port. Fail loudly instead of hanging if it never does.
    await worker._handshake.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw StateError('codec worker "$name" never started'),
    );
    return worker;
  }

  void _onMessage(dynamic message) {
    if (message is SendPort) {
      if (!_handshake.isCompleted) {
        _port = message;
        _handshake.complete();
      }
      return;
    }
    if (message is! Map) return;
    final id = message['id'];
    final completer = id is int ? _pending.remove(id) : null;
    if (completer == null) return;
    if (message['ok'] == true) {
      completer.complete(message['result']);
    } else {
      completer.completeError(
        StateError('codec worker failed: ${message['error']}'),
      );
    }
  }

  Future<Object?> _send(Map<String, Object?> request) {
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _port.send({...request, 'id': id});
    return completer.future;
  }

  void dispose() {
    for (final completer in _pending.values) {
      completer.completeError(StateError('codec worker disposed'));
    }
    _pending.clear();
    _receivePort.close();
    if (_handshake.isCompleted) {
      _port.send({'op': 'shutdown', 'id': 0});
    }
  }

  static void _workerMain(_CodecSpawnArgs args) {
    final SendPort hostPort = args.hostPort;
    final ready = ReceivePort();
    hostPort.send(ready.sendPort);
    bool running = true;
    ready.listen((dynamic message) {
      if (!running) return;
      final request = Map<String, Object?>.from(message as Map);
      final id = request.remove('id');
      try {
        switch (request['op']) {
          case 'encode':
            final transfer = request['transfer'] as TransferableTypedData;
            final bytes = transfer.materialize().asUint8List();
            final width = request['width'] as int;
            final height = request['height'] as int;
            final format = VideoPixelFormat.values[request['format'] as int];
            final targetWidth = request['targetWidth'] as int;
            final targetHeight = request['targetHeight'] as int;
            final quality = request['quality'] as int;
            // TurboJPEG when the DLL is present: ~10 ms instead of ~400 ms.
            // Pure-Dart fallback keeps every other platform/format working.
            Uint8List? jpeg;
            switch (format) {
              case VideoPixelFormat.bgra8888:
                jpeg = TurboJpeg.encodeJpegBgra(
                  bytes,
                  width: width,
                  height: height,
                  targetWidth: targetWidth,
                  targetHeight: targetHeight,
                  quality: quality,
                );
              case VideoPixelFormat.rgba8888:
                jpeg = TurboJpeg.encodeJpegRgba(
                  bytes,
                  width: width,
                  height: height,
                  targetWidth: targetWidth,
                  targetHeight: targetHeight,
                  quality: quality,
                );
              case VideoPixelFormat.nv12:
              case VideoPixelFormat.yuv420:
              case VideoPixelFormat.encodedPng:
                jpeg = null;
            }
            jpeg ??= JoyAiFrameCodec.encodeJpegSync(
              bytes,
              width: width,
              height: height,
              format: format,
              targetWidth: targetWidth,
              targetHeight: targetHeight,
              quality: quality,
            );
            hostPort.send({'ok': true, 'result': jpeg, 'id': id});
          case 'decode':
            final transfer = request['transfer'] as TransferableTypedData;
            final result = JoyAiFrameCodec.decodeJpegSync(
                transfer.materialize().asUint8List());
            hostPort.send({
              'ok': true,
              'result': (
                width: result.width,
                height: result.height,
                bytes: result.bytes,
              ),
              'id': id,
            });
          case 'shutdown':
            running = false;
            ready.close();
          default:
            hostPort.send({'ok': false, 'error': 'unknown op', 'id': id});
        }
      } catch (error) {
        hostPort.send({'ok': false, 'error': '$error', 'id': id});
      }
    });
  }
}

typedef _CodecSpawnArgs = ({SendPort hostPort, String name});

/// Minimal counting semaphore so at most [_CodecWorker._poolSize] frames are
/// in flight per worker and callers never pile work onto a busy isolate.
class _Semaphore {
  _Semaphore(this._max);

  final int _max;
  int _active = 0;
  final List<Completer<void>> _waiters = [];

  Future<void> acquire() {
    if (_active < _max) {
      _active++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
      return;
    }
    _active--;
  }
}
