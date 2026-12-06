import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../../core/logging/session_log.dart';
import '../../../domain/interfaces/voice_engine.dart';
import '../../../domain/interfaces/voice_engine_probe.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/voice_engine_status.dart';
import '../../../infrastructure/ipc/port_allocator.dart';
import '../../../infrastructure/ipc/worker_ipc_client.dart';
import '../../../infrastructure/process/worker_manager.dart';
import '../../../infrastructure/runtime/runtime_paths.dart';
import '../../../infrastructure/voice/seedvc_environment_probe.dart';

/// Zero-shot voice conversion through the local Seed-VC realtime worker.
///
/// This is the real integration: it loads the user's reference recording into
/// Seed-VC's own realtime inference path and streams converted audio back. It
/// requires a separate Python environment with the Seed-VC dependencies and
/// checkpoints installed — see `docs/seed-vc-integration.md`. When that
/// environment is missing, the worker reports `degraded`, this engine throws
/// during [initialize], and `StudioSession` keeps the microphone on its raw
/// passthrough path instead of failing video.
///
/// Timing: Seed-VC converts fixed blocks (default 500 ms here because the
/// Studio's default microphone block is 20 ms and longer blocks are more
/// stable on small GPUs). The worker therefore returns converted audio in
/// bursts. [process] keeps a converted-sample buffer and hands the pipeline
/// capture-sized frames at the microphone's cadence. Until the buffer is
/// primed it emits silence, not the raw voice, so an in-progress conversion
/// cannot leak the original speaker mid-utterance.
class SeedVcVoiceEngine implements VoiceEngine, VoiceEngineProbe {
  static const String engineId = 'seed_vc';

  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  StreamSubscription<Map<String, dynamic>>? _messages;

  Float32List _pending = Float32List(0);
  int _pendingRate = 48000;
  int _queuedInputSamples = 0;
  int? _maxQueuedInputSamples;
  int _blockTimeMs = 500;
  int _nextSeq = 0;
  int _dropped = 0;
  bool _online = false;
  String? _degradedReason;
  DateTime? _lastInputAt;
  DateTime? _lastResultAt;

  @override
  String get id => engineId;

  @override
  String get name => 'Seed-VC Realtime (AI voice conversion)';

  @override
  VoiceEngineCapabilities get capabilities => const VoiceEngineCapabilities(
        isRealtime: true,
        requiresReferenceAudio: true,
        recommendedSampleRate: 48000,
        supportsCpu: true,
        supportsGpu: true,
        modelKind: VoiceModelKind.zeroShotReference,
      );

  /// Checks the user's Seed-VC checkout and interpreter without starting the
  /// worker. Reference selection is a separate configuration step.
  @override
  Future<VoiceEngineStatus> checkStatus(EngineConfig config) async {
    final result = await SeedVcEnvironmentProbe().check(
      pythonExecutable: resolveEngineProbePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'seed-vc',
      ),
      repoPath: config.getOr<String>('seedvcRepoPath', ''),
    );
    return result.ready
        ? VoiceEngineStatus.available(result.summary, result.details)
        : VoiceEngineStatus.unavailable(result.summary, result.details);
  }

  /// Why the engine is passing audio through unconverted, if it is.
  String? get degradedReason => _degradedReason;

  bool get isOnline => _online;

  int get droppedFrames => _dropped;

  @override
  Future<void> initialize(EngineConfig config) async {
    final referencePath = config.getOr<String>('referenceAudioPath', '').trim();
    if (referencePath.isEmpty) {
      throw StateError(
        'Seed-VC needs a reference recording. Open Voice Studio and choose a '
        'clean 5–20 second sample of the target voice.',
      );
    }
    final reference = File(referencePath);
    if (!reference.existsSync()) {
      throw StateError(
        'The Seed-VC reference recording could not be found at '
        '"$referencePath". Choose it again in Voice Studio.',
      );
    }

    _blockTimeMs =
        config.getOr<int>('blockTimeMs', 500).clamp(100, 2000).toInt();
    _maxQueuedInputSamples = null;
    _queuedInputSamples = 0;
    _pending = Float32List(0);
    _dropped = 0;

    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    final pythonExecutable = resolveEnginePython(
      config.getOr<String>('pythonExecutable', 'python'),
      'seed-vc',
    );
    final environment = <String, String>{};
    final rawEnvironment = config.get<Map>('environment');
    if (rawEnvironment != null) {
      for (final entry in rawEnvironment.entries) {
        environment[entry.key.toString()] = entry.value.toString();
      }
    }
    final repoPath = config.get<String>('seedvcRepoPath');
    if (repoPath != null && repoPath.isNotEmpty) {
      environment['MOONLIGHT_SEEDVC_REPO'] = repoPath;
    }

    _worker = WorkerManager(
      workerName: 'seedvc',
      scriptPath: 'python/workers/voice_worker/main.py',
      port: port,
      pythonExecutable: pythonExecutable,
      environment: environment,
    );
    await _worker!.start();
    // The worker prints READY once its localhost socket is listening; model
    // loading happens after `init` so a large checkpoint does not look like a
    // hung process.
    await _worker!.waitUntilReady(timeout: const Duration(minutes: 2));

    _ipc = WorkerIpcClient(port: port, authToken: _worker!.authToken);
    await _ipc!.connect(
      timeout: const Duration(minutes: 2),
      shouldAbort: () => _worker!.hasExited,
      failureDetail: () => _worker!.recentLog,
    );

    final ready = Completer<void>();
    _messages = _ipc!.messages.listen((message) {
      _onWorkerMessage(message, ready);
    });

    _ipc!.send({
      'type': 'init',
      'config': {
        'backend': 'seed_vc',
        'referenceAudioPath': referencePath,
        'sampleRate': 48000,
        'diffusionSteps': config.getOr<int>('diffusionSteps', 10),
        'blockTimeMs': _blockTimeMs,
        'crossfadeMs': config.getOr<int>('crossfadeMs', 50),
        'seedvcRepoPath': config.getOr<String>('seedvcRepoPath', ''),
        'checkpointPath': config.getOr<String>('checkpointPath', ''),
        'configPath': config.getOr<String>('configPath', ''),
        'device': config.getOr<String>('device', 'auto'),
        'fp16': config.getOr<bool>('fp16', true),
        'inferenceCfgRate': config.getOr<double>('inferenceCfgRate', 0.7),
        'maxPromptLengthSeconds':
            config.getOr<double>('maxPromptLengthSeconds', 3.0),
        'extraTimeCeSeconds': config.getOr<double>('extraTimeCeSeconds', 2.5),
        'extraTimeSeconds': config.getOr<double>('extraTimeSeconds', 0.5),
        'extraTimeRightSeconds':
            config.getOr<double>('extraTimeRightSeconds', 0.02),
        'silenceThresholdDb': config.getOr<double>('silenceThresholdDb', -50),
      },
    });

    final loadTimeout = Duration(
      milliseconds: config.getOr<int>('modelLoadTimeoutMs', 900000),
    );
    try {
      await ready.future.timeout(loadTimeout);
    } on TimeoutException {
      await dispose();
      throw StateError(
        'Seed-VC did not finish loading within ${loadTimeout.inMinutes} '
        'minutes. Check the worker log for missing checkpoints.',
      );
    } catch (_) {
      await dispose();
      rethrow;
    }
    _online = true;
    _degradedReason = null;
    _lastInputAt = null;
    _lastResultAt = null;
    SessionLog.write('seedvc', 'realtime conversion ready');
  }

  void _onWorkerMessage(Map<String, dynamic> message, Completer<void> ready) {
    switch (message['type']) {
      case 'ready':
        _online = true;
        if (!ready.isCompleted) ready.complete();
      case 'degraded':
        final reason = message['message']?.toString() ??
            'Seed-VC reported a degraded backend.';
        _degrade(reason);
        if (!ready.isCompleted) {
          ready.completeError(StateError(reason));
        }
      case 'audio_result':
        _onAudioResult(message);
      case 'error':
        final reason = message['message']?.toString() ?? 'Seed-VC error.';
        _degrade(reason);
        if (!ready.isCompleted) ready.completeError(StateError(reason));
      case 'pong':
        break;
    }
  }

  void _onAudioResult(Map<String, dynamic> message) {
    _lastResultAt = DateTime.now();
    final consumed = (message['inputSamples'] as num?)?.toInt();
    if (consumed != null && consumed > 0) {
      _queuedInputSamples = math.max(0, _queuedInputSamples - consumed);
    } else {
      // Older worker: assume one block of credit was consumed.
      _queuedInputSamples = math.max(
        0,
        _queuedInputSamples - (_blockTimeMs * _pendingRate ~/ 1000),
      );
    }

    final payload = message['payload'];
    if (payload is! Uint8List || payload.isEmpty) {
      _dropped++;
      return;
    }
    // Copy first: the decoded payload view may start at an unaligned offset,
    // which Float32List.view rejects.
    final bytes = Uint8List.fromList(payload);
    final sampleCount = bytes.lengthInBytes ~/ 4;
    if (sampleCount == 0) {
      _dropped++;
      return;
    }
    final converted = Float32List.view(bytes.buffer, 0, sampleCount);
    _pendingRate = (message['sampleRate'] as num?)?.toInt() ?? _pendingRate;

    final combined = Float32List(_pending.length + converted.length);
    combined.setRange(0, _pending.length, _pending);
    combined.setRange(_pending.length, combined.length, converted);
    // Bound the backlog to two seconds. More than that means the GPU is not
    // keeping up and staying aligned with the live mic matters more.
    final maxPending = _pendingRate * 2;
    if (combined.length > maxPending) {
      _pending = combined.sublist(combined.length - maxPending);
      _dropped += combined.length - maxPending;
    } else {
      _pending = combined;
    }
  }

  void _degrade(String reason) {
    _online = false;
    _degradedReason = reason;
    _pending = Float32List(0);
    _queuedInputSamples = 0;
    SessionLog.write('seedvc', 'degraded: $reason');
  }

  bool _watchdogExpired() {
    if (!_online) return false;
    final now = DateTime.now();
    // Measure from the most recent audio exchanged, not from model load. The
    // first microphone frame can arrive well after the model is ready while
    // camera discovery and startup finish; counting from that point would
    // degrade the engine before it is ever given any audio.
    final reference = _lastResultAt ?? _lastInputAt;
    if (reference == null) return false;
    return now.difference(reference) > const Duration(seconds: 8);
  }

  @override
  Future<AudioFrame> process(AudioFrame input) async {
    final ipc = _ipc;
    if (!_online || ipc == null) return input;

    if (_watchdogExpired()) {
      _degrade(
        'Seed-VC stopped returning audio. Microphone audio is passing '
        'through unprocessed.',
      );
      return input;
    }

    final maxQueued = _maxQueuedInputSamples ??=
        (_blockTimeMs * input.sampleRate ~/ 1000) + input.samples.length * 2;

    if (_queuedInputSamples < maxQueued) {
      final seq = _nextSeq++;
      final bytes = input.samples.buffer.asUint8List(
        input.samples.offsetInBytes,
        input.samples.lengthInBytes,
      );
      try {
        ipc.sendFrame(
          {
            'type': 'audio',
            'seq': seq,
            'sampleRate': input.sampleRate,
            'channels': input.channels,
            'format': 'f32le',
          },
          Uint8List.fromList(bytes),
        );
        _queuedInputSamples += input.samples.length;
        _lastInputAt = DateTime.now();
      } catch (error) {
        _degrade('Could not send audio to Seed-VC: $error');
        return input;
      }
    } else {
      // The conversion queue is full. Dropping this capture block keeps the
      // pipeline live; the worker's block buffer still has contiguous audio.
      _dropped++;
    }

    final rate = _pendingRate;
    final needed = (input.samples.length * rate / input.sampleRate)
        .round()
        .clamp(0, 1 << 20)
        .toInt();
    if (needed > 0 && _pending.length >= needed) {
      final converted = _pending.sublist(0, needed);
      _pending = _pending.sublist(needed);
      return AudioFrame(
        samples: converted,
        sampleRate: rate,
        channels: 1,
        timestamp: input.timestamp,
      );
    }

    // Not primed yet: emit silence instead of the unconverted voice.
    return AudioFrame(
      samples: Float32List(input.samples.length),
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  @override
  Future<void> stop() async {
    _online = false;
    try {
      _ipc?.send({'type': 'shutdown'});
    } catch (_) {}
    await _messages?.cancel();
    _messages = null;
    await _ipc?.close();
    _ipc = null;
    await _worker?.stop();
    _worker = null;
  }

  @override
  Future<void> dispose() async {
    await stop();
    _pending = Float32List(0);
    _queuedInputSamples = 0;
    _maxQueuedInputSamples = null;
  }
}
