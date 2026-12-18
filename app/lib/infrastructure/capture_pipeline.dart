import 'dart:async';
import '../../core/logging/session_log.dart';
import 'camera/ffmpeg_camera_capture.dart';
import 'camera/camera_format.dart';
import 'audio/ffmpeg_audio_capture.dart';
import '../domain/models/video_frame.dart';
import '../domain/pipeline/studio_session.dart';
import '../domain/pipeline/pipeline_health.dart';
import 'latest_frame_scheduler.dart';

/// Owns the actual FFmpeg capture processes and feeds their output into a
/// StudioSession. This is the piece that was missing before: engines were
/// wired to each other, but nothing was ever calling
/// session.processVideoFrame/processAudioFrame with real camera/mic data.
class CapturePipeline {
  final StudioSession session;
  final String cameraDeviceName;
  final String microphoneDeviceName;

  /// Capture resolution/frame rate. Defaults match
  /// [FfmpegCameraCapture.defaultWidth] and friends.
  final int captureWidth;
  final int captureHeight;
  final int captureFps;

  FfmpegCameraCapture? _camera;
  FfmpegAudioCapture? _mic;
  StreamSubscription? _videoSub;
  StreamSubscription? _audioSub;
  int _videoFrameCount = 0;
  late final LatestFrameScheduler<VideoFrame> _videoScheduler =
      LatestFrameScheduler<VideoFrame>(
    process: session.processVideoFrame,
    onError: (error, stackTrace) {
      // A stage inside StudioSession already reported a specific failure
      // (e.g. "avatar engine") before rethrowing. Do not overwrite it with
      // the generic scheduler stage.
      if (session.health.isOk) {
        session.reportHealth(PipelineHealth.failed(
          stage: 'video pipeline',
          message: error.toString(),
          detail: stackTrace.toString(),
        ));
      }
      print('[CapturePipeline] video processing error: $error');
    },
    onDrop: session.metrics.recordDroppedFrame,
  );

  int get droppedVideoFrames => _videoScheduler.droppedFrames;

  CapturePipeline({
    required this.session,
    required this.cameraDeviceName,
    required this.microphoneDeviceName,
    this.captureWidth = FfmpegCameraCapture.defaultWidth,
    this.captureHeight = FfmpegCameraCapture.defaultHeight,
    this.captureFps = FfmpegCameraCapture.defaultFps,
  });

  Future<void> start() async {
    // Ask the device which modes it actually supports before opening it.
    // Guessing 640x360@24 made cameras that only advertise 640x480/720p fail
    // with "Could not set video options" and never start.
    List<CameraFormat> formats = const [];
    try {
      formats = await const FfmpegCameraFormats()
          .list(cameraDeviceName)
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      formats = const [];
      SessionLog.write(
        'capture',
        'camera format probe timed out after 20s; using FFmpeg defaults',
      );
      session.reportCaptureWarning(
        'Camera format probe timed out after 20s; using FFmpeg defaults.',
      );
    }
    final native = chooseCameraFormat(
      formats,
      targetWidth: captureWidth,
      targetHeight: captureHeight,
      targetFps: captureFps,
    );
    // ignore: avoid_print
    print('[CapturePipeline] camera modes=${formats.length} '
        'selected=${native ?? 'ffmpeg default'}');
    session.reportCaptureWarning(null);

    _camera = FfmpegCameraCapture(
      deviceName: cameraDeviceName,
      width: captureWidth,
      height: captureHeight,
      fps: captureFps,
      nativeFormat: native,
      onWarning: session.reportCaptureWarning,
      onBufferOverrun: session.metrics.recordCameraOverruns,
    );
    _mic = FfmpegAudioCapture(deviceName: microphoneDeviceName);

    await _camera!.start();
    SessionLog.write('capture', 'camera ffmpeg process started');
    await _mic!.start();
    SessionLog.write('capture', 'microphone ffmpeg process started');

    // Keep at most one pending frame, replacing it with newer captures so
    // the pipeline stays bounded and resumes from the freshest available
    // image after slow inference.
    _videoSub = _camera!.frames.listen((frame) {
      // Capture-side numbers: how fast the device delivers and how long the
      // bytes waited in FFmpeg's buffer before reaching the scheduler.
      session.metrics.recordCapturedFrame(frame.timestamp);
      session.metrics.recordCaptureQueueDepth(_camera!.queuedFrames);
      _videoFrameCount++;
      if (_videoFrameCount <= 3 || _videoFrameCount % 60 == 0) {
        SessionLog.write(
          'capture',
          'video frame #$_videoFrameCount received from ffmpeg',
        );
      }
      _videoScheduler.add(frame);
    }, onError: (e) => _reportDeviceError('camera capture', e));
    SessionLog.write('capture', 'video subscriptions active');

    // Audio frames are small (a few KB) and cheap to process compared to
    // video, so they're not gated the same way — dropping audio would be
    // audible glitching, whereas dropping a video frame is invisible.
    _audioSub = _mic!.frames.listen(
      session.processAudioFrame,
      onError: (e) => _reportDeviceError('microphone capture', e),
    );
  }

  void _reportDeviceError(String stage, Object error) {
    session.reportHealth(PipelineHealth.failed(
      stage: stage,
      message: error.toString(),
    ));
    print('[CapturePipeline] $stage error: $error');
  }

  Future<void> stop() async {
    await _videoSub?.cancel();
    await _audioSub?.cancel();
    await _videoScheduler.close();
    await _camera?.dispose();
    await _mic?.dispose();
    _camera = null;
    _mic = null;
  }
}
