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
import '../../../infrastructure/voice/beatrice_environment_probe.dart';

/// Voice conversion through the official Beatrice 2 VST3, hosted locally.
///
/// Beatrice is not bundled. The user installs the official VST3 and a model
/// pack, then this engine starts `python/workers/beatrice_worker/main.py`,
/// which loads the VST through `pedalboard` and feeds it the microphone.
/// A missing VST, pack, or interpreter makes the worker report `degraded`,
/// and [StudioSession] keeps the microphone on raw passthrough.
///
/// The engine uses a prepared model pack (no reference recording). Converted
/// audio arrives in bursts at 48 kHz; [process] keeps a converted-sample
/// buffer and hands the pipeline capture-sized frames. Until the buffer is
/// primed it emits silence, never the unconverted voice.
class BeatriceVoiceEngine implements VoiceEngine, VoiceEngineProbe {
  BeatriceVoiceEngine({Directory? enginesRoot}) : _enginesRoot = enginesRoot;

  /// Overrides the managed engines folder in tests; production uses
  /// [defaultEnginesRoot].
  final Directory? _enginesRoot;

  static const String engineId = 'beatrice';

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
  int _voiceIndex = 0;
  List<Map<String, dynamic>> _voices = const [];

  /// Invoked once per session with the measured source pitch, in the model
  /// pack's pitch units. Wired to app settings in studio_providers so the
  /// Voice Studio field reflects the measurement.
  static void Function(double sourcePitch)? onSourcePitchMeasured;

  // Auto-calibration of "Your average pitch" from the live mic, so the
  // pitch shift needs no manual entry.
  bool _calibrated = false;
  DateTime? _calibStartedAt;
  final Float32List _calibWindow = Float32List(4096);
  int _calibFill = 0;
  final List<double> _calibF0 = <double>[];

  @override
  String get id => engineId;

  @override
  String get name => 'Beatrice 2 (official VST3, local)';

  @override
  VoiceEngineCapabilities get capabilities => const VoiceEngineCapabilities(
        isRealtime: true,
        requiresReferenceAudio: false,
        recommendedSampleRate: 48000,
        supportsCpu: true,
        supportsGpu: false,
        modelKind: VoiceModelKind.preparedModel,
      );

  /// Why the engine is passing audio through unconverted, if it is.
  String? get degradedReason => _degradedReason;

  bool get isOnline => _online;

  int get droppedFrames => _dropped;

  /// The VST3 to host: the path set in Voice Studio, or the folder the Models
  /// tab installs the Beatrice VST3 bundle into. The catalog binds
  /// `voice.beatriceVstPath` on install, so the fallback only matters when that
  /// binding was cleared or the bundle predates it.
  String _resolveVstPath(EngineConfig config) {
    final configured = config.getOr<String>('vstPath', '').trim();
    if (configured.isNotEmpty) return configured;
    return managedModelDirectory('beatrice-vst3', enginesRoot: _enginesRoot) ??
        '';
  }

  /// The model pack to load: the path set in Voice Studio, the official pack
  /// the Models tab installs, or the default pack that ships inside the VST3
  /// bundle. One pack is loaded at a time; `voiceIndex` picks the voice in it.
  String _resolveModelPath(EngineConfig config) {
    final configured = config.getOr<String>('modelPath', '').trim();
    if (configured.isNotEmpty) return configured;
    return managedModelDirectory(
          'beatrice-model-pack',
          enginesRoot: _enginesRoot,
        ) ??
        managedModelDirectory('beatrice-vst3', enginesRoot: _enginesRoot) ??
        '';
  }

  /// Voices reported by the worker's model pack, once it has loaded.
  List<Map<String, dynamic>> get voices => _voices;

  /// Checks the VST, model pack, and interpreter without starting the worker.
  @override
  Future<VoiceEngineStatus> checkStatus(EngineConfig config) async {
    final result = await BeatriceEnvironmentProbe().check(
      pythonExecutable: resolveEngineProbePython(
        config.getOr<String>('pythonExecutable', 'python'),
        'beatrice-vst3',
      ),
      vstPath: _resolveVstPath(config),
      modelPath: _resolveModelPath(config),
    );
    return result.ready
        ? VoiceEngineStatus.available(result.summary, result.details)
        : VoiceEngineStatus.unavailable(result.summary, result.details);
  }

  @override
  Future<void> initialize(EngineConfig config) async {
    final vstPath = _resolveVstPath(config);
    if (vstPath.isEmpty) {
      throw StateError(
        'Beatrice is not installed. Install the Beatrice 2 VST3 pack from the '
        'Models tab, or set the bundle in Voice Studio. The engine does not '
        'bundle Beatrice.',
      );
    }
    if (FileSystemEntity.typeSync(vstPath) == FileSystemEntityType.notFound) {
      throw StateError(
        'The Beatrice VST3 was not found at "$vstPath". Choose it again in '
        'Voice Studio.',
      );
    }

    final modelPath = _resolveModelPath(config);
    if (modelPath.isEmpty) {
      throw StateError(
        'Beatrice needs a model pack. Install the Beatrice 2 model pack from the '
        'Models tab, or set the .toml file in Voice Studio.',
      );
    }
    if (FileSystemEntity.typeSync(modelPath) == FileSystemEntityType.notFound) {
      throw StateError(
        'The Beatrice model pack was not found at "$modelPath". Choose it '
        'again in Voice Studio.',
      );
    }

    _voiceIndex = (config.get<num>('voiceIndex') ?? 0).toInt();
    _calibrated = false;
    _calibStartedAt = null;
    _calibFill = 0;
    _calibF0.clear();
    _queuedInputSamples = 0;
    _pending = Float32List(0);
    _dropped = 0;
    _pendingRate = 48000;
    _voices = const [];

    final port = config.get<int>('port') ?? await allocateLoopbackPort();
    final pythonExecutable = resolveEnginePython(
      config.getOr<String>('pythonExecutable', 'python'),
      'beatrice-vst3',
    );
    final environment = <String, String>{
      'MOONLIGHT_BEATRICE_VST': vstPath,
      'MOONLIGHT_BEATRICE_MODEL': modelPath,
    };
    final rawEnvironment = config.get<Map>('environment');
    if (rawEnvironment != null) {
      for (final entry in rawEnvironment.entries) {
        environment[entry.key.toString()] = entry.value.toString();
      }
    }

    _worker = WorkerManager(
      workerName: 'beatrice',
      scriptPath: 'python/workers/beatrice_worker/main.py',
      port: port,
      pythonExecutable: pythonExecutable,
      environment: environment,
    );
    await _worker!.start();
    // The worker prints READY once its localhost socket is listening; the VST
    // scan and model load happen after `init`.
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
        'backend': 'beatrice',
        'vstPath': vstPath,
        'modelPath': modelPath,
        'sampleRate': 48000,
        'blockSize': 480,
        'voiceIndex': _voiceIndex,
        'averageSourcePitch':
            (config.get<num>('averageSourcePitch') ?? 52.0).toDouble(),
        'formantShift': (config.get<num>('formantShift') ?? 0.0).toDouble(),
        'pitchOffset': (config.get<num>('pitchOffset') ?? 0.0).toDouble(),
        'outputGainDb': (config.get<num>('outputGainDb') ?? 0.0).toDouble(),
        'verifyOutput': true,
      },
    });

    final loadTimeout = Duration(
      milliseconds: config.getOr<int>('modelLoadTimeoutMs', 180000),
    );
    try {
      await ready.future.timeout(loadTimeout);
    } on TimeoutException {
      await dispose();
      throw StateError(
        'Beatrice did not finish loading within ${loadTimeout.inMinutes} '
        'minutes. Check the worker log for VST or model-pack errors.',
      );
    } catch (_) {
      await dispose();
      rethrow;
    }
    _online = true;
    _degradedReason = null;
    _lastInputAt = null;
    _lastResultAt = null;
    SessionLog.write('beatrice', 'VST conversion ready (voice $_voiceIndex)');
  }

  void _onWorkerMessage(Map<String, dynamic> message, Completer<void> ready) {
    switch (message['type']) {
      case 'ready':
        final rawVoices = message['voices'];
        if (rawVoices is List) {
          _voices = [
            for (final voice in rawVoices)
              if (voice is Map) voice.cast<String, dynamic>(),
          ];
        }
        _online = true;
        if (!ready.isCompleted) ready.complete();
      case 'degraded':
        final reason = message['message']?.toString() ??
            'Beatrice reported a degraded backend.';
        _degrade(reason);
        if (!ready.isCompleted) {
          ready.completeError(StateError(reason));
        }
      case 'audio_result':
        _onAudioResult(message);
      case 'error':
        final reason = message['message']?.toString() ?? 'Beatrice error.';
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
    SessionLog.write('beatrice', 'degraded: $reason');
  }

  bool _watchdogExpired() {
    if (!_online) return false;
    final now = DateTime.now();
    // Measure from the most recent audio exchanged, not from model load. The
    // first microphone frame can arrive well after the VST is ready while
    // camera discovery and startup finish; counting from that point would
    // degrade the engine before it is ever given any audio.
    final reference = _lastResultAt ?? _lastInputAt;
    if (reference == null) return false;
    return now.difference(reference) > const Duration(seconds: 10);
  }

  @override
  Future<AudioFrame> process(AudioFrame input) async {
    final ipc = _ipc;
    if (!_online || ipc == null) return input;

    if (_watchdogExpired()) {
      _degrade(
        'Beatrice stopped returning audio. Microphone audio is passing '
        'through unprocessed.',
      );
      return input;
    }

    if (!_calibrated) _calibratePitch(input);

    // The VST needs whole blocks. Allow one second of input credit so the
    // pipeline keeps flowing while the first block is assembled; beyond that,
    // staying live matters more than exact continuity.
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
        _degrade('Could not send audio to Beatrice: $error');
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

  /// Estimate the speaker's average pitch from the live mic and push it to
  /// the worker once enough voiced audio has been seen, so the pitch shift
  /// needs no manual entry. Silent or noisy starts simply time out and the
  /// saved setting stays in charge.
  void _calibratePitch(AudioFrame input) {
    _calibStartedAt ??= DateTime.now();
    if (DateTime.now().difference(_calibStartedAt!).inSeconds > 20) {
      _calibrated = true;
      return;
    }
    var pos = 0;
    while (pos < input.samples.length) {
      final take = math.min(
        _calibWindow.length - _calibFill,
        input.samples.length - pos,
      );
      _calibWindow.setRange(
        _calibFill,
        _calibFill + take,
        input.samples,
        pos,
      );
      _calibFill += take;
      pos += take;
      if (_calibFill < _calibWindow.length) continue;
      _calibFill = 0;
      final f0 = _estimateF0(_calibWindow, input.sampleRate);
      if (f0 == null) continue;
      _calibF0.add(f0);
      if (_calibF0.length >= 16) {
        _finishCalibration();
        return;
      }
    }
  }

  /// Normalized-autocorrelation f0 estimate in Hz, or null when unvoiced.
  static double? _estimateF0(Float32List window, int rate) {
    const minF0 = 70.0;
    const maxF0 = 400.0;
    final n = window.length;
    final minLag = (rate / maxF0).floor().clamp(2, n - 1);
    final maxLag = (rate / minF0).ceil().clamp(minLag + 1, n - 1);
    var energy = 0.0;
    for (var i = 0; i < n; i++) {
      energy += window[i] * window[i];
    }
    if (energy / n < 1e-4) return null;
    final values = <double>[];
    for (var lag = minLag; lag <= maxLag; lag++) {
      var sum = 0.0;
      var normA = 0.0;
      var normB = 0.0;
      for (var i = 0; i + lag < n; i++) {
        final a = window[i];
        final b = window[i + lag];
        sum += a * b;
        normA += a * a;
        normB += b * b;
      }
      if (normA <= 0 || normB <= 0) continue;
      values.add(sum / math.sqrt(normA * normB));
    }
    if (values.isEmpty) return null;
    var bestIndex = 0;
    for (var k = 1; k < values.length; k++) {
      if (values[k] > values[bestIndex]) bestIndex = k;
    }
    final best = values[bestIndex];
    if (best < 0.5) return null;
    // Prefer the first strong local peak at or above half the best lag:
    // autocorrelation also peaks at multiples of the true period, which
    // would read an octave too low.
    for (var k = (bestIndex / 2).floor(); k <= bestIndex; k++) {
      final isPeak =
          (k == 0 || values[k] >= values[k - 1]) &&
          (k == values.length - 1 || values[k] >= values[k + 1]);
      if (isPeak && values[k] >= 0.9 * best) {
        return rate / (minLag + k);
      }
    }
    return rate / (minLag + bestIndex);
  }

  void _finishCalibration() {
    _calibrated = true;
    if (_calibF0.length < 8) return;
    final sorted = _calibF0.toList()..sort();
    final median = sorted[sorted.length ~/ 2];
    // The pack's average_pitch values are MIDI-style note numbers (OLUNE's
    // 50.875 is about 155 Hz), so convert the measured Hz on that scale.
    final units = 69.0 + 12.0 * (math.log(median / 440.0) / math.ln2);
    final clamped = (units.clamp(35.0, 70.0) * 8).round() / 8.0;
    SessionLog.write(
      'beatrice',
      'auto source pitch: ${median.toStringAsFixed(1)} Hz -> $clamped',
    );
    final ipc = _ipc;
    if (ipc != null) {
      try {
        ipc.send({
          'type': 'parameters',
          'values': {
            'voiceIndex': _voiceIndex,
            'averageSourcePitch': clamped,
          },
        });
      } catch (_) {
        // The saved setting stays in charge if the worker is gone.
      }
    }
    onSourcePitchMeasured?.call(clamped);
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
    _voices = const [];
  }
}
