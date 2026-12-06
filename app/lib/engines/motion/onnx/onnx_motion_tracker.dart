import 'dart:async';
import 'dart:typed_data';

import '../../../domain/interfaces/motion_tracker.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/motion_data.dart';
import '../../../domain/models/video_frame.dart';
import '../../../infrastructure/ipc/frame_transport.dart';
import '../../../infrastructure/ipc/port_allocator.dart';
import '../../../infrastructure/ipc/worker_ipc_client.dart';
import '../../../infrastructure/process/worker_environment.dart';
import '../../../infrastructure/process/worker_manager.dart';
import '../../../infrastructure/runtime/runtime_paths.dart';

/// Face-landmark tracking using the bundled InsightFace ONNX models.
/// ONNX Runtime tries DirectML first and retries failed inference on CPU.
class OnnxMotionTracker implements MotionTracker {
  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  int _seq = 0;
  Duration _frameTimeout = const Duration(seconds: 30);
  final Duration _warmUpTimeout = const Duration(minutes: 3);
  FrameTransport _transport = FrameTransport.binary;

  @override
  String get id => 'onnx_face_tracker';

  @override
  String get name => 'ONNX Face Tracker (DirectML / CPU)';

  @override
  Future<void> initialize(EngineConfig config) async {
    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    _frameTimeout = Duration(
      milliseconds: config.getOr<int>('frameTimeoutMs', 30000),
    );
    _transport = frameTransportFromConfig(config);
    final faceTracker = managedFaceTrackerDirectory();
    _worker = WorkerManager(
      workerName: 'onnx_face_tracker',
      scriptPath: 'python/workers/motion_worker/main.py',
      port: port,
      pythonExecutable: resolveEnginePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'face-tracker',
      ),
      environment: {
        ...onnxWorkerEnvironment(config),
        // The worker bundles no weights. When the model manager installed the
        // face-tracker pack (or the larger LivePortrait pack), point at it.
        if (faceTracker != null) 'MOONLIGHT_FACE_TRACKER_WEIGHTS': faceTracker,
      },
    );
    await _worker!.start();
    await _worker!.waitUntilReady();
    _ipc = WorkerIpcClient(port: port, authToken: _worker!.authToken);
    await _ipc!.connect(
      shouldAbort: () => _worker!.hasExited,
      failureDetail: () => _worker!.recentLog,
    );
  }

  @override
  Future<void> warmUp() async {
    final ipc = _ipc;
    if (ipc == null) {
      throw StateError('ONNX motion tracker is not initialized.');
    }
    // A blank frame still runs the detector end-to-end, which is where the
    // DirectML -> CPU fallback cost is paid on this hardware. Detection does
    // not need a face to exercise the model.
    final frame = VideoFrame(
      bytes: Uint8List(640 * 360 * 4),
      width: 640,
      height: 360,
      format: VideoPixelFormat.bgra8888,
      timestamp: DateTime.now(),
    );
    try {
      await _track(frame, _warmUpTimeout);
    } catch (_) {
      // One retry: the first call may have hit a transient provider failure
      // while rebuilding the CPU session.
      await _track(frame, _warmUpTimeout);
    }
  }

  @override
  Future<MotionData> process(VideoFrame frame) => _track(frame, _frameTimeout);

  Future<MotionData> _track(VideoFrame frame, Duration timeout) async {
    final ipc = _ipc;
    if (ipc == null) {
      throw StateError('ONNX motion tracker is not initialized.');
    }

    final seq = _seq++;
    final completer = Completer<MotionData>();
    late final StreamSubscription<Map<String, dynamic>> subscription;
    subscription = ipc.messages.listen((message) {
      if (message['seq'] != seq) return;
      if (message['type'] == 'motion_result') {
        try {
          final rawLandmarks = message['landmarks'] as List<dynamic>;
          final landmarks = rawLandmarks.map((value) {
            if (value is! num) {
              throw const FormatException('Face landmarks must be numeric.');
            }
            return value.toDouble();
          }).toList(growable: false);
          final confidence = message['confidence'];
          if (confidence is! num) {
            throw const FormatException('Face confidence must be numeric.');
          }
          if (landmarks.isNotEmpty && landmarks.length != 212) {
            throw FormatException(
              'Expected 106 face landmark pairs, got ${landmarks.length ~/ 2}.',
            );
          }
          completer.complete(MotionData(
            face: FaceMotion(
              landmarks2d: landmarks,
              confidence: confidence.toDouble(),
            ),
            timestamp: frame.timestamp,
          ));
        } catch (error, stackTrace) {
          completer.completeError(error, stackTrace);
        }
        subscription.cancel();
      } else if (message['type'] == 'error') {
        completer.completeError(StateError(message['message'] as String));
        subscription.cancel();
      }
    }, onError: (Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
      subscription.cancel();
    });

    sendWorkerFrame(
      ipc,
      header: {'type': 'frame', 'seq': seq},
      frame: frame,
      transport: _transport,
    );

    return completer.future.timeout(timeout).whenComplete(
          subscription.cancel,
        );
  }

  @override
  Future<void> dispose() async {
    await _ipc?.close();
    _ipc = null;
    await _worker?.stop();
    _worker = null;
  }
}
