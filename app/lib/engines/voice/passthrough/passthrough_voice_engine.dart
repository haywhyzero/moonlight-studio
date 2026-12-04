import '../../../domain/interfaces/voice_engine.dart';
import '../../../domain/interfaces/voice_engine_probe.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/voice_engine_status.dart';

/// Raw microphone passthrough.
///
/// This exists as a real engine (rather than a null check) so "Original voice"
/// is an explicit, selectable choice that is still routed through the same
/// virtual-microphone path as converted audio. It is not an effect and not a
/// voice model.
class PassthroughVoiceEngine implements VoiceEngine, VoiceEngineProbe {
  static const String engineId = 'passthrough';

  @override
  String get id => engineId;

  @override
  String get name => 'Original voice (no processing)';

  @override
  VoiceEngineCapabilities get capabilities => const VoiceEngineCapabilities(
        isRealtime: true,
        requiresReferenceAudio: false,
        recommendedSampleRate: 48000,
        supportsCpu: true,
        supportsGpu: false,
        modelKind: VoiceModelKind.passthrough,
      );

  @override
  Future<VoiceEngineStatus> checkStatus(EngineConfig config) async =>
      const VoiceEngineStatus.available(
        'Raw microphone passthrough is always available.',
      );

  @override
  Future<void> initialize(EngineConfig config) async {}

  @override
  Future<AudioFrame> process(AudioFrame input) async => input;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}
