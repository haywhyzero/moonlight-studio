/// How an avatar engine gets the motion it needs.
///
/// The pipeline starts the motion tracker only when the selected engine
/// declares a non-[none] input. Engines that derive pose/expression from the
/// camera frame themselves must declare [none] — otherwise we spawn a second
/// face-analysis process for data the engine never reads.
enum MotionInput {
  /// The engine does not consume tracked motion at all.
  none,

  /// The engine consumes tracked 2D landmarks (and may use head pose).
  landmarks,

  /// The engine only consumes coarse head pose angles.
  headPose,
}

/// Reported by every AvatarEngine so the Studio/PerformanceManager can pick
/// an appropriate pipeline without knowing the concrete engine type.
class AvatarEngineCapabilities {
  final bool supportsGpu;
  final bool supportsCpu;
  final bool supportsMotionTransfer;
  final bool supportsIdentitySwap;
  final bool supportsAudioDrivenLipSync;
  final bool supportsRealtime;
  final MotionInput motionInput;
  final int recommendedWidth;
  final int recommendedHeight;
  final int recommendedFps;
  final int minimumMemoryMb;

  const AvatarEngineCapabilities({
    required this.supportsGpu,
    required this.supportsCpu,
    required this.supportsMotionTransfer,
    this.supportsIdentitySwap = false,
    required this.supportsAudioDrivenLipSync,
    required this.supportsRealtime,
    this.motionInput = MotionInput.landmarks,
    required this.recommendedWidth,
    required this.recommendedHeight,
    required this.recommendedFps,
    required this.minimumMemoryMb,
  });
}

class LipSyncCapabilities {
  final bool supportsGpu;
  final bool supportsCpu;
  final bool supportsRealtime;
  final int recommendedFps;
  final int minimumMemoryMb;

  const LipSyncCapabilities({
    required this.supportsGpu,
    required this.supportsCpu,
    required this.supportsRealtime,
    required this.recommendedFps,
    required this.minimumMemoryMb,
  });
}

/// What a voice engine does to the microphone signal.
///
/// This is static metadata, not a runtime state. Availability is reported
/// separately by a [VoiceEngineProbe] so the UI never has to start a worker or
/// load a model just to describe an engine.
enum VoiceModelKind {
  /// No declaration yet. Existing/third-party engines default to this so a
  /// missing field cannot accidentally claim "AI voice cloning".
  unspecified,

  /// Raw microphone, routed through the same virtual-microphone path.
  passthrough,

  /// Signal processing (pitch, robot, radio, echo, ambience). Never cloning.
  effect,

  /// Converts the live microphone using a reference recording (Seed-VC,
  /// MeanVC2). The reference is a local file; nothing is trained per user.
  zeroShotReference,

  /// Plays a previously trained/prepared model (no reference recording is
  /// needed at run time). Beatrice 2's official model packs use this kind.
  preparedModel,
}

class VoiceEngineCapabilities {
  final bool isRealtime;
  final bool requiresReferenceAudio;
  final int recommendedSampleRate;

  /// Whether the engine is expected to run on CPU, GPU, or both. These are
  /// expectations for the UI and documentation; a probe result is the source
  /// of truth for whether this machine can actually run it.
  final bool supportsCpu;
  final bool supportsGpu;
  final VoiceModelKind modelKind;

  const VoiceEngineCapabilities({
    required this.isRealtime,
    required this.requiresReferenceAudio,
    required this.recommendedSampleRate,
    this.supportsCpu = true,
    this.supportsGpu = false,
    this.modelKind = VoiceModelKind.unspecified,
  });
}
