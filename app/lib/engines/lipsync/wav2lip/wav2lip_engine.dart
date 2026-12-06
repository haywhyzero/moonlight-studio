import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import '../../../domain/interfaces/lip_sync_engine.dart';
import '../../../domain/models/video_frame.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/services/frame_codec.dart';
import '../../../infrastructure/process/worker_manager.dart';
import '../../../infrastructure/ipc/port_allocator.dart';
import '../../../infrastructure/ipc/worker_ipc_client.dart';
import '../../../infrastructure/runtime/runtime_paths.dart';

/// Adapter over the Wav2Lip Python worker — a swappable alternative to
/// MuseTalk, not the "final" lip-sync solution. Same IPC contract as
/// MuseTalkEngine so either can be selected from Settings > AI without
/// touching the pipeline code. REQUIRES python/requirements/wav2lip.txt +
/// weights under models/wav2lip/.
class Wav2LipEngine implements LipSyncEngine {
  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  int _seq = 0;

  @override
  String get id => 'wav2lip';
  @override
  String get name => 'Wav2Lip (inference not wired)';

  @override
  LipSyncCapabilities get capabilities => const LipSyncCapabilities(
        supportsGpu: false,
        supportsCpu: false,
        supportsRealtime: false,
        recommendedFps: 20,
        minimumMemoryMb: 4000,
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    final managedWeights = managedModelDirectory('wav2lip');
    _worker = WorkerManager(
      workerName: 'wav2lip',
      scriptPath: 'python/workers/wav2lip_worker/main.py',
      port: port,
      pythonExecutable: resolveEnginePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'wav2lip',
      ),
      // The setup stages the worker code but not the checkpoint. The model
      // manager installs the official file below the per-user engines folder.
      environment: {
        if (managedWeights != null)
          'MOONLIGHT_WAV2LIP_CHECKPOINT':
              '$managedWeights/checkpoints/wav2lip_gan.pth',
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
  Future<VideoFrame> process(VideoFrame frame, AudioFrame audio) async {
    if (_ipc == null) return frame;
    final seq = _seq++;
    final completer = Completer<VideoFrame>();
    late final StreamSubscription sub;
    sub = _ipc!.messages.listen((msg) {
      if (msg['type'] == 'result' && msg['seq'] == seq) {
        completer.complete(VideoFrame(
          bytes: Uint8List.fromList(base64Decode(msg['payload_b64'] as String)),
          width: frame.width,
          height: frame.height,
          format: VideoPixelFormat.encodedPng,
          timestamp: frame.timestamp,
        ));
        sub.cancel();
      } else if (msg['type'] == 'error') {
        completer.completeError(StateError(msg['message'] as String));
        sub.cancel();
      }
    });
    _ipc!.send({
      'type': 'frame',
      'seq': seq,
      'video_payload_b64': base64Encode(FrameCodec.toPngBytes(frame)),
      'audio_payload_b64': base64Encode(audio.samples.buffer.asUint8List()),
    });
    return completer.future.timeout(const Duration(seconds: 30));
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
