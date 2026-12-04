import '../../../domain/interfaces/voice_engine.dart';
import '../../../domain/interfaces/voice_engine_probe.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/voice_engine_status.dart';

class MockVoiceEngine implements VoiceEngine, VoiceEngineProbe {
  @override
  String get id => 'mock_voice';
  @override
  String get name => 'Mock Voice (passthrough)';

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
      const VoiceEngineStatus.available('Mock voice engine is available.');

  @override
  Future<void> initialize(EngineConfig config) async {}

  @override
  Future<AudioFrame> process(AudioFrame input) async => input;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}
