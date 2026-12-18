import '../../core/logging/session_log.dart';
import '../interfaces/voice_engine.dart';
import '../models/audio_frame.dart';
import '../models/engine_config.dart';

/// Outcome of starting the selected voice engine.
class VoiceEngineStart {
  final bool started;
  final String? warning;

  const VoiceEngineStart._(this.started, this.warning);

  const VoiceEngineStart.started() : this._(true, null);

  const VoiceEngineStart.degraded(String warning) : this._(false, warning);
}

/// Outcome of processing one microphone frame.
class VoiceEngineProcess {
  final AudioFrame frame;
  final String? warning;
  final String? detail;

  const VoiceEngineProcess(this.frame, {this.warning, this.detail});

  bool get degraded => warning != null;
}

/// Owns the one voice engine allowed to process the microphone.
///
/// This centralises the two product rules that must never drift:
///
/// 1. At most one engine is active. [start] refuses a second engine instead of
///    silently replacing the first.
/// 2. A failure degrades to **raw passthrough inside the same session**. It
///    never activates a different AI engine. The warning is kept for the UI.
///
/// Worker spawning, model loading, and environment probing stay inside the
/// engine's own `initialize()` / `checkStatus()`; the manager never does them.
class VoiceEngineManager {
  VoiceEngine? _engine;
  bool _failed = false;
  String? _warning;
  String? _loadingNotice;
  Future<void>? _deferred;
  bool _deferredCancelled = false;

  /// Called whenever [warning] or [loadingNotice] changes so the session
  /// can refresh its health banner immediately instead of waiting for the
  /// next video frame.
  void Function()? onStateChanged;

  /// Non-null while a deferred engine is still loading its model: the
  /// microphone is live but unconverted, and the UI must say so.
  String? get loadingNotice => _loadingNotice;

  /// The engine currently owned by the session, even if it has since failed.
  /// Kept so [dispose] can still close its worker/process.
  VoiceEngine? get engine => _engine;

  /// True while the owned engine is still allowed to process audio.
  bool get isProcessing => _engine != null && !_failed;

  String? get warning => _warning;

  /// Used by the session for the "engine id is not registered" case, which
  /// happens before an engine can be started.
  void setWarning(String? warning) => _warning = warning;

  Future<VoiceEngineStart> start(
    VoiceEngine engine,
    EngineConfig config,
  ) async {
    if (_engine != null) {
      throw StateError(
        'A voice engine is already active (${_engine!.id}). '
        'Only one voice engine may process the microphone at a time.',
      );
    }

    _engine = engine;
    _failed = false;
    _warning = null;
    try {
      await engine.initialize(config);
      return const VoiceEngineStart.started();
    } catch (error) {
      _warning = 'Voice conversion unavailable: $error. '
          'Microphone audio will pass through unprocessed.';
      try {
        await engine.dispose();
      } catch (_) {}
      _engine = null;
      return VoiceEngineStart.degraded(_warning!);
    }
  }

  /// Starts the engine's initialization in the background and returns at
  /// once. Studio startup must not block on multi-minute model loads
  /// (MeanVC2 on CPU can take minutes), so the microphone runs as raw
  /// passthrough until the engine reports ready, then it takes over.
  /// A failure only sets the passthrough warning; the session never dies.
  Future<void> startDeferred(
    VoiceEngine engine,
    EngineConfig config,
  ) {
    if (_engine != null || _deferred != null) {
      _warning =
          'A voice engine is already active (${_engine?.id ?? 'loading'}). '
          'Only one voice engine may process the microphone at a time.';
      return Future.value();
    }

    _deferredCancelled = false;
    _loadingNotice = '${engine.name} is loading its voice model. '
        'This can take a few minutes; the microphone stays live but '
        'unconverted until the model is ready.';
    onStateChanged?.call();
    final future = () async {
      try {
        await engine.initialize(config);
        _loadingNotice = null;
        if (_deferredCancelled) {
          // Stopped while the model was loading: do not take over.
          await engine.dispose();
          onStateChanged?.call();
          return;
        }
        _engine = engine;
        _failed = false;
        _warning = null;
        SessionLog.write(
          'voice',
          'deferred engine ready (${engine.id})',
        );
        onStateChanged?.call();
      } catch (error) {
        _loadingNotice = null;
        if (!_deferredCancelled) {
          _warning = 'Voice conversion unavailable: $error. '
              'Microphone audio will pass through unprocessed.';
        }
        onStateChanged?.call();
        try {
          await engine.dispose();
        } catch (_) {}
      }
    }();
    _deferred = future;
    return future;
  }

  Future<VoiceEngineProcess> process(AudioFrame input) async {
    final engine = _engine;
    if (engine == null || _failed) return VoiceEngineProcess(input);

    try {
      return VoiceEngineProcess(await engine.process(input));
    } catch (error, stackTrace) {
      _failed = true;
      _warning = 'Voice conversion stopped: $error. '
          'Microphone audio is passing through unprocessed.';
      SessionLog.write(
        'voice',
        'engine failed, degraded to passthrough: $error',
      );
      // Keep the engine reference: [dispose] still closes any worker it owns.
      // Returning the raw frame immediately keeps the microphone live.
      return VoiceEngineProcess(
        input,
        warning: _warning,
        detail: stackTrace.toString(),
      );
    }
  }

  Future<void> stop() async {
    await _engine?.stop();
  }

  Future<void> dispose() async {
    // A warm-up still loading models must not outlive the session: cancel
    // the takeover and let initialize() finish so its dispose can run.
    _deferredCancelled = true;
    final deferred = _deferred;
    _deferred = null;
    if (deferred != null) {
      try {
        await deferred;
      } catch (_) {}
    }
    final engine = _engine;
    _engine = null;
    _failed = false;
    _loadingNotice = null;
    await engine?.dispose();
  }
}
