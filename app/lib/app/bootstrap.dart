import '../domain/services/engine_registry.dart';
import '../engines/motion/onnx/onnx_motion_tracker.dart';
import '../engines/motion/mock/mock_motion_tracker.dart';
import '../engines/avatar/mock/mock_avatar_engine.dart';
import '../engines/avatar/live_portrait/live_portrait_engine.dart';
import '../engines/avatar/inswapper/inswapper_engine.dart';
import '../engines/avatar/joyai/joyai_avatar_engine.dart';
import '../engines/lipsync/mock/mock_lipsync_engine.dart';
import '../engines/lipsync/musetalk/musetalk_engine.dart';
import '../engines/lipsync/wav2lip/wav2lip_engine.dart';
import '../engines/voice/mock/mock_voice_engine.dart';
import '../engines/voice/passthrough/passthrough_voice_engine.dart';
import '../engines/voice/realtime_effects/realtime_voice_effect_engine.dart';
import '../engines/voice/seed_vc/seed_vc_voice_engine.dart';
import '../engines/voice/mean_vc2/mean_vc2_voice_engine.dart';
import '../engines/voice/beatrice/beatrice_voice_engine.dart';
import '../infrastructure/virtual_camera/moonlight_virtual_camera_provider.dart';
import '../infrastructure/virtual_camera/obs_virtual_camera_provider.dart';
import '../infrastructure/virtual_microphone/virtual_audio_cable_provider.dart';

/// The ONE place every engine gets registered. Adding a new engine means
/// adding one line here — see docs/adding-an-engine.md. No other file in
/// the app should ever construct an engine directly.
EngineRegistry buildEngineRegistry() {
  final registry = EngineRegistry();

  registry.registerMotionTracker(OnnxMotionTracker());
  registry.registerMotionTracker(MockMotionTracker());

  registry.registerAvatarEngine(MockAvatarEngine());
  registry.registerAvatarEngine(LivePortraitEngine());
  registry.registerAvatarEngine(InSwapperEngine());
  registry.registerAvatarEngine(JoyAiAvatarEngine());
  // Instant Mirror: same protocol/transport, mirror mode forced.
  registry.registerAvatarEngine(JoyAiAvatarEngine(mirror: true));

  registry.registerLipSyncEngine(MockLipSyncEngine());
  registry.registerLipSyncEngine(MuseTalkEngine());
  registry.registerLipSyncEngine(Wav2LipEngine());

  registry.registerVoiceEngine(MockVoiceEngine());
  registry.registerVoiceEngine(PassthroughVoiceEngine());
  registry.registerVoiceEngine(RealtimeVoiceEffectEngine());
  registry.registerVoiceEngine(SeedVcVoiceEngine());
  registry.registerVoiceEngine(MeanVc2VoiceEngine());
  registry.registerVoiceEngine(BeatriceVoiceEngine());

  registry.registerVirtualCamera(MoonlightVirtualCameraProvider());
  registry.registerVirtualCamera(ObsVirtualCameraProvider());
  registry.registerVirtualMicrophone(VirtualAudioCableProvider());

  return registry;
}
