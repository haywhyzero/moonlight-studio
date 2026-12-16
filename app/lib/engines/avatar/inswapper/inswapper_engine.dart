import 'dart:async';
import 'dart:io';

import '../../../core/logging/session_log.dart';
import '../../../domain/interfaces/avatar_engine.dart';
import '../../../domain/models/avatar.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/motion_data.dart';
import '../../../domain/models/video_frame.dart';
import '../../../infrastructure/ipc/frame_transport.dart';
import '../../../infrastructure/ipc/port_allocator.dart';
import '../../../infrastructure/ipc/worker_ipc_client.dart';
import '../../../infrastructure/process/worker_environment.dart';
import '../../../infrastructure/process/worker_manager.dart';
import '../../../infrastructure/runtime/runtime_paths.dart';

class InSwapperEngine implements AvatarEngine {
  /// Fallback used only to build the "not found" error message when nothing
  /// is installed. Points at the per-user engines folder the Models screen
  /// downloads into, not the old `models/faceswap` path under the install dir.
  static String get _defaultSwapperPath => _joinPath(
        _joinPath(defaultEnginesRoot().path, 'inswapper'),
        'inswapper_128.onnx',
      );
  static String get _defaultRecognitionPath => _joinPath(
        _joinPath(defaultEnginesRoot().path, 'inswapper'),
        'recognition_model.onnx',
      );

  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  int _seq = 0;
  bool _identityPrepared = false;
  FrameTransport _transport = FrameTransport.binary;

  /// A single CPU-fallback frame measured ~57s on the Tier C laptop, so the
  /// old 60s cap turned a working (if slow) frame into a false failure.
  static const Duration _frameTimeout = Duration(minutes: 3);

  @override
  String get id => 'inswapper_onnx';

  @override
  String get name => 'ONNX Face Swap (local weights required)';

  @override
  AvatarEngineCapabilities get capabilities => const AvatarEngineCapabilities(
        supportsGpu: true,
        supportsCpu: true,
        supportsMotionTransfer: false,
        supportsIdentitySwap: true,
        supportsAudioDrivenLipSync: false,
        supportsRealtime: false,
        motionInput: MotionInput.none,
        recommendedWidth: 512,
        recommendedHeight: 512,
        // Cap, not a promise: measured 13.68 s/frame on the Tier C dev
        // laptop, so the engine itself is the bottleneck. The cap keeps a
        // faster Tier A machine from queueing more frames than useful.
        recommendedFps: 15,
        minimumMemoryMb: 3000,
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    final managed = managedModelDirectory('inswapper');
    final configSwapper = config.get<String>('swapperModelPath')?.trim() ?? '';
    final configRecognition =
        config.get<String>('recognitionModelPath')?.trim() ?? '';
    final swapperPath = _resolveModelPath(_chooseModelPath(
      configured: configSwapper,
      managed: managed,
      fileName: 'inswapper_128.onnx',
      fallback: _defaultSwapperPath,
    ));
    final recognitionPath = _resolveModelPath(_chooseModelPath(
      configured: configRecognition,
      managed: managed,
      fileName: 'recognition_model.onnx',
      fallback: _defaultRecognitionPath,
    ));
    if (!File(swapperPath).existsSync() ||
        !File(recognitionPath).existsSync()) {
      throw StateError(
        'No compatible face-swap ONNX model and recognition weights found. '
        'Expected a swapper at '
        '"$swapperPath" and a face-recognition model at "$recognitionPath". '
        'Install the InSwapper model from the Models screen, or select the '
        'weights in Effects.',
      );
    }

    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    _transport = frameTransportFromConfig(config);
    _worker = WorkerManager(
      workerName: 'inswapper',
      scriptPath: 'python/workers/faceswap_worker/main.py',
      port: port,
      pythonExecutable: resolveEnginePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'inswapper',
      ),
      processArguments: [
        '--swapper-model',
        swapperPath,
        '--recognition-model',
        recognitionPath,
      ],
      environment: onnxWorkerEnvironment(config),
    );
    await _worker!.start();
    await _worker!.waitUntilReady();
    _ipc = WorkerIpcClient(port: port, authToken: _worker!.authToken);
    await _ipc!.connect(
      shouldAbort: () => _worker!.hasExited,
      failureDetail: () => _worker!.recentLog,
    );
  }

  static String _joinPath(String root, String child) =>
      root.endsWith(Platform.pathSeparator)
          ? '$root$child'
          : '$root${Platform.pathSeparator}$child';

  /// Picks the model file to load.
  ///
  /// An explicit, existing path wins. Otherwise the model manager's per-user
  /// install (`%LOCALAPPDATA%\Moonlight Studio\engines\inswapper`) is used,
  /// which is where the Models screen downloads the weights. The old
  /// `models/faceswap/...` default resolved against the install directory and
  /// never matched the download location, so a downloaded model still failed
  /// with "no compatible face-swap model found".
  static String _chooseModelPath({
    required String configured,
    required String? managed,
    required String fileName,
    required String fallback,
  }) {
    if (configured.isNotEmpty &&
        File(_resolveModelPath(configured)).existsSync()) {
      return configured;
    }
    if (managed != null) return _joinPath(managed, fileName);
    return configured.isNotEmpty ? configured : fallback;
  }

  static String _resolveModelPath(String path) {
    final file = File(path);
    if (file.isAbsolute) return file.path;
    var directory = Directory.current.absolute;
    for (var level = 0; level < 8; level++) {
      final candidate = File(
        '${directory.path}${Platform.pathSeparator}$path',
      );
      if (candidate.existsSync()) return candidate.absolute.path;
      if (candidate.parent.existsSync()) return candidate.absolute.path;
      final parent = directory.parent;
      if (parent.path == directory.path) break;
      directory = parent;
    }
    return file.absolute.path;
  }

  @override
  Future<AvatarPreparationResult> prepareAvatar(AvatarSource source) async {
    final ipc = _ipc;
    if (ipc == null) {
      return AvatarPreparationResult(
        success: false,
        engineId: id,
        errorMessage: 'Face-swap worker is not initialized.',
      );
    }

    final completer = Completer<AvatarPreparationResult>();
    late final StreamSubscription<Map<String, dynamic>> subscription;
    subscription = ipc.messages.listen((message) {
      if (message['type'] != 'prepare_result') return;
      if (completer.isCompleted) return;
      _identityPrepared = message['success'] == true;
      completer.complete(AvatarPreparationResult(
        success: _identityPrepared,
        engineId: id,
        errorMessage: message['error'] as String?,
      ));
    });
    ipc.send({'type': 'prepare', 'imagePath': source.imagePath});
    return completer.future
        .timeout(const Duration(minutes: 2))
        .whenComplete(subscription.cancel);
  }

  @override
  Future<void> start() async {
    if (!_identityPrepared) {
      throw StateError(
        'Choose an identity image containing a clear face before starting '
        'the face-swap engine.',
      );
    }
  }

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async {
    final ipc = _ipc;
    if (ipc == null || !_identityPrepared) {
      throw StateError('Face-swap engine is not prepared.');
    }
    final sequence = _seq++;
    final completer = Completer<VideoFrame>();
    late final StreamSubscription<Map<String, dynamic>> subscription;
    subscription = ipc.messages.listen((message) {
      if (message['seq'] != sequence || completer.isCompleted) return;
      if (message['type'] == 'result') {
        try {
          completer.complete(decodeWorkerFrame(message, sourceFrame));
        } catch (error, stackTrace) {
          completer.completeError(error, stackTrace);
        }
      } else if (message['type'] == 'error') {
        completer.completeError(StateError(message['message'] as String));
      }
    });
    sendWorkerFrame(
      ipc,
      header: {'type': 'frame', 'seq': sequence},
      frame: sourceFrame,
      transport: _transport,
    );
    final stopwatch = Stopwatch()..start();
    try {
      final result = await completer.future.timeout(
        _frameTimeout,
        onTimeout: () => throw TimeoutException(
          'Face-swap worker did not return frame $sequence within '
          '${_frameTimeout.inSeconds}s. CPU fallback measured ~57s per frame '
          'on the Tier C laptop; check the diagnostics log for the worker '
          'error before retrying.',
          _frameTimeout,
        ),
      );
      SessionLog.write(
        'inswapper',
        'frame $sequence ok in '
            '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2)}s',
      );
      return result;
    } on TimeoutException {
      SessionLog.write(
        'inswapper',
        'frame $sequence TIMEOUT after '
            '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2)}s',
      );
      rethrow;
    } catch (error) {
      SessionLog.write(
        'inswapper',
        'frame $sequence failed after '
            '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2)}s: $error',
      );
      rethrow;
    } finally {
      subscription.cancel();
    }
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    await _ipc?.close();
    _ipc = null;
    await _worker?.stop();
    _worker = null;
    _identityPrepared = false;
  }
}
