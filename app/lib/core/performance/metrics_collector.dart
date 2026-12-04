import 'dart:async';

import 'windows_system_metrics.dart';

/// Real, measured performance numbers — not placeholders. FPS and latency
/// come directly from frame timestamps the pipeline already has; CPU/RAM
/// come from in-process kernel32 counters on Windows
/// (see [WindowsSystemMetrics]). On other platforms, or if the bindings are
/// unavailable, the corresponding field is null and the UI shows "N/A"
/// rather than a fabricated number.
class PerformanceSample {
  final double? fps;
  final double? latencyMs;
  final double? cpuPercent;
  final double? usedMemoryMb;
  final double? totalMemoryMb;
  final int droppedVideoFrames;

  /// Frames per second delivered by the capture device (before engine
  /// pacing), the age of the newest captured frame when it reached the
  /// scheduler, and how many frames were buffered ahead at that moment.
  final double? captureFps;
  final double? captureFrameAgeMs;
  final int captureQueueDepth;

  /// FFmpeg "real-time buffer too full" notices seen this run.
  final int cameraOverruns;

  const PerformanceSample({
    this.fps,
    this.latencyMs,
    this.cpuPercent,
    this.usedMemoryMb,
    this.totalMemoryMb,
    this.droppedVideoFrames = 0,
    this.captureFps,
    this.captureFrameAgeMs,
    this.captureQueueDepth = 0,
    this.cameraOverruns = 0,
  });

  static const empty = PerformanceSample();
}

class MetricsCollector {
  final List<DateTime> _recentFrameTimestamps = [];
  final List<DateTime> _recentCaptureTimestamps = [];
  double? _lastLatencyMs;
  double? _lastCaptureAgeMs;
  int _captureQueueDepth = 0;
  int _cameraOverruns = 0;
  Timer? _cpuPollTimer;
  double? _lastCpuPercent;
  double? _lastUsedMemoryMb;
  double? _lastTotalMemoryMb;
  int _droppedVideoFrames = 0;
  final WindowsSystemMetrics _systemMetrics = WindowsSystemMetrics();

  final _samplesController = StreamController<PerformanceSample>.broadcast();
  Stream<PerformanceSample> get samples => _samplesController.stream;

  void start() {
    _cpuPollTimer?.cancel();
    _recentFrameTimestamps.clear();
    _recentCaptureTimestamps.clear();
    _lastCaptureAgeMs = null;
    _captureQueueDepth = 0;
    _cameraOverruns = 0;
    _droppedVideoFrames = 0;
    _cpuPollTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _pollSystemStats());
    _pollSystemStats(); // fire once immediately rather than waiting 2s
  }

  /// Call once per frame the pipeline actually processes, passing the
  /// frame's original capture timestamp so latency reflects true
  /// end-to-end delay, not just the compositor's own processing time.
  void recordFrame(DateTime capturedAt) {
    final now = DateTime.now();
    _lastLatencyMs = now.difference(capturedAt).inMicroseconds / 1000.0;

    _recentFrameTimestamps.add(now);
    final cutoff = now.subtract(const Duration(seconds: 1));
    _recentFrameTimestamps.removeWhere((t) => t.isBefore(cutoff));

    _emit();
  }

  void recordDroppedFrame() {
    _droppedVideoFrames++;
    _emit();
  }

  /// Call once per frame delivered by the capture device, before any engine
  /// pacing. Tracks device fps and how long the frame waited in capture.
  void recordCapturedFrame(DateTime capturedAt) {
    final now = DateTime.now();
    _lastCaptureAgeMs = now.difference(capturedAt).inMicroseconds / 1000.0;
    _recentCaptureTimestamps.add(now);
    final cutoff = now.subtract(const Duration(seconds: 1));
    _recentCaptureTimestamps.removeWhere((t) => t.isBefore(cutoff));
    _emit();
  }

  void recordCaptureQueueDepth(int frames) {
    if (_captureQueueDepth == frames) return;
    _captureQueueDepth = frames;
    _emit();
  }

  void recordCameraOverruns(int total) {
    if (_cameraOverruns == total) return;
    _cameraOverruns = total;
    _emit();
  }

  void _pollSystemStats() {
    final counters = _systemMetrics.sample();
    if (counters != null) {
      _lastCpuPercent = counters.cpuPercent ?? _lastCpuPercent;
      _lastUsedMemoryMb = counters.usedMemoryMb ?? _lastUsedMemoryMb;
      _lastTotalMemoryMb = counters.totalMemoryMb ?? _lastTotalMemoryMb;
    }
    _emit();
  }

  void _emit() {
    final fps = _recentFrameTimestamps.length.toDouble();
    final captureFps = _recentCaptureTimestamps.length.toDouble();
    _samplesController.add(PerformanceSample(
      fps: fps > 0 ? fps : null,
      latencyMs: _lastLatencyMs,
      cpuPercent: _lastCpuPercent,
      usedMemoryMb: _lastUsedMemoryMb,
      totalMemoryMb: _lastTotalMemoryMb,
      droppedVideoFrames: _droppedVideoFrames,
      captureFps: captureFps > 0 ? captureFps : null,
      captureFrameAgeMs: _lastCaptureAgeMs,
      captureQueueDepth: _captureQueueDepth,
      cameraOverruns: _cameraOverruns,
    ));
  }

  /// Stops polling without closing the sample stream, so the same
  /// collector can be started again for the next studio run.
  void stop() {
    _cpuPollTimer?.cancel();
    _cpuPollTimer = null;
  }

  void dispose() {
    _cpuPollTimer?.cancel();
    _samplesController.close();
  }
}
