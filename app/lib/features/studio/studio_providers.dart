import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/bootstrap.dart';
import '../../app/settings/settings_mapping.dart';
import '../../app/settings/settings_providers.dart';
import '../../core/performance/metrics_collector.dart';
import '../../domain/models/joyai_config.dart';
import '../../domain/models/joyai_state.dart';
import '../../domain/pipeline/pipeline_config.dart';
import '../../domain/pipeline/pipeline_health.dart';
import '../../domain/pipeline/studio_session.dart';
import '../../domain/services/engine_registry.dart';
import '../../engines/avatar/joyai/joyai_avatar_engine.dart';
import '../../domain/interfaces/avatar_engine.dart';
import '../../infrastructure/audio/audio_source.dart';
import '../../infrastructure/audio/ffmpeg_audio_discovery.dart';
import '../../infrastructure/camera/camera_source.dart';
import '../../infrastructure/camera/ffmpeg_camera_discovery.dart';
import '../../infrastructure/capture_pipeline.dart';
import '../../engines/voice/beatrice/beatrice_voice_engine.dart';
import '../licensing/license_models.dart';
import '../licensing/license_providers.dart';
import '../licensing/plan_limits.dart';

final engineRegistryProvider = Provider<EngineRegistry>((ref) {
  BeatriceVoiceEngine.onSourcePitchMeasured = (pitch) {
    ref.read(appSettingsProvider.notifier).update((settings) {
      return settings.copyWith(
        voice: settings.voice.copyWith(beatriceSourcePitch: pitch),
      );
    });
  };
  return buildEngineRegistry();
});

/// Engine selection and per-engine settings. Seeded from persisted settings so
/// a restart resumes the engines the user last chose.
final pipelineConfigProvider = StateProvider<PipelineConfig>((ref) {
  final settings = ref.read(appSettingsProvider);
  return pipelineConfigFromSettings(
    PipelineConfig.developmentDefault(),
    settings,
  );
});

/// The engine instance when the JoyAI cloud engine is registered.
final joyaiEngineProvider = Provider<JoyAiAvatarEngine?>((ref) {
  final engine = ref
      .watch(engineRegistryProvider)
      .getAvatarEngine(JoyAiAvatarEngine.engineId);
  return engine is JoyAiAvatarEngine ? engine : null;
});

/// Live status of the cloud engine, independent of whether it is the selected
/// avatar engine. Settings uses this for the connection indicator.
final joyaiStatusProvider = StreamProvider<JoyAiStatus>((ref) {
  final engine = ref.watch(joyaiEngineProvider);
  if (engine == null) return Stream<JoyAiStatus>.value(JoyAiStatus.initial);
  return engine.statusChanges;
});

/// The Instant Mirror engine instance (same class, mirror mode forced).
final mirrorEngineProvider = Provider<JoyAiAvatarEngine?>((ref) {
  final engine = ref
      .watch(engineRegistryProvider)
      .getAvatarEngine(JoyAiAvatarEngine.mirrorEngineId);
  return engine is JoyAiAvatarEngine ? engine : null;
});

/// True for avatar engines that stream frames to the cloud over the
/// shared WebSocket protocol (JoyAI or Instant Mirror).
bool isCloudAvatarEngine(String? id) =>
    id == JoyAiAvatarEngine.engineId || id == JoyAiAvatarEngine.mirrorEngineId;

/// Live status of the Instant Mirror engine.
final mirrorStatusProvider = StreamProvider<JoyAiStatus>((ref) {
  final engine = ref.watch(mirrorEngineProvider);
  if (engine == null) return Stream<JoyAiStatus>.value(JoyAiStatus.initial);
  return engine.statusChanges;
});

/// The cloud config derived from persisted settings plus this device's signed
/// entitlement. The token is supplied automatically from the licensing store;
/// it is never read from settings.json and never typed by the user.
final joyaiConfigProvider = Provider((ref) {
  final settings = ref.watch(appSettingsProvider);
  // Rebuild when the activated entitlement changes (activation, deactivation,
  // or a different plan), but not on every usage tick.
  ref.watch(licenseControllerProvider.select((state) => state.entitlement?.id));
  final token = ref.read(licenseControllerProvider.notifier).currentToken;
  return JoyAiConfig.fromCloudSettings(
    settings.cloud,
    authToken: token.trim().isEmpty ? null : token,
  );
});

/// The session currently owning the pipeline, or null while idle. This changes
/// only on start/stop, so the preview can subscribe to its frame stream without
/// rebuilding on every frame.
final activeSessionProvider = StateProvider<StudioSession?>((ref) => null);

final studioSessionProvider = Provider<StudioSession>((ref) {
  final session = ref.watch(activeSessionProvider);
  if (session == null) {
    throw StateError('The studio is not running.');
  }
  return session;
});

enum StudioStatus {
  idle,
  initializing,
  ready,
  connecting,
  processing,
  stopping,
  disconnected,
  error,
}

extension StudioStatusX on StudioStatus {
  String get label => switch (this) {
        StudioStatus.idle => 'Idle',
        StudioStatus.initializing => 'Initializing',
        StudioStatus.ready => 'Ready',
        StudioStatus.connecting => 'Connecting',
        StudioStatus.processing => 'Processing',
        StudioStatus.stopping => 'Stopping',
        StudioStatus.disconnected => 'Disconnected',
        StudioStatus.error => 'Error',
      };

  /// True while the pipeline owns devices/engines. Engine settings are locked
  /// in these states because they only take effect on the next Start.
  bool get isActive => switch (this) {
        StudioStatus.idle || StudioStatus.error => false,
        _ => true,
      };

  bool get isStreaming => this == StudioStatus.processing;

  bool get isBusy =>
      this == StudioStatus.initializing || this == StudioStatus.stopping;
}

class StudioSnapshot {
  final StudioStatus status;
  final String stage;
  final String? error;
  final bool audioDegraded;
  final String? audioWarning;

  const StudioSnapshot({
    this.status = StudioStatus.idle,
    this.stage = '',
    this.error,
    this.audioDegraded = false,
    this.audioWarning,
  });

  StudioSnapshot copyWith({
    StudioStatus? status,
    String? stage,
    String? error,
    bool clearError = false,
    bool? audioDegraded,
    String? audioWarning,
    bool clearAudioWarning = false,
  }) =>
      StudioSnapshot(
        status: status ?? this.status,
        stage: stage ?? this.stage,
        error: clearError ? null : (error ?? this.error),
        audioDegraded: audioDegraded ?? this.audioDegraded,
        audioWarning:
            clearAudioWarning ? null : (audioWarning ?? this.audioWarning),
      );

  static const initial = StudioSnapshot(status: StudioStatus.idle);
}

/// Owns the lifetime of one studio run: engine initialization, device capture,
/// and teardown. Widgets never call engines or capture directly.
class StudioController extends StateNotifier<StudioSnapshot> {
  StudioController(this._ref) : super(StudioSnapshot.initial);

  final Ref _ref;
  StudioSession? _session;
  CapturePipeline? _capture;
  StreamSubscription<JoyAiStatus>? _cloudSub;
  Timer? _usageTimer;

  StudioSession? get session => _session;

  Future<void> start({
    required CameraDevice camera,
    required AudioDevice microphone,
    bool cloudConsent = false,
  }) async {
    if (state.status.isActive || state.status == StudioStatus.initializing) {
      return;
    }

    if (_ref.read(licenseEnforcementEnabledProvider)) {
      final license = _ref.read(licenseControllerProvider);
      if (!license.canStartStudio) {
        _fail(license.startBlockMessage);
        return;
      }
    }

    var settings = _ref.read(appSettingsProvider);
    if (_ref.read(licenseEnforcementEnabledProvider)) {
      // The plan's advertised ceiling is enforced at Start: a Starter account
      // can pick 1080p in Settings, but the pipeline opens at 720p/24.
      final entitlement = _ref.read(licenseControllerProvider).entitlement;
      settings = settings.copyWith(
        video: planLimitedVideo(settings.video, entitlement),
      );
    }
    final base = _ref.read(pipelineConfigProvider);
    final config = pipelineConfigFromSettings(
      base,
      settings,
      authToken: _ref.read(licenseControllerProvider.notifier).currentToken,
    );
    _ref.read(pipelineConfigProvider.notifier).state = config;

    final registry = _ref.read(engineRegistryProvider);
    final engine = registry.getAvatarEngine(config.avatarEngineId);
    if (engine == null) {
      _fail('Avatar engine "${config.avatarEngineId}" is not registered.');
      return;
    }
    final isCloud = engine.id == JoyAiAvatarEngine.engineId;
    final cloudConfig = _ref.read(joyaiConfigProvider);
    if (isCloud && !cloudConfig.mockMode) {
      if (!cloudConfig.isConfigured) {
        _fail(
          'The cloud engines have no built-in service origin in this '
          'build. Choose a local engine.',
        );
        return;
      }
      final prompt = engine.id == JoyAiAvatarEngine.mirrorEngineId
          ? settings.cloud.mirrorPrompt
          : settings.cloud.prompt;
      if (prompt.trim().isEmpty) {
        _fail('Enter a transformation prompt in the Studio inspector first.');
        return;
      }
      if (!cloudConsent) {
        _fail('Cloud streaming needs explicit confirmation.');
        return;
      }
    }

    final referencePath = settings.video.referenceImagePath;
    // Instant Mirror never uses a reference image; mock never needs one.
    if (engine.id != 'mock_avatar' &&
        !isCloudAvatarEngine(engine.id) &&
        (referencePath == null || referencePath.isEmpty)) {
      _fail('Choose a reference image before starting this engine.');
      return;
    }

    state = const StudioSnapshot(
      status: StudioStatus.initializing,
      stage: 'Starting studio…',
    );

    final session = StudioSession(registry: registry, config: config);
    _session = session;
    CapturePipeline? capture;
    try {
      await session.start(
        avatarImagePath: referencePath,
        onStartupStage: (stage) {
          if (!mounted) return;
          state = state.copyWith(stage: stage);
        },
      );
      capture = CapturePipeline(
        session: session,
        cameraDeviceName: camera.id,
        microphoneDeviceName: microphone.id,
        captureWidth: settings.video.targetWidth,
        captureHeight: settings.video.targetHeight,
        captureFps: settings.video.targetFps,
      );
      await capture.start();
      _capture = capture;
      _ref.read(activeSessionProvider.notifier).state = session;
      _listenToCloud(engine);
      state = StudioSnapshot(
        status: StudioStatus.processing,
        stage: isCloud ? 'Cloud session started.' : 'Live.',
        audioDegraded: session.audioDegraded,
        audioWarning: session.audioWarning,
      );
      _startUsageMeter();
    } catch (error) {
      await capture?.stop();
      await session.stop();
      await session.dispose();
      _session = null;
      _ref.read(activeSessionProvider.notifier).state = null;
      _fail(error.toString());
    }
  }

  Future<void> stop() async {
    if (!state.status.isActive && state.status != StudioStatus.error) return;
    _stopUsageMeter();
    state = state.copyWith(status: StudioStatus.stopping, stage: 'Stopping…');
    await _cloudSub?.cancel();
    _cloudSub = null;
    final capture = _capture;
    final session = _session;
    _capture = null;
    _session = null;
    try {
      await capture?.stop();
    } catch (_) {
      // Device teardown problems must not keep the session alive.
    }
    try {
      await session?.stop();
    } catch (_) {
      // Already reported by the session's health stream.
    }
    try {
      await session?.dispose();
    } catch (_) {}
    _ref.read(activeSessionProvider.notifier).state = null;
    state = StudioSnapshot.initial;
  }

  /// Retry the cloud connection without tearing down local video.
  Future<void> reconnectCloud() async {
    final session = _session;
    if (session == null) return;
    try {
      await session.reconnectAvatarEngine();
    } catch (error) {
      state = state.copyWith(error: error.toString());
    }
  }

  void _startUsageMeter() {
    _usageTimer?.cancel();
    if (!_ref.read(licenseEnforcementEnabledProvider)) return;
    final license = _ref.read(licenseControllerProvider.notifier);
    license.beginSession();
    _usageTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => unawaited(_usageTick()),
    );
  }

  void _stopUsageMeter() {
    _usageTimer?.cancel();
    _usageTimer = null;
    if (!_ref.read(licenseEnforcementEnabledProvider)) return;
    final license = _ref.read(licenseControllerProvider.notifier);
    // Report the final partial minute without delaying teardown.
    unawaited(license.tickUsage());
    license.endSession();
  }

  Future<void> _usageTick() async {
    final licenseController = _ref.read(licenseControllerProvider.notifier);
    await licenseController.tickUsage();
    if (!mounted || !state.status.isActive) return;
    final license = _ref.read(licenseControllerProvider);
    final limitReached = license.usage?.exhausted ?? false;
    if (!limitReached && license.phase == LicensePhase.active) return;
    final kind =
        (license.entitlement?.isSingleUse ?? false) ? 'pass' : 'subscription';
    final message = license.phase == LicensePhase.expired
        ? 'Your $kind is no longer active. The studio was stopped.'
        : (license.entitlement?.isSingleUse ?? false)
            ? 'Your ${license.entitlement?.planName ?? 'pass'} is used up. '
                'The studio was stopped.'
            : "You have used today's "
                '${license.entitlement?.dailyHours ?? 0}-hour studio limit. '
                'It resets at 00:00 UTC.';
    await stop();
    if (mounted) _fail(message);
  }

  void _listenToCloud(AvatarEngine engine) {
    _cloudSub?.cancel();
    if (engine is! JoyAiAvatarEngine) return;
    _cloudSub = engine.statusChanges.listen((cloud) {
      if (!mounted) return;
      if (state.status == StudioStatus.stopping ||
          state.status == StudioStatus.initializing ||
          state.status == StudioStatus.idle) {
        return;
      }
      final mapped = switch (cloud.state) {
        JoyAiState.connecting ||
        JoyAiState.initializing =>
          StudioStatus.connecting,
        JoyAiState.ready => StudioStatus.ready,
        JoyAiState.processing => StudioStatus.processing,
        JoyAiState.disconnected => StudioStatus.disconnected,
        JoyAiState.error => StudioStatus.error,
        JoyAiState.mock => StudioStatus.ready,
        _ => null,
      };
      if (mapped == null) return;
      state = state.copyWith(
        status: mapped,
        stage: cloud.message,
        error: cloud.state == JoyAiState.error ? cloud.message : null,
        clearError: cloud.state != JoyAiState.error,
        audioDegraded: _session?.audioDegraded ?? false,
        audioWarning: _session?.audioWarning,
      );
    });
  }

  void _fail(String message) {
    state = StudioSnapshot(
      status: StudioStatus.error,
      stage: 'Could not start',
      error: message,
    );
  }

  @override
  void dispose() {
    _usageTimer?.cancel();
    _cloudSub?.cancel();
    final capture = _capture;
    final session = _session;
    _capture = null;
    _session = null;
    unawaited(capture?.stop());
    unawaited(session?.dispose());
    super.dispose();
  }
}

final studioControllerProvider =
    StateNotifierProvider<StudioController, StudioSnapshot>(
  (ref) => StudioController(ref),
);

final studioStatusProvider = Provider<StudioStatus>(
  (ref) => ref.watch(studioControllerProvider.select((s) => s.status)),
);

/// Real device enumeration (see FfmpegCameraDiscovery/FfmpegAudioDiscovery).
/// Requires ffmpeg on PATH; a failure is surfaced in the UI rather than shown
/// as an empty-but-silent dropdown.
final cameraDevicesProvider = FutureProvider<List<CameraDevice>>(
  (ref) => const FfmpegCameraDiscovery().list(),
);

final audioDevicesProvider = FutureProvider<List<AudioDevice>>(
  (ref) => const FfmpegAudioDiscovery().list(),
);

/// Selected devices. Seeded from persisted settings by the Studio screen.
final selectedCameraProvider = StateProvider<CameraDevice?>((ref) => null);
final selectedMicrophoneProvider = StateProvider<AudioDevice?>((ref) => null);

/// Streams real FPS/latency/CPU/memory from the running session.
final performanceProvider = StreamProvider<PerformanceSample>((ref) {
  final session = ref.watch(activeSessionProvider);
  if (session == null) {
    return Stream<PerformanceSample>.value(PerformanceSample.empty);
  }
  return session.metrics.samples;
});

/// Pipeline failures/degradation for the running session.
final pipelineHealthProvider = StreamProvider<PipelineHealth>((ref) {
  final session = ref.watch(activeSessionProvider);
  if (session == null) return Stream<PipelineHealth>.value(PipelineHealth.ok());
  return session.healthChanges;
});
