import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../core/logging/session_log.dart';
import '../../domain/models/video_frame.dart';
import '../runtime/runtime_paths.dart';

/// H.264 encode/decode for the JoyAI wire protocol.
///
/// Two persistent FFmpeg child processes per session:
/// * an encoder fed raw BGRA on stdin that emits Annex-B H.264 access units
///   (one AU per binary WebSocket message, SPS/PPS repeated on every IDR,
///   zero-latency, keyframe interval <= 16 frames);
/// * a decoder fed Annex-B packets on stdin that emits raw BGRA frames.
///
/// FFmpeg is already a hard requirement of the app (camera/audio capture),
/// so nothing is redistributed here. On any spawn/encode failure the engine
/// falls back to the MJPEG paths.
class JoyAiH264Codec {
  /// True when this machine could plausibly run the H.264 pipeline. The
  /// encoder itself is verified when it is spawned; a failure there falls
  /// back to MJPEG.
  static bool get isSupported {
    if (!Platform.isWindows) return false;
    if (findBundledFfmpegExecutable() != null) return true;
    if (findManagedFfmpegExecutable() != null) return true;
    final path = Platform.environment['PATH'];
    if (path == null) return false;
    for (final dir in path.split(';')) {
      if (dir.isEmpty) continue;
      if (File('$dir${Platform.pathSeparator}ffmpeg.exe').existsSync()) {
        return true;
      }
    }
    return false;
  }

  /// Centre-crops [frame] like the JPEG path and returns raw BGRA bytes at
  /// [targetWidth]x[targetHeight]. Runs in a persistent worker isolate.
  static Future<Uint8List> prepareFrame(
    VideoFrame frame, {
    required int targetWidth,
    required int targetHeight,
  }) async {
    return _Preparer.instance.then(
      (worker) => worker.prepare(
        frame.bytes,
        width: frame.width,
        height: frame.height,
        format: frame.format.index,
        targetWidth: targetWidth,
        targetHeight: targetHeight,
      ),
    );
  }

  static Future<void> shutdown() => _Preparer.dispose();
}

/// Persistent per-session H.264 encoder.
///
/// [encodeFrame] takes raw BGRA pixels and completes with exactly one
/// Annex-B access unit (start-code prefixed, never AVCC). The first frame of
/// a fresh encoder is an IDR; the GOP is bounded by [JoyAiFrameProcessor]'s
/// fps (<= 16-frame keyframe interval) and headers repeat on every keyframe.
class JoyAiH264Encoder {
  JoyAiH264Encoder({
    required this.width,
    required this.height,
    this.fps = 15,
  });

  final int width;
  final int height;
  final int fps;

  Process? _process;
  IOSink? _stdin;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  _AuCollector? _collector;
  Completer<Uint8List?>? _pending;
  Timer? _idleTimer;
  String _stderrTail = '';
  bool _closed = false;

  bool get isRunning => _process != null && !_closed;

  /// Spawns FFmpeg and verifies the encoder stayed up (a build without
  /// libx264 exits immediately with an error).
  Future<void> start() async {
    if (!Platform.isWindows) {
      throw UnsupportedError('H.264 JoyAI sessions require Windows/FFmpeg.');
    }
    final keyint = fps <= 16 ? fps : 16;
    final args = <String>[
      '-hide_banner',
      '-loglevel',
      'error',
      '-f',
      'rawvideo',
      '-pix_fmt',
      'bgra',
      '-s',
      '${width}x$height',
      '-r',
      '$fps',
      '-i',
      'pipe:0',
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
      '-preset',
      'veryfast',
      '-tune',
      'zerolatency',
      '-g',
      '$keyint',
      '-bf',
      '0',
      '-profile:v',
      'main',
      '-x264-params',
      'scenecut=0:aud=1:repeat-headers=1:bframes=0:rc-lookahead=0:mbtree=0',
      // The server's uplink decoder assumes Chrome-style BT.709/tv.
      // Full-range RGB in, limited-range BT.709 YUV out (what the server's
      // uplink decoder expects), and tag the stream VUI to match.
      '-vf',
      'scale=in_range=full:out_range=limited:out_color_matrix=bt709',
      '-color_range',
      'tv',
      '-colorspace',
      'bt709',
      '-color_primaries',
      'bt709',
      '-color_trc',
      'bt709',
      '-f',
      'h264',
      'pipe:1',
    ];
    final process = await Process.start(
      resolveFfmpegExecutable('ffmpeg'),
      args,
    );
    _process = process;
    _stdin = process.stdin;
    process.stderr
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      final text = line.trim();
      if (text.isNotEmpty) _stderrTail = text;
    });
    _collector = _AuCollector((au) {
      final pending = _pending;
      if (pending != null && !pending.isCompleted) pending.complete(au);
    });
    _stdoutSub = process.stdout.listen(
      (chunk) {
        _collector?.add(Uint8List.fromList(chunk));
        _idleTimer?.cancel();
        // Flush a trailing AU when the pipe goes quiet: x264 writes one AU
        // per input frame, so 12 ms of silence means the AU is complete.
        _idleTimer = Timer(
          const Duration(milliseconds: 12),
          () => _collector?.flushIdle(),
        );
      },
      onError: (Object error) {
        SessionLog.write('joyai', 'h264 encoder stdout error: $error');
      },
    );
    var exited = false;
    unawaited(
      process.exitCode.then((code) {
        exited = true;
        if (_closed) return;
        final pending = _pending;
        if (pending != null && !pending.isCompleted) pending.complete(null);
        SessionLog.write(
          'joyai',
          'h264 encoder exited code=$code: $_stderrTail',
        );
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (exited) {
      throw StateError('FFmpeg H.264 encoder failed to start: $_stderrTail');
    }
  }

  /// Encodes one raw-BGRA frame. Completes with one Annex-B access unit, or
  /// null when the encoder died or produced nothing in time.
  Future<Uint8List?> encodeFrame(Uint8List bgra) async {
    final sink = _stdin;
    if (sink == null || _closed) return null;
    final completer = Completer<Uint8List?>();
    _pending = completer;
    try {
      sink.add(bgra);
    } catch (_) {
      _pending = null;
      return null;
    }
    try {
      return await completer.future.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      SessionLog.write('joyai', 'h264 encode timed out (no access unit)');
      return null;
    } finally {
      _pending = null;
    }
  }

  Future<void> close() async {
    _closed = true;
    _idleTimer?.cancel();
    final pending = _pending;
    if (pending != null && !pending.isCompleted) pending.complete(null);
    try {
      _stdin?.close();
    } catch (_) {}
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    final process = _process;
    _process = null;
    _stdin = null;
    if (process != null) {
      try {
        process.kill();
      } catch (_) {}
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
  }
}

/// Persistent per-session H.264 decoder.
///
/// Packets must be fed in order via [decodePacket] (P-frames depend on all
/// prior frames — never drop one while decoding). Returns the decoded BGRA
/// frame, or null when no picture has been decoded yet.
class JoyAiH264Decoder {
  JoyAiH264Decoder({required this.width, required this.height});

  final int width;
  final int height;

  int get _frameBytes => width * height * 4;

  Process? _process;
  IOSink? _stdin;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  Uint8List _pendingBytes = Uint8List(0);
  Completer<Uint8List?>? _pending;
  String _stderrTail = '';
  bool _closed = false;
  int _decodedFrames = 0;

  int get decodedFrames => _decodedFrames;

  Future<void> start() async {
    if (!Platform.isWindows) {
      throw UnsupportedError('H.264 JoyAI sessions require Windows/FFmpeg.');
    }
    // Output is BGRA; FFmpeg's swscale honours the stream VUI (the server
    // downlink says BT.601/tv), matching the MJPEG path's colours.
    final args = <String>[
      '-hide_banner',
      '-loglevel',
      'error',
      '-f',
      'h264',
      '-i',
      'pipe:0',
      '-f',
      'rawvideo',
      '-pix_fmt',
      'bgra',
      'pipe:1',
    ];
    final process = await Process.start(
      resolveFfmpegExecutable('ffmpeg'),
      args,
    );
    _process = process;
    _stdin = process.stdin;
    _pendingBytes = Uint8List(0);
    process.stderr
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      final text = line.trim();
      if (text.isNotEmpty) _stderrTail = text;
    });
    _stdoutSub = process.stdout.listen(
      _onStdout,
      onError: (Object error) {
        SessionLog.write('joyai', 'h264 decoder stdout error: $error');
      },
    );
    var exited = false;
    unawaited(
      process.exitCode.then((code) {
        exited = true;
        if (_closed) return;
        final pending = _pending;
        if (pending != null && !pending.isCompleted) pending.complete(null);
        SessionLog.write(
          'joyai',
          'h264 decoder exited code=$code: $_stderrTail',
        );
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    if (exited) {
      throw StateError('FFmpeg H.264 decoder failed to start: $_stderrTail');
    }
  }

  /// Feeds one Annex-B packet and waits (briefly) for the decoded picture.
  Future<VideoFrame?> decodePacket(Uint8List packet) async {
    final sink = _stdin;
    if (sink == null || _closed) return null;
    final completer = Completer<Uint8List?>();
    _pending = completer;
    try {
      sink.add(packet);
    } catch (_) {
      _pending = null;
      return null;
    }
    try {
      final bytes = await completer.future
          .timeout(const Duration(milliseconds: 800));
      if (bytes == null) return null;
      return VideoFrame(
        bytes: bytes,
        width: width,
        height: height,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      );
    } on TimeoutException {
      // No picture yet (pre-keyframe packets are gated upstream, so this is
      // rare); the engine keeps the last rendered frame.
      return null;
    } finally {
      _pending = null;
    }
  }

  void _onStdout(List<int> chunk) {
    var buffer = _pendingBytes;
    if (buffer.isNotEmpty) {
      final merged = Uint8List(buffer.length + chunk.length)
        ..setRange(0, buffer.length, buffer)
        ..setRange(buffer.length, buffer.length + chunk.length, chunk);
      buffer = merged;
    } else {
      buffer = Uint8List.fromList(chunk);
    }
    Uint8List? deliver;
    while (buffer.length >= _frameBytes) {
      deliver = Uint8List.fromList(buffer.sublist(0, _frameBytes));
      buffer = Uint8List.fromList(buffer.sublist(_frameBytes));
      _decodedFrames++;
    }
    _pendingBytes = buffer;
    final pending = _pending;
    if (deliver != null) {
      if (pending != null && !pending.isCompleted) {
        pending.complete(deliver);
      }
      // Undelivered backlog frames are dropped: only the newest picture
      // matters for a live avatar preview.
    }
  }

  /// Recreates the decoder process (used after a server flow_drop reset).
  Future<void> reset() async {
    await close();
    _closed = false;
    await start();
  }

  Future<void> close() async {
    _closed = true;
    final pending = _pending;
    if (pending != null && !pending.isCompleted) pending.complete(null);
    try {
      _stdin?.close();
    } catch (_) {}
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    final process = _process;
    _process = null;
    _stdin = null;
    if (process != null) {
      try {
        process.kill();
      } catch (_) {}
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
  }
}

/// Splits an Annex-B byte stream into access units using x264's AUD
/// (nal_unit_type 9) plus SPS/PPS boundaries, so one WebSocket message
/// carries exactly one AU with its in-band headers.
class _AuCollector {
  _AuCollector(this._onAu);

  final void Function(Uint8List au) _onAu;
  Uint8List _buf = Uint8List(0);
  int _scanFrom = 0;
  int _auStart = -1;
  int _lastScStart = -1;
  int _lastScEnd = -1;
  bool _hasVcl = false;

  void add(Uint8List chunk) {
    final merged = Uint8List(_buf.length + chunk.length)
      ..setRange(0, _buf.length, _buf)
      ..setRange(_buf.length, _buf.length + chunk.length, chunk);
    _buf = merged;
    _scan();
  }

  /// Called when the encoder output has been quiet for a frame interval:
  /// any trailing (partial-delivery) AU is complete.
  void flushIdle() {
    if (_auStart >= 0 && _hasVcl) {
      _emitAu(_buf.length);
    }
  }

  void _scan() {
    var i = _scanFrom;
    while (true) {
      final sc = _findStartCode(i);
      if (sc < 0) break;
      final scEnd = sc + 3;
      if (_lastScEnd >= 0) {
        _handleNal(_lastScEnd, sc);
        if (_closedByFlush) return;
      }
      _lastScStart = sc;
      _lastScEnd = scEnd;
      if (_auStart < 0) _auStart = sc;
      i = scEnd;
    }
    // Keep two bytes: a start code may straddle the next chunk.
    _scanFrom = _buf.length > 2 ? _buf.length - 2 : 0;
  }

  bool _closedByFlush = false;

  void _handleNal(int dataStart, int dataEnd) {
    if (dataStart >= dataEnd || dataStart >= _buf.length) return;
    final type = (_buf[dataStart] >> 1) & 0x1f;
    if (type >= 1 && type <= 5) {
      _hasVcl = true;
      return;
    }
    // AUD/SPS/PPS after VCL data starts the next AU.
    if ((type == 7 || type == 8 || type == 9) && _hasVcl) {
      _emitAu(_lastScStart);
      _closedByFlush = true;
    }
  }

  void _emitAu(int end) {
    _closedByFlush = false;
    if (_auStart < 0 || end <= _auStart) return;
    final au = Uint8List.fromList(Uint8List.sublistView(_buf, _auStart, end));
    // The AU we cut at starts exactly at [end] (the control NAL's start
    // code), so the remainder becomes the new buffer.
    _buf = Uint8List.fromList(Uint8List.sublistView(_buf, end));
    _auStart = 0;
    _lastScStart = -1;
    _lastScEnd = -1;
    _hasVcl = false;
    _scanFrom = 0;
    if (au.isNotEmpty) _onAu(au);
  }

  int _findStartCode(int from) {
    final buf = _buf;
    for (var i = from; i + 2 < buf.length; i++) {
      if (buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1) return i;
    }
    return -1;
  }
}

/// One long-lived isolate that centre-crops, resizes and converts captured
/// frames to raw BGRA for the encoder (same geometry as the JPEG path).
class _Preparer {
  static Future<_Preparer>? _instance;
  static int _serial = 0;

  static Future<_Preparer> get instance => _instance ??= _spawn();

  static Future<void> dispose() async {
    final pending = _instance;
    _instance = null;
    (await pending)?.terminate();
  }

  final ReceivePort _receivePort;
  late final Isolate _isolate;
  final Map<int, Completer<Uint8List>> _requests = {};
  int _nextId = 0;

  _Preparer._(this._receivePort) {
    _receivePort.listen((message) {
      if (message is Map) {
        final id = message['id'];
        final completer = _requests.remove(id);
        if (completer != null && !completer.isCompleted) {
          final error = message['error'];
          if (error is String) {
            completer.completeError(StateError(error));
          } else {
            completer.complete(message['bytes'] as Uint8List);
          }
        }
      }
    });
  }

  static Future<_Preparer> _spawn() async {
    final serial = _serial++;
    final receivePort = ReceivePort();
    final completer = Completer<_Preparer>();
    final isolate = await Isolate.spawn(
      _entry,
      _PreparerMessage(receivePort.sendPort, 'prepare-$serial'),
    );
    receivePort.listen((reply) {
      if (reply is SendPort) {
        final worker = _Preparer._(receivePort);
        worker._isolate = isolate;
        completer.complete(worker);
      }
    });
    return completer.future;
  }

  static void _entry(_PreparerMessage message) {
    final rx = ReceivePort();
    message.host.send(rx.sendPort);
    rx.listen((msg) {
      final id = (msg as Map)['id'];
      try {
        final bytes = _prepare(msg);
        message.host.send({'id': id, 'bytes': bytes});
      } catch (error) {
        message.host.send({'id': id, 'error': '$error'});
      }
    });
  }

  static Uint8List _prepare(Map<dynamic, dynamic> msg) {
    final transfer = msg['transfer'] as TransferableTypedData;
    final bytes = transfer.materialize().asUint8List();
    final width = msg['width'] as int;
    final height = msg['height'] as int;
    final targetWidth = msg['targetWidth'] as int;
    final targetHeight = msg['targetHeight'] as int;
    final src = switch (msg['format'] as int) {
      0 => img.Image.fromBytes(
        width: width,
        height: height,
        bytes: bytes.buffer,
        bytesOffset: bytes.offsetInBytes,
        numChannels: 4,
        order: img.ChannelOrder.bgra,
        rowStride: width * 4,
      ),
      1 => img.Image.fromBytes(
        width: width,
        height: height,
        bytes: bytes.buffer,
        bytesOffset: bytes.offsetInBytes,
        numChannels: 4,
        order: img.ChannelOrder.rgba,
        rowStride: width * 4,
      ),
      _ => throw UnsupportedError(
        'JoyAI cannot H.264-encode ${VideoPixelFormat.values[msg['format'] as int].name} frames.',
      ),
    };
    final targetAspect = targetWidth / targetHeight;
    final sourceAspect = src.width / src.height;
    final img.Image cropped;
    if (sourceAspect > targetAspect) {
      final cropWidth = (src.height * targetAspect).round();
      final x = ((src.width - cropWidth) / 2).round().clamp(
        0,
        src.width - 1,
      );
      cropped = img.copyCrop(
        src,
        x: x,
        y: 0,
        width: cropWidth.clamp(1, src.width),
        height: src.height,
      );
    } else {
      final cropHeight = (src.width / targetAspect).round();
      final y = ((src.height - cropHeight) / 2).round().clamp(
        0,
        src.height - 1,
      );
      cropped = img.copyCrop(
        src,
        x: 0,
        y: y,
        width: src.width,
        height: cropHeight.clamp(1, src.height),
      );
    }
    final resized = img.copyResize(
      cropped,
      width: targetWidth,
      height: targetHeight,
      interpolation: img.Interpolation.linear,
    );
    return resized.getBytes(order: img.ChannelOrder.bgra);
  }

  Future<Uint8List> prepare(
    Uint8List bytes, {
    required int width,
    required int height,
    required int format,
    required int targetWidth,
    required int targetHeight,
  }) {
    final id = _nextId++;
    final completer = Completer<Uint8List>();
    _requests[id] = completer;
    _receivePort.sendPort.send({
      'id': id,
      'transfer': TransferableTypedData.fromList([bytes]),
      'width': width,
      'height': height,
      'format': format,
      'targetWidth': targetWidth,
      'targetHeight': targetHeight,
    });
    return completer.future;
  }

  void terminate() {
    _isolate.kill(priority: Isolate.immediate);
    _receivePort.close();
    for (final completer in _requests.values) {
      if (!completer.isCompleted) completer.completeError(StateError('disposed'));
    }
    _requests.clear();
  }
}

class _PreparerMessage {
  const _PreparerMessage(this.host, this.name);

  final SendPort host;
  final String name;
}