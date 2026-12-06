import 'dart:async';
import '../../../core/logging/session_log.dart';
import '../../../domain/interfaces/avatar_engine.dart';
import '../../../domain/models/video_frame.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/motion_data.dart';
import '../../../domain/models/avatar.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../infrastructure/process/worker_manager.dart';
import '../../../infrastructure/process/worker_environment.dart';
import '../../../infrastructure/ipc/frame_transport.dart';
import '../../../infrastructure/ipc/port_allocator.dart';
import '../../../infrastructure/ipc/worker_ipc_client.dart';
import '../../../infrastructure/runtime/runtime_paths.dart';

/// Adapter over the LivePortrait Python worker (python/workers/liveportrait_worker).
///
/// Animates the uploaded portrait with the motion of the camera face and
/// composites the generated face onto the live camera frame, so the real
/// background is visible. The preprocessing detector and avatar models use
/// ONNX Runtime DirectML/CPU. Initialization and frame inference can be very
/// slow on low-end devices.
class LivePortraitEngine implements AvatarEngine {
  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  int _seq = 0;
  FrameTransport _transport = FrameTransport.binary;

  @override
  String get id => 'liveportrait';
  @override
  String get name => 'LivePortrait Portrait Animation (Experimental)';

  @override
  AvatarEngineCapabilities get capabilities => const AvatarEngineCapabilities(
        supportsGpu: true,
        supportsCpu: true,
        supportsMotionTransfer: true,
        supportsAudioDrivenLipSync: false,
        supportsRealtime: false,
        motionInput: MotionInput.none,
        recommendedWidth: 512,
        recommendedHeight: 512,
        // Experimental: measured below 0.05 fps on the Tier C dev laptop.
        // 2 fps is the default cap for hardware where it is usable.
        recommendedFps: 2,
        minimumMemoryMb: 6000,
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    _transport = frameTransportFromConfig(config);
    final managedWeights = managedModelDirectory('liveportrait');
    _worker = WorkerManager(
      workerName: 'liveportrait',
      scriptPath: 'python/workers/liveportrait_worker/main.py',
      port: port,
      pythonExecutable: resolveEnginePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'liveportrait',
      ),
      environment: {
        ...onnxWorkerEnvironment(config),
        // The setup ships the worker code but not the 2.6 GB checkpoints. The
        // model manager installs them below the per-user engines folder and
        // this override points the worker at that copy.
        if (managedWeights != null)
          'MOONLIGHT_LIVEPORTRAIT_WEIGHTS': managedWeights,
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
  Future<AvatarPreparationResult> prepareAvatar(AvatarSource source) async {
    if (_ipc == null) {
      return AvatarPreparationResult(
        success: false,
        engineId: id,
        errorMessage:
            'LivePortrait worker not initialized. Call initialize() first.',
      );
    }
    final completer = Completer<AvatarPreparationResult>();
    late final StreamSubscription sub;
    sub = _ipc!.messages.listen((msg) {
      if (msg['type'] == 'prepare_result') {
        completer.complete(AvatarPreparationResult(
          success: msg['success'] as bool,
          engineId: id,
          cacheData: (msg['cacheData'] as Map?)?.cast<String, dynamic>() ?? {},
          errorMessage: msg['error'] as String?,
        ));
        sub.cancel();
      }
    });
    _ipc!.send({'type': 'prepare', 'imagePath': source.imagePath});
    return completer.future.timeout(
      const Duration(minutes: 15),
      onTimeout: () => AvatarPreparationResult(
        success: false,
        engineId: id,
        errorMessage: 'LivePortrait preparation timed out.',
      ),
    );
  }

  @override
  Future<void> start() async {}

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async {
    if (_ipc == null) {
      throw StateError('LivePortraitEngine.process called before initialize()');
    }
    final seq = _seq++;
    final completer = Completer<VideoFrame>();
    late final StreamSubscription sub;
    sub = _ipc!.messages.listen((msg) {
      if (msg['type'] == 'result' && msg['seq'] == seq) {
        try {
          completer.complete(decodeWorkerFrame(msg, sourceFrame));
        } catch (error, stackTrace) {
          completer.completeError(error, stackTrace);
        }
        sub.cancel();
      } else if (msg['type'] == 'error') {
        completer.completeError(StateError(msg['message'] as String));
        sub.cancel();
      }
    });
    sendWorkerFrame(
      _ipc!,
      header: {
        'type': 'frame',
        'seq': seq,
        'motion': {
          'yaw': motion.head?.yaw ?? 0,
          'pitch': motion.head?.pitch ?? 0,
          'roll': motion.head?.roll ?? 0,
        },
      },
      frame: sourceFrame,
      transport: _transport,
    );
    final stopwatch = Stopwatch()..start();
    try {
      final result = await completer.future.timeout(const Duration(minutes: 5));
      SessionLog.write(
        'liveportrait',
        'frame $seq ok in '
            '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2)}s',
      );
      return result;
    } catch (error) {
      SessionLog.write(
        'liveportrait',
        'frame $seq failed after '
            '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2)}s: $error',
      );
      rethrow;
    } finally {
      sub.cancel();
    }
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    await _ipc?.close();
    _ipc = null;
    await _worker?.stop();
  }
}
