import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/core/performance/metrics_collector.dart';

void main() {
  test('reports accumulated dropped video frames', () async {
    final metrics = MetricsCollector();
    final sampleFuture = metrics.samples.firstWhere(
      (sample) => sample.droppedVideoFrames == 2,
    );

    metrics.recordDroppedFrame();
    metrics.recordDroppedFrame();

    final sample = await sampleFuture;
    expect(sample.droppedVideoFrames, 2);
    metrics.dispose();
  });

  test('reports capture fps, frame age, queue depth and overruns', () async {
    final metrics = MetricsCollector();
    final sampleFuture = metrics.samples.firstWhere(
      (sample) => sample.captureQueueDepth == 3 && sample.cameraOverruns == 2,
    );

    metrics.recordCapturedFrame(
      DateTime.now().subtract(const Duration(milliseconds: 50)),
    );
    metrics.recordCaptureQueueDepth(3);
    metrics.recordCameraOverruns(2);

    final sample = await sampleFuture;
    expect(sample.captureFps, isNotNull);
    expect(sample.captureFrameAgeMs, greaterThanOrEqualTo(40));
    expect(sample.captureQueueDepth, 3);
    expect(sample.cameraOverruns, 2);
    metrics.dispose();
  });
}
