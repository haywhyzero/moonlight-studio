import '../../domain/models/joyai_config.dart';
import '../../domain/pipeline/pipeline_config.dart';
import 'app_settings.dart';

/// Merges persisted user settings into the engine-selection config.
///
/// The Studio never mutates an engine directly: everything an engine needs is
/// derived here and handed to `StudioSession` at Start, which is also when
/// engines are initialized. That keeps "settings apply on the next Start"
/// honest — a mid-run change cannot silently do nothing.
PipelineConfig pipelineConfigFromSettings(
  PipelineConfig base,
  AppSettings settings, {
  /// The current signed device entitlement. JoyAI supplies it automatically;
  /// users never paste a token and it is never persisted to settings.json.
  String authToken = '',
}) {
  final engineSettings = <String, Map<String, dynamic>>{
    for (final entry in base.engineSettings.entries)
      entry.key: Map<String, dynamic>.of(entry.value),
  };

  final cloud = JoyAiConfig.fromCloudSettings(
    settings.cloud,
    authToken: authToken.trim().isEmpty ? settings.cloud.authToken : authToken,
  );
  (engineSettings['joyai_cloud'] ??= {}).addAll(cloud.toEngineSettings());
  engineSettings['joyai_cloud']!['prompt'] = settings.cloud.prompt;
  // Frames arriving faster than the cloud session cannot be used; dropping
  // them before encoding saves CPU and upload bandwidth.
  engineSettings['joyai_cloud']!['frameRateCap'] = settings.cloud.fps;

  // Instant Mirror: same connection, own prompt, mirror contract forced.
  final mirror = cloud.copyWith(
    useMirror: true,
    detectionMode: 'off',
    promptEnhancement: false,
    width: 832,
    height: 480,
    maxInFlightFrames: 12,
  );
  (engineSettings['instant_mirror'] ??= {}).addAll(mirror.toEngineSettings());
  engineSettings['instant_mirror']!['prompt'] = settings.cloud.mirrorPrompt;
  engineSettings['instant_mirror']!['frameRateCap'] = settings.cloud.fps;

  (engineSettings['seed_vc'] ??= {}).addAll({
    'referenceAudioPath': settings.voice.referenceAudioPath ?? '',
    'diffusionSteps': settings.voice.diffusionSteps,
    'blockTimeMs': settings.voice.blockTimeMs,
    'seedvcRepoPath': settings.voice.seedvcRepoPath,
    'pythonExecutable': settings.voice.pythonExecutable,
    'device': settings.voice.device,
    'fp16': settings.voice.fp16,
  });

  (engineSettings['meanvc2'] ??= {}).addAll({
    'referenceAudioPath': settings.voice.referenceAudioPath ?? '',
    'meanvc2RepoPath': settings.voice.meanvc2RepoPath,
    'pythonExecutable': settings.voice.meanvc2PythonExecutable,
    'model': settings.voice.meanvc2Model,
  });

  (engineSettings['beatrice'] ??= {}).addAll({
    'vstPath': settings.voice.beatriceVstPath,
    'modelPath': settings.voice.beatriceModelPath,
    'pythonExecutable': settings.voice.beatricePythonExecutable,
    'voiceIndex': settings.voice.beatriceVoice,
    'averageSourcePitch': settings.voice.beatriceSourcePitch,
    'formantShift': settings.voice.beatriceFormantShift,
    'pitchOffset': settings.voice.beatricePitchOffset,
    'outputGainDb': settings.voice.beatriceOutputGainDb,
  });

  (engineSettings['realtime_effects'] ??= {})['effect'] = settings.voice.effect;

  return PipelineConfig(
    motionTrackerId: base.motionTrackerId,
    avatarEngineId: settings.video.avatarEngineId ?? base.avatarEngineId,
    lipSyncEngineId: base.lipSyncEngineId,
    voiceEngineId: voiceEngineIdFor(settings.voice.mode),
    virtualCameraProviderId: base.virtualCameraProviderId,
    virtualMicrophoneProviderId: settings.audio.virtualMicrophoneProviderId,
    engineSettings: engineSettings,
  );
}
