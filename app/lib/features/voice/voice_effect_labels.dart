/// Human-readable labels for the persisted `VoiceEffectType` names.
///
/// The keys must stay in sync with `VoiceEffectType` in
/// `engines/voice/realtime_effects/realtime_voice_effect_engine.dart`: the enum
/// name is what settings store, so changing a key breaks saved profiles.
const Map<String, String> voiceEffectLabels = {
  'none': 'None (clean)',
  'pitchUp': 'Pitch up',
  'pitchDown': 'Pitch down',
  'robot': 'Robot',
  'radio': 'Radio',
  'echo': 'Echo',
  'rain': 'Rain ambience',
  'crowd': 'Crowd ambience',
  'wind': 'Wind ambience',
};

String voiceEffectLabel(String effect) => voiceEffectLabels[effect] ?? effect;
