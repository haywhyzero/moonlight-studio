import 'dart:async';
import '../interfaces/motion_tracker.dart';
import '../interfaces/avatar_engine.dart';
import '../interfaces/lip_sync_engine.dart';
import '../interfaces/virtual_camera_provider.dart';
import '../interfaces/virtual_microphone_provider.dart';
import '../models/video_frame.dart';
import '../models/audio_frame.dart';
import '../models/motion_data.dart';
import '../models/avatar.dart';
import '../models/engine_config.dart';
import '../models/engine_capabilities.dart';
import '../services/engine_registry.dart';
import '../../core/logging/session_log.dart';
import '../../core/performance/metrics_collector.dart';
import 'pipeline_config.dart';
import 'pipeline_health.dart';
import 'voice_engine_manager.dart';

/// Owns the live pipeline for one studio run.
///
/// Lifecycle: start() initializes every selected engine (spawning Python
/// workers where needed), stop() tears them all down again — engines are
/// initialized fresh on every start, so changing settings between runs
/// always takes effect.
///
/// Frame flow (see docs/architecture.md):
///   camera -> [motionTracker] -> avatarEngine -> [lipSyncEngine] -> preview
///   mic -> voiceEngine -> local monitor + virtualMicrophone
///
/// The watermark/compositor stage is deliberately out of this path for
/// now — see Compositor's doc comment.
class StudioSession {
  final EngineRegistry registry;
  PipelineConfig config;

  MotionTracker? _motionTracker;
  AvatarEngine? _avatarEngine;
  LipSyncEngine? _lipSyncEngine;
  final VoiceEngineManager _voice = VoiceEngineManager();
  VirtualCameraProvider? _virtualCamera;
  VirtualMicrophoneProvider? _virtualMicrophone;

  final StreamController<VideoFrame> previewController =
      StreamController<VideoFrame>.broadcast();
  final MetricsCollector metrics = MetricsCollector();
  final StreamController<PipelineHealth> _healthController =
      StreamController<PipelineHealth>.broadcast();
  PipelineHealth _health = PipelineHealth.ok();
  AudioFrame? _latestAudioFrame;

  /// Wall clock used only for frame pacing, so tests can advance time
  /// without sleeping.
  final DateTime Function() _clock;
  DateTime? _lastPacedFrameAt;
  int _loggedFrameNo = 0;
  Duration _frameInterval = Duration.zero;

  bool _running = false;
  int _runGeneration = 0;
  bool get isRunning => _running;

  /// Current pipeline health, and a stream of changes. Errors are throttled:
  /// repeating the same failure does not flood the UI.
  PipelineHealth get health => _health;
  Stream<PipelineHealth> get healthChanges => _healthController.stream;

  void reportHealth(PipelineHealth health) {
    if (_health.level == health.level &&
        _health.stage == health.stage &&
        _health.message == health.message) {
      return;
    }
    _health = health;
    SessionLog.write(
      'health',
      '${health.level.name} ${health.stage ?? '-'}: ${health.message ?? ''}',
    );
    if (!_healthController.isClosed) {
      _healthController.add(health);
    }
  }

  void _reportStageFailure(
    String stage,
    Object error,
    StackTrace stackTrace,
  ) {
    reportHealth(PipelineHealth.failed(
      stage: stage,
      message: error.toString(),
      detail: stackTrace.toString(),
    ));
  }

  void _reportRecoveredIfNeeded() {
    final warning = _captureWarning;
    if (warning != null) {
      reportHealth(PipelineHealth.degraded(
        stage: 'camera capture',
        message: warning,
      ));
      return;
    }
    // A camera device problem is a setup issue that a successful frame
    // cannot clear; keep its banner instead of overwriting it.
    _reportVirtualCameraState();
    if (_virtualCamera?.unavailableReason != null) return;
    _reportVoiceState();
    if (_voice.loadingNotice != null || _voiceWarning != null) return;
    _reportVirtualMicrophoneState();
    if (_virtualMicrophoneWarning != null) return;
    if (!_health.isOk) {
      reportHealth(PipelineHealth.ok());
    }
  }

  String? _captureWarning;

  /// Records an asynchronous camera-capture problem (for example FFmpeg's
  /// "real-time buffer too full") or clears it with null once the device is
  /// keeping up again. Kept out of the per-frame success path so a working
  /// inference cannot hide a capture device that is falling behind.
  void reportCaptureWarning(String? message) {
    if (_captureWarning == message) return;
    _captureWarning = message;
    if (message == null) {
      _reportRecoveredIfNeeded();
    } else {
      reportHealth(PipelineHealth.degraded(
        stage: 'camera capture',
        message: message,
      ));
    }
  }

  /// A camera that is running but cannot publish (device not installed,
  /// mapping held by another session, ...) is a setup problem: keep the
  /// preview alive and explain it, instead of failing every frame.
  void _reportVirtualCameraState() {
    final reason = _virtualCamera?.unavailableReason;
    if (reason != null) {
      reportHealth(PipelineHealth.degraded(
        stage: 'virtual camera',
        message: reason,
      ));
    }
  }

  /// Audio is not required for video, so a missing or busy virtual audio cable
  /// is reported in the banner rather than failing the session.
  String? _virtualMicrophoneWarning;

  /// Voice conversion (Seed-VC) is optional too. If the worker or model is not
  /// installed the session keeps the raw microphone path alive instead of
  /// failing video, which is the whole point of keeping audio isolated.
  String? get _voiceWarning => _voice.warning;

  bool get audioDegraded =>
      _voice.warning != null || _virtualMicrophoneWarning != null;
  String? get audioWarning => _voice.warning ?? _virtualMicrophoneWarning;

  void _reportVoiceState() {
    final notice = _voice.loadingNotice;
    if (notice != null) {
      reportHealth(PipelineHealth.degraded(
        stage: 'voice engine',
        message: notice,
      ));
      return;
    }
    final warning = _voiceWarning;
    if (warning != null) {
      reportHealth(PipelineHealth.degraded(
        stage: 'voice engine',
        message: warning,
      ));
    }
  }

  void _reportVirtualMicrophoneState() {
    final warning = _virtualMicrophoneWarning;
    if (warning != null) {
      reportHealth(PipelineHealth.degraded(
        stage: 'virtual microphone',
        message: warning,
      ));
    }
  }

  StudioSession({
    required this.registry,
    required this.config,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _voice.onStateChanged = _handleVoiceStateChange;
  }

  /// Push-refreshes the banner when the voice engine starts loading,
  /// becomes ready, or fails — none of which a video frame would reveal.
  void _handleVoiceStateChange() {
    _reportVoiceState();
    if (_voice.loadingNotice == null && _voiceWarning == null) {
      _reportRecoveredIfNeeded();
    }
  }

  EngineConfig _settingsFor(String engineId) =>
      EngineConfig(config.engineSettings[engineId] ?? const {});

  /// Frames per second this run is allowed to process.
  ///
  /// The `frameRateCap` engine setting wins; otherwise the engine's
  /// [AvatarEngineCapabilities.recommendedFps] is used. A cap of 0 (or less)
  /// disables pacing and lets the scheduler run as fast as the engine can.
  /// Caps at or above 30 are effectively uncapped because capture itself runs
  /// at 24-30 fps.
  int _frameRateCap() {
    final fallback = _avatarEngine?.capabilities.recommendedFps ?? 0;
    return _settingsFor(config.avatarEngineId).getOr<int>(
      'frameRateCap',
      fallback,
    );
  }

  /// Initializes and starts every engine in the configured pipeline.
  /// [avatarImagePath] is handed to the avatar engine's prepareAvatar().
  /// Throws (with a human-readable message) if any engine fails — on
  /// failure everything already started is torn down again.
  Future<void> start({
    String? avatarImagePath,
    void Function(String stage)? onStartupStage,
  }) async {
    // Every startup stage goes to the session log: a
    // stall inside start() is otherwise invisible.
    void stage(String label) {
      SessionLog.write('startup', label);
      onStartupStage?.call(label);
    }

    _avatarEngine = registry.getAvatarEngine(config.avatarEngineId);
    final motionInput = _avatarEngine?.capabilities.motionInput;
    final needsMotion = motionInput != null && motionInput != MotionInput.none;
    final isIdentitySwap =
        _avatarEngine?.capabilities.supportsIdentitySwap ?? false;
    _motionTracker =
        needsMotion ? registry.getMotionTracker(config.motionTrackerId) : null;
    _lipSyncEngine = config.lipSyncEngineId == null
        ? null
        : registry.getLipSyncEngine(config.lipSyncEngineId!);
    _virtualCamera = registry.getVirtualCamera(config.virtualCameraProviderId);
    _virtualMicrophone =
        registry.getVirtualMicrophone(config.virtualMicrophoneProviderId);
    _virtualMicrophoneWarning = null;

    final missingComponents = <String>[
      if (needsMotion && _motionTracker == null)
        'motion tracker "${config.motionTrackerId}"',
      if (_avatarEngine == null) 'avatar engine "${config.avatarEngineId}"',
      if (config.lipSyncEngineId != null && _lipSyncEngine == null)
        'lip-sync engine "${config.lipSyncEngineId}"',
      if (_virtualCamera == null)
        'virtual camera provider "${config.virtualCameraProviderId}"',
      if (_virtualMicrophone == null)
        'virtual microphone provider "${config.virtualMicrophoneProviderId}"',
    ];
    if (missingComponents.isNotEmpty) {
      throw StateError(
        'Configured pipeline components are not registered: '
        '${missingComponents.join(', ')}. '
        'Check EngineRegistry registrations at app startup.',
      );
    }

    try {
      // Voice warms up first: it is the slowest step (a CPU MeanVC2 load
      // takes minutes) and runs in the background, so starting it before
      // the video engines means conversion is ready around the time the
      // avatar goes live instead of lagging minutes behind it.
      final voice = registry.getVoiceEngine(config.voiceEngineId);
      if (voice == null) {
        _voice.setWarning(
          'Voice engine "${config.voiceEngineId}" is not registered. '
          'Microphone audio will pass through unprocessed.',
        );
      } else {
        unawaited(
          _voice
              .startDeferred(voice, _settingsFor(config.voiceEngineId))
              .then((_) => _reportVoiceState()),
        );
      }

      if (needsMotion) {
        stage('Loading face-tracking model...');
        await _motionTracker!.initialize(_settingsFor(config.motionTrackerId));
        stage('Warming up face tracker...');
        await _motionTracker!.warmUp();
      }

      stage(
        isIdentitySwap
            ? 'Loading local face-swap models...'
            : 'Starting avatar engine...',
      );
      await _avatarEngine!.initialize(_settingsFor(config.avatarEngineId));
      if (avatarImagePath != null) {
        stage(
          isIdentitySwap
              ? 'Preparing identity reference...'
              : 'Preparing avatar...',
        );
        final prep = await _avatarEngine!.prepareAvatar(
          AvatarSource(imagePath: avatarImagePath),
        );
        if (!prep.success) {
          throw StateError(prep.errorMessage ?? 'Avatar preparation failed.');
        }
      }
      await _avatarEngine!.start();

      stage('Starting lip-sync engine...');
      await _lipSyncEngine?.initialize(_settingsFor(config.lipSyncEngineId!));

      stage('Connecting virtual camera...');
      await _virtualCamera?.initialize();
      await _virtualCamera?.start();
      stage('Connecting virtual microphone...');
      try {
        await _virtualMicrophone?.initialize();
        await _virtualMicrophone?.start();
      } catch (error) {
        // Audio output is optional. A missing or busy virtual cable must not
        // stop video processing, so report it and keep the preview alive.
        _virtualMicrophoneWarning = 'Virtual microphone unavailable: $error';
        try {
          await _virtualMicrophone?.dispose();
        } catch (_) {
          // The provider already released its partial state on failure.
        }
      }
      stage('Starting capture devices...');
    } catch (error, stackTrace) {
      try {
        await _teardownEngines();
      } catch (cleanupError) {
        Error.throwWithStackTrace(
          StateError(
            'Pipeline startup failed: $error. '
            'Cleanup also failed: $cleanupError',
          ),
          stackTrace,
        );
      }
      reportHealth(PipelineHealth.failed(
        stage: 'startup',
        message: error.toString(),
        detail: stackTrace.toString(),
      ));
      Error.throwWithStackTrace(error, stackTrace);
    }

    metrics.start();
    _runGeneration++;
    _running = true;
    final cap = _frameRateCap();
    // The camera path runs at 24-30 fps, so a cap at or above 30 cannot
    // throttle anything; treating it as uncapped avoids dropping frames only
    // because of capture jitter.
    _frameInterval = cap > 0 && cap < 30
        ? Duration(microseconds: (1000000 / cap).round())
        : Duration.zero;
    _lastPacedFrameAt = null;
    reportHealth(PipelineHealth.ok());
    // A camera or audio-cable setup problem does not abort the run, but the
    // banner must survive the reset above and stay visible until it clears.
    _reportVirtualCameraState();
    _reportVoiceState();
    _reportVirtualMicrophoneState();
  }

  /// Called by CapturePipeline's serial latest-frame scheduler. The run
  /// generation prevents a frame finishing after stop from being published.
  Future<void> processVideoFrame(VideoFrame frame) async {
    if (!_running || _avatarEngine == null) return;
    _loggedFrameNo++;
    if (_loggedFrameNo <= 3 || _loggedFrameNo % 60 == 0) {
      SessionLog.write('video', 'frame #$_loggedFrameNo entered pipeline');
    }
    final generation = _runGeneration;
    final stageT0 = _clock();

    // Frame pacing: the capture device may deliver more frames than the
    // engine can (or should) consume. A deliberate skip is counted as a
    // dropped frame so the performance panel does not hide it.
    if (_frameInterval > Duration.zero) {
      final now = _clock();
      final last = _lastPacedFrameAt;
      if (last != null && now.difference(last) < _frameInterval) {
        metrics.recordDroppedFrame();
        return;
      }
      _lastPacedFrameAt = now;
    }

    final MotionData motion;
    if (_motionTracker == null) {
      motion = MotionData.empty(frame.timestamp);
    } else {
      try {
        motion = await _motionTracker!.process(frame);
      } catch (error, stackTrace) {
        _reportStageFailure('face tracking', error, stackTrace);
        rethrow;
      }
      if (!_running || generation != _runGeneration) return;
    }
    final motionDone = _clock();

    VideoFrame output;
    try {
      output = await _avatarEngine!.process(frame, motion, null);
    } catch (error, stackTrace) {
      _reportStageFailure('avatar engine', error, stackTrace);
      rethrow;
    }
    if (!_running || generation != _runGeneration) return;
    final avatarDone = _clock();

    if (_lipSyncEngine != null && _latestAudioFrame != null) {
      try {
        output = await _lipSyncEngine!.process(output, _latestAudioFrame!);
      } catch (error, stackTrace) {
        _reportStageFailure('lip sync', error, stackTrace);
        rethrow;
      }
      if (!_running || generation != _runGeneration) return;
    }
    final lipSyncDone = _clock();

    metrics.recordFrame(frame.timestamp);
    previewController.add(output);
    try {
      await _virtualCamera!.pushFrame(output);
    } catch (error, stackTrace) {
      _reportStageFailure('virtual camera', error, stackTrace);
      rethrow;
    }
    final vcamDone = _clock();
    // Per-stage cost, logged every 30th frame: shows which stage of the
    // serial pipeline is aging frames before the next one is processed.
    if (_loggedFrameNo % 30 == 0) {
      SessionLog.write(
        'video',
        'stage timing frame=#$_loggedFrameNo '
        'pre=${stageT0.difference(frame.timestamp).inMilliseconds}ms '
        'motion=${motionDone.difference(stageT0).inMilliseconds}ms '
        'avatar=${avatarDone.difference(motionDone).inMilliseconds}ms '
        'lipsync=${lipSyncDone.difference(avatarDone).inMilliseconds}ms '
        'vcam=${vcamDone.difference(lipSyncDone).inMilliseconds}ms '
        'total=${vcamDone.difference(stageT0).inMilliseconds}ms',
      );
    }
    _reportVirtualCameraState();
    if (_virtualCamera?.unavailableReason == null) _reportRecoveredIfNeeded();
  }

  Future<AudioFrame> processAudioFrame(AudioFrame frame) async {
    if (!_running) return frame;
    final generation = _runGeneration;
    _latestAudioFrame = frame;

    // Raw passthrough is a first-class path: Original voice and a failed
    // voice engine both publish the unmodified microphone to the virtual mic.
    var out = frame;
    final voiceResult = await _voice.process(frame);
    out = voiceResult.frame;
    // Real input-to-output delay for the voice path: capture timestamp to
    // converted audio handed back. Only meaningful when an engine ran.
    if (_voice.isProcessing) metrics.recordVoiceFrame(frame.timestamp);
    if (voiceResult.degraded) {
      reportHealth(PipelineHealth.degraded(
        stage: 'voice engine',
        message: voiceResult.warning!,
        detail: voiceResult.detail,
      ));
    }
    if (!_running || generation != _runGeneration) return out;

    final microphone = _virtualMicrophone;
    if (microphone == null || _virtualMicrophoneWarning != null) return out;
    try {
      await microphone.pushAudio(out);
    } catch (error) {
      // WASAPI can fail while running (device removed, endpoint reconfigured).
      // Keep the video path alive and surface the problem once.
      _virtualMicrophoneWarning = 'Virtual microphone unavailable: $error';
      _reportVirtualMicrophoneState();
    }
    return out;
  }

  /// Restarts just the avatar engine. Used by the cloud reconnect button so a
  /// dropped JoyAI socket can be re-established without stopping camera or
  /// audio (and without re-initializing local models).
  Future<void> reconnectAvatarEngine() async {
    final avatar = _avatarEngine;
    if (avatar == null) return;
    await avatar.stop();
    await avatar.start();
  }

  Future<void> _teardownEngines() async {
    final errors = <Object>[];
    Future<void> attempt(Future<void>? Function() step) async {
      try {
        await step();
      } catch (error) {
        errors.add(error);
      }
    }

    await attempt(() => _avatarEngine?.stop());
    await attempt(() => _lipSyncEngine?.stop());
    await attempt(() => _voice.stop());
    await attempt(() => _virtualCamera?.stop());
    await attempt(() => _virtualMicrophone?.stop());

    await attempt(() => _motionTracker?.dispose());
    await attempt(() => _avatarEngine?.dispose());
    await attempt(() => _lipSyncEngine?.dispose());
    await attempt(() => _voice.dispose());
    await attempt(() => _virtualCamera?.dispose());
    await attempt(() => _virtualMicrophone?.dispose());

    _motionTracker = null;
    _avatarEngine = null;
    _lipSyncEngine = null;
    _virtualCamera = null;
    _virtualMicrophone = null;

    if (errors.isNotEmpty) {
      throw StateError(
        'One or more pipeline components failed to stop or dispose: '
        '${errors.join('; ')}',
      );
    }
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _runGeneration++;
    metrics.stop();
    await _teardownEngines();
  }

  Future<void> dispose() async {
    await stop();
    metrics.dispose();
    await previewController.close();
    await _healthController.close();
  }
}
