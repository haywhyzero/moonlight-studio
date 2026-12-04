/// A selected reference recording for a voice-conversion engine.
/// Seed-VC integration and persistence are not yet wired into the pipeline.
class VoiceProfile {
  final String id;
  final String name;
  final String? referenceAudioPath;
  final String engineId;

  const VoiceProfile({
    required this.id,
    required this.name,
    required this.engineId,
    this.referenceAudioPath,
  });
}
