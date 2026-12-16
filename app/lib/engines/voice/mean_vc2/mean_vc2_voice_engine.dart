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
import '../../../infrastructure/voice/meanvc2_environment_probe.dart';

/// Zero-shot voice conversion through the user's local MeanVC2 checkout on CPU.
///
/// MeanVC2 is not bundled. The user installs the checkout and downloads its
/// checkpoints; this engine starts
/// `python/workers/meanvc2_worker/main.py`, which imports the checkout's
/// `runtime/run_rt.py` and drives `VCRunner` on CPU. A missing checkout,
/// interpreter, or model file makes the worker report `degraded`, and
/// [StudioSession] keeps the microphone on raw passthrough.
///
/// Timing: the worker feeds MeanVC2 its native 160 ms (2560-sample at 16 kHz)
/// block. Converted audio arrives in bursts at 48 kHz; [process] keeps a
/// converted-sample buffer and hands the pipeline capture-sized frames. Until
/// the buffer is primed it emits silence, never the unconverted voice.
class MeanVc2VoiceEngine implements VoiceEngine, VoiceEngineProbe {
  MeanVc2VoiceEngine({Directory? enginesRoot}) : _enginesRoot = enginesRoot;

  /// Overrides the managed engines folder in tests; production uses
  /// [defaultEnginesRoot].
  final Directory? _enginesRoot;

  static const String engineId = 'meanvc2';

  WorkerManager? _worker;
  WorkerIpcClient? _ipc;
  StreamSubscription<Map<String, dynamic>>? _messages;

  Float32List _pending = Float32List(0);
  int _pendingRate = 48000;
  int _queuedInputSamples = 0;
  int? _maxQueuedInputSamples;
  int _nextSeq = 0;
  int _dropped = 0;
  bool _online = false;
  String? _degradedReason;
  DateTime? _lastInputAt;
  DateTime? _lastResultAt;
  String _model = '120ms';

  @override
  String get id => engineId;

  @override
  String get name => 'MeanVC2 (local, CPU, zero-shot)';

  @override
  VoiceEngineCapabilities get capabilities => const VoiceEngineCapabilities(
        isRealtime: true,
        requiresReferenceAudio: true,
        recommendedSampleRate: 48000,
        supportsCpu: true,
        supportsGpu: false,
        modelKind: VoiceModelKind.zeroShotReference,
      );

  /// Why the engine is passing audio through unconverted, if it is.
  String? get degradedReason => _degradedReason;

  bool get isOnline => _online;

  int get droppedFrames => _dropped;

  /// The checkout to run: the path set in Voice Studio, or the folder the
  /// Models tab installs the MeanVC2 pack into. The catalog binds
  /// `voice.meanvc2RepoPath` on install, so the fallback only matters when
  /// that binding was cleared or the pack predates it.
  String _resolveRepoPath(EngineConfig config) {
    final configured = config.getOr<String>('meanvc2RepoPath', '').trim();
    if (configured.isNotEmpty) return configured;
    return managedModelDirectory('meanvc2', enginesRoot: _enginesRoot) ?? '';
  }

  /// Checks the checkout, interpreter, and model files without starting the
  /// worker. Reference selection is a separate configuration step.
  @override
  Future<VoiceEngineStatus> checkStatus(EngineConfig config) async {
    final result = await MeanVc2EnvironmentProbe().check(
      pythonExecutable: resolveEngineProbePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'meanvc2',
      ),
      repoPath: _resolveRepoPath(config),
      model: config.getOr<String>('model', '120ms'),
    );
    return result.ready
        ? VoiceEngineStatus.available(result.summary, result.details)
        : VoiceEngineStatus.unavailable(result.summary, result.details);
  }

  @override
  Future<void> initialize(EngineConfig config) async {
    final referencePath = config.getOr<String>('referenceAudioPath', '').trim();
    if (referencePath.isEmpty) {
      throw StateError(
        'MeanVC2 needs a reference recording. Open Voice Studio and choose a '
        'clean 5–20 second sample of the target voice.',
      );
    }
    final reference = File(referencePath);
    if (!reference.existsSync()) {
      throw StateError(
        'The MeanVC2 reference recording could not be found at '
        '"$referencePath". Choose it again in Voice Studio.',
      );
    }

    final repoPath = _resolveRepoPath(config);
    if (repoPath.isEmpty) {
      throw StateError(
        'MeanVC2 is not installed. Install the MeanVC2 pack from the Models '
        'tab, or set the folder that contains runtime/run_rt.py in Voice Studio.',
      );
    }
    if (!Directory(repoPath).existsSync()) {
      throw StateError(
        'The MeanVC2 checkout was not found at "$repoPath". Set the folder '
        'that contains runtime/run_rt.py.',
      );
    }

    _model = config.getOr<String>('model', '120ms').trim().toLowerCase();
    if (_model != '40ms' && _model != '120ms') {
      throw StateError(
        'Unsupported MeanVC2 model "$_model". Choose 40ms or 120ms.',
      );
    }

    _queuedInputSamples = 0;
    _pending = Float32List(0);
    _dropped = 0;
    _pendingRate = 48000;

    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    final pythonExecutable = resolveEnginePython(
      config.getOr<String>('pythonExecutable', 'python'),
      'meanvc2',
    );
    // Torch thread budget. MeanVC2's upstream VCRunner forces
    // torch.set_num_threads(1), pinning the whole cold load and every
    // realtime block to one core -- that is the multi-minute (and on a
    // cold machine, seemingly hung) load. The worker re-applies this
    // after upstream init. Capped at 4: more threads buy little on the
    // small realtime blocks and would starve the UI isolate / capture
    // pipeline of cores.
    final torchThreads = config.getOr<int>('torchThreads', 0);
    final threadBudget = torchThreads > 0 ? torchThreads : 4;
    final environment = <String, String>{
      'MOONLIGHT_MEANVC2_REPO': repoPath,
      'MOONLIGHT_TORCH_THREADS': '$threadBudget',
      'OMP_NUM_THREADS': '$threadBudget',
      'MKL_NUM_THREADS': '$threadBudget',
    };
    final rawEnvironment = config.get<Map>('environment');
    if (rawEnvironment != null) {
      for (final entry in rawEnvironment.entries) {
        environment[entry.key.toString()] = entry.value.toString();
      }
    }

    _worker = WorkerManager(
      workerName: 'meanvc2',
      scriptPath: 'python/workers/meanvc2_worker/main.py',
      port: port,
      pythonExecutable: pythonExecutable,
      environment: environment,
      searchDirectory: Directory(repoPath),
    );
    await _worker!.start();
    // The worker prints READY once its localhost socket is listening; the
    // multi-GB model load happens after `init`.
    // Cold first-run (torch import, JIT archive extraction, antivirus
    // scan of fresh .pt files) can exceed two minutes on a machine with
    // no cache; the model-load timeout below is the real budget.
    await _worker!.waitUntilReady(timeout: const Duration(minutes: 5));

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
        'backend': 'meanvc2',
        'referenceAudioPath': referencePath,
        'sampleRate': 48000,
        'model': _model,
        'meanvc2RepoPath': repoPath,
        'device': 'cpu',
      },
    });

    // Cold first load on a machine with no torch/JIT cache is far
    // slower than a warm one: JIT archive extraction, speaker-
    // embedding compute and AV scans of multi-GB checkpoints. 30
    // minutes matches the deferred-start contract -- the studio is
    // already live on passthrough, so a long load only delays
    // conversion, it must not error the engine out.
    final loadTimeout = Duration(
      milliseconds: config.getOr<int>('modelLoadTimeoutMs', 1800000),
    );
    // Heartbeat while waiting so a slow cold load is visible instead
    // of looking like a frozen app.
    final loadWatch = Stopwatch()..start();
    final loadBeat = Timer.periodic(const Duration(seconds: 30), (_) {
      SessionLog.write(
        'meanvc2',
        'still loading model (${loadWatch.elapsed.inSeconds}s)',
      );
    });
    try {
      await ready.future.timeout(loadTimeout);
      loadBeat.cancel();
    } on TimeoutException {
      loadBeat.cancel();
      await dispose();
      throw StateError(
        'MeanVC2 did not finish loading within ${loadTimeout.inMinutes} '
        'minutes. Check the worker log for missing checkpoints.',
      );
    } catch (_) {
      loadBeat.cancel();
      await dispose();
      rethrow;
    }
    _online = true;
    _degradedReason = null;
    _lastInputAt = null;
    _lastResultAt = null;
    SessionLog.write('meanvc2', 'CPU conversion ready ($_model)');
  }

  void _onWorkerMessage(Map<String, dynamic> message, Completer<void> ready) {
    switch (message['type']) {
      case 'ready':
        _online = true;
        if (!ready.isCompleted) ready.complete();
      case 'degraded':
        final reason = message['message']?.toString() ??
            'MeanVC2 reported a degraded backend.';
        _degrade(reason);
        if (!ready.isCompleted) {
          ready.completeError(StateError(reason));
        }
      case 'audio_result':
        _onAudioResult(message);
      case 'error':
        final reason = message['message']?.toString() ?? 'MeanVC2 error.';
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
    }

    final payload = message['payload'];
    if (payload is! Uint8List || payload.isEmpty) {
      // A priming block: the worker consumed input but had no audio yet. The
      // credit above is the important part; do not count this as dropped.
      return;
    }
    // Copy first: the decoded payload view may start at an unaligned offset,
    // which Float32List.view rejects.
    final bytes = Uint8List.fromList(payload);
    final sampleCount = bytes.lengthInBytes ~/ 4;
    if (sampleCount == 0) return;

    final converted = Float32List.view(bytes.buffer, 0, sampleCount);
    _pendingRate = (message['sampleRate'] as num?)?.toInt() ?? _pendingRate;

    final combined = Float32List(_pending.length + converted.length);
    combined.setRange(0, _pending.length, _pending);
    combined.setRange(_pending.length, combined.length, converted);
    // Bound the backlog to two seconds. More than that means the CPU cannot
    // keep up and staying aligned with the live mic matters more.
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
    SessionLog.write('meanvc2', 'degraded: $reason');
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
    final silentFor = now.difference(reference);
    // Cold first result: the worker needs priming blocks, and on a
    // machine still extracting JIT archives / scanning checkpoints
    // the first real block can take far longer than steady-state.
    // Give the first result a generous grace period; after any
    // result has arrived the 10s steady-state watchdog applies.
    final limit = _lastResultAt == null
        ? const Duration(seconds: 90)
        : const Duration(seconds: 10);
    return silentFor > limit;
  }

  @override
  Future<AudioFrame> process(AudioFrame input) async {
    final ipc = _ipc;
    if (!_online || ipc == null) return input;

    if (_watchdogExpired()) {
      _degrade(
        'MeanVC2 stopped returning audio. Microphone audio is passing '
        'through unprocessed.',
      );
      return input;
    }

    // The worker needs two 160 ms blocks before its first output. Allow one
    // second of input credit so priming does not immediately trip the cap;
    // beyond that, staying live matters more than exact continuity.
    final maxQueued = _maxQueuedInputSamples ??= input.sampleRate;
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
        _degrade('Could not send audio to MeanVC2: $error');
        return input;
      }
    } else {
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
