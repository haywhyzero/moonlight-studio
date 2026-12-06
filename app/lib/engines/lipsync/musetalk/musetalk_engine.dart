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

/// Adapter over the MuseTalk Python worker. MuseTalk's published real-time
/// benchmark (30fps+) is on an NVIDIA V100 — treat this as a GPU-oriented
/// optional lip-sync stage, not a baseline requirement. See
/// docs/engine-evaluation.md.
///
/// MuseTalk inference is not wired yet; the worker returns an explicit error
/// until its model/runtime implementation is available.
class MuseTalkEngine implements LipSyncEngine {
  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  int _seq = 0;

  @override
  String get id => 'musetalk';
  @override
  String get name => 'MuseTalk (inference not wired)';

  @override
  LipSyncCapabilities get capabilities => const LipSyncCapabilities(
        supportsGpu: false,
        supportsCpu: false,
        supportsRealtime: false,
        recommendedFps: 30,
        minimumMemoryMb: 8000,
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    _worker = WorkerManager(
      workerName: 'musetalk',
      scriptPath: 'python/workers/musetalk_worker/main.py',
      port: port,
      pythonExecutable: resolveEnginePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'musetalk',
      ),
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
