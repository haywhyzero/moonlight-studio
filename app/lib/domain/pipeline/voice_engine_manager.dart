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
    final engine = _engine;
    _engine = null;
    _failed = false;
    await engine?.dispose();
  }
}
