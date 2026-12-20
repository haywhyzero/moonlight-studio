import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../../core/logging/session_log.dart';
import '../../domain/models/video_frame.dart';
import '../runtime/runtime_paths.dart';
import 'camera_format.dart';

/// Actually captures frames from a Windows dshow camera device by piping
/// raw BGRA video out of FFmpeg. This is the class that makes "camera
/// preview" real instead of a placeholder icon.
///
/// When [nativeFormat] is supplied (see [FfmpegCameraFormats]), the device is
/// opened in a mode it actually advertises, so cameras that do not support the
/// guessed size no longer fail with "Could not set video options". FFmpeg only
/// runs its scale filter when that native mode differs from [width]x[height].
class FfmpegCameraCapture {
  static const int defaultWidth = 640;
  static const int defaultHeight = 360;
  static const int defaultFps = 24;

  final String deviceName;
  final int width;
  final int height;
  final int fps;
  final String ffmpegPath;
  final CameraFormat? nativeFormat;

  /// Called with a user-facing message when the device cannot keep up
  /// ("real-time buffer ... too full"), and with null once it has been quiet
  /// again for a while.
  final void Function(String? message)? onWarning;

  /// Called with the running total whenever FFmpeg reports a buffer overrun.
  final void Function(int total)? onBufferOverrun;

  Process? _process;
  StreamSubscription<List<int>>? _stdoutSub;
  final _frameController = StreamController<VideoFrame>.broadcast();

  // Efficient accumulation: keep raw chunks in a queue and only copy bytes
  // once, into the final frame buffer, instead of re-copying everything
  // accumulated so far on every incoming chunk (that O(n^2) pattern is
  // what was pegging CPU/RAM before this fix).
  final List<Uint8List> _pendingChunks = [];
  int _pendingLength = 0;
  DateTime? _frameStartedAt;
  late final int _frameByteSize;

  int _bufferOverruns = 0;
  int _overrunsAtLastCheck = 0;
  DateTime? _lastOverrunNotice;
  Timer? _quietTimer;

  FfmpegCameraCapture({
    required this.deviceName,
    this.width = defaultWidth,
    this.height = defaultHeight,
    this.fps = defaultFps,
    this.ffmpegPath = 'ffmpeg',
    this.nativeFormat,
    this.onWarning,
    this.onBufferOverrun,
  }) {
    _frameByteSize = width * height * 4; // BGRA, 4 bytes/pixel
  }

  Stream<VideoFrame> get frames => _frameController.stream;

  /// Frames currently buffered ahead of the frame being assembled. A number
  /// that keeps growing means capture outruns processing.
  int get queuedFrames => _pendingLength ~/ _frameByteSize;

  /// Total "real-time buffer too full" notices reported by FFmpeg.
  int get bufferOverruns => _bufferOverruns;

  Future<void> start() async {
    final native = nativeFormat;
    final inputWidth = native?.width ?? width;
    final inputHeight = native?.height ?? height;
    final inputFps = native?.fps ?? fps;
    // Always scale to the target resolution, even if the native mode matches.
    // This ensures the frame bytes we hand to the encoder are already the
    // right size, so JPEG encode is cheap instead of downsampling a 720p
    // camera frame to 360p every time.
    const needsScale = true;

    // Capture stays top-down: the preview and every other pipeline stage must
    // see the camera exactly as FFmpeg delivers it. The virtual camera's
    // orientation is corrected separately on its own output path (see
    // MoonlightVirtualCameraProvider), so flipping here would also flip the
    // in-app preview.
    final filterParts = [
      if (needsScale) 'scale=$width:$height',
    ];

    final args = [
      '-hide_banner',
      '-loglevel', 'error',
      // Keep startup and per-frame buffering small; the captured camera is
      // read as fast as the pipeline can accept it.
      '-probesize', '32',
      '-analyzeduration', '0',
      '-f', 'dshow',
      '-rtbufsize', '100M',
      '-video_size', '${inputWidth}x$inputHeight',
      '-framerate', '$inputFps',
      if (native != null) ...['-pixel_format', native.pixelFormat],
      '-i', 'video=$deviceName',
      if (filterParts.isNotEmpty) ...['-vf', filterParts.join(',')],
      '-pix_fmt', 'bgra',
      '-f', 'rawvideo',
      'pipe:1',
    ];

    // No runInShell here either — see FfmpegCameraDiscovery for why the
    // extra cmd.exe hop is avoided from a GUI (non-console) process.
    _process = await Process.start(resolveFfmpegExecutable(ffmpegPath), args);

    _stdoutSub = _process!.stdout.listen(_onData, onError: (e) {
      _frameController.addError(e);
    });

    _process!.stderr
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      final text = line.trim();
      if (text.isEmpty) return;
      SessionLog.write('camera:ffmpeg', text);
      // No print() here: FFmpeg writes a progress line per frame, and in a
      // release build stdout is an undrained pipe that blocks once full.
      _handleStderrLine(text);
    });

    _quietTimer?.cancel();
    _quietTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      final total = _bufferOverruns;
      if (total == _overrunsAtLastCheck) {
        _overrunsAtLastCheck = total;
        if (_lastOverrunNotice != null) {
          _lastOverrunNotice = null;
          onWarning?.call(null);
        }
      } else {
        _overrunsAtLastCheck = total;
      }
    });
  }

  void _handleStderrLine(String line) {
    final lower = line.toLowerCase();
    if (!lower.contains('too full')) return;

    _bufferOverruns++;
    onBufferOverrun?.call(_bufferOverruns);

    final now = DateTime.now();
    final last = _lastOverrunNotice;
    // The same overflow repeats every few frames; tell the user once per
    // warm-up period instead of turning the log into noise.
    if (last != null && now.difference(last) < const Duration(seconds: 5)) {
      return;
    }
    _lastOverrunNotice = now;
    onWarning?.call(
      'The camera is delivering frames faster than the app can consume them '
      '(FFmpeg reported a full capture buffer $_bufferOverruns times). Frames '
      'are dropped, not duplicated. This is expected when one processed frame '
      'takes longer than a capture interval; the engine, not camera capture, '
      'is the bottleneck. Close apps competing for the camera or CPU if it '
      'persists.',
    );
  }

  void _onData(List<int> chunk) {
    final arrivedAt = DateTime.now();
    // Age is measured from when the first byte of this frame reached the
    // app, not from when its last chunk happened to be assembled.
    _frameStartedAt ??= arrivedAt;

    // Process.stdout already yields Uint8List chunks in practice, but
    // guard against the List<int> interface type just in case.
    _pendingChunks.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
    _pendingLength += chunk.length;

    while (_pendingLength >= _frameByteSize) {
      final frameBytes = Uint8List(_frameByteSize);
      var copied = 0;
      while (copied < _frameByteSize) {
        final head = _pendingChunks.first;
        final needed = _frameByteSize - copied;
        if (head.length <= needed) {
          frameBytes.setRange(copied, copied + head.length, head);
          copied += head.length;
          _pendingChunks.removeAt(0);
        } else {
          frameBytes.setRange(copied, _frameByteSize, head, 0);
          _pendingChunks[0] = Uint8List.sublistView(head, needed);
          copied = _frameByteSize;
        }
      }
      _pendingLength -= _frameByteSize;

      _frameController.add(VideoFrame(
        bytes: frameBytes,
        width: width,
        height: height,
        format: VideoPixelFormat.bgra8888,
        timestamp: _frameStartedAt ?? arrivedAt,
      ));

      // Leftover bytes belong to the next frame, which started arriving in
      // this same chunk.
      _frameStartedAt = _pendingLength > 0 ? arrivedAt : null;
    }
  }

  Future<void> stop() async {
    _quietTimer?.cancel();
    _quietTimer = null;
    // Kill FFmpeg first so it stops writing to the stdout pipe, then release
    // the Dart subscription. Cancelling the subscription first closes the read
    // end of the pipe and makes FFmpeg fail with "Error submitting a packet to
    // the muxer: Broken pipe".
    final process = _process;
    if (process != null) {
      process.kill(ProcessSignal.sigterm);
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(const Duration(seconds: 3));
      }
      if (identical(_process, process)) _process = null;
    }
    await _stdoutSub?.cancel();
    _stdoutSub = null;
    _pendingChunks.clear();
    _pendingLength = 0;
    _frameStartedAt = null;
  }

  Future<void> dispose() async {
    await stop();
    await _frameController.close();
  }
}
