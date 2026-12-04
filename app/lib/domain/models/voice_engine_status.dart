/// Availability of a voice engine on the current machine.
///
/// This is deliberately separate from [VoiceEngineCapabilities]: capabilities
/// are static ("this engine supports CPU"), while availability depends on the
/// user's checkout, Python environment, model files, and device. Checking it
/// must be cheap and must never start a worker or load a model on the audio
/// path.
enum VoiceEngineAvailability {
  /// The prerequisites were found (or the engine needs none).
  available,

  /// Something the engine needs is missing or unusable.
  unavailable,

  /// The engine does not implement a probe, so the UI must not claim either
  /// way. This is the honest default for a new engine.
  unknown,
}

class VoiceEngineStatus {
  final VoiceEngineAvailability availability;
  final String summary;
  final List<String> details;

  const VoiceEngineStatus({
    required this.availability,
    required this.summary,
    this.details = const [],
  });

  const VoiceEngineStatus.available([
    this.summary = 'Ready',
    this.details = const [],
  ]) : availability = VoiceEngineAvailability.available;

  const VoiceEngineStatus.unavailable(
    this.summary, [
    this.details = const [],
  ]) : availability = VoiceEngineAvailability.unavailable;

  const VoiceEngineStatus.unknown([
    this.summary = 'Availability not checked',
    this.details = const [],
  ]) : availability = VoiceEngineAvailability.unknown;

  bool get isAvailable => availability == VoiceEngineAvailability.available;
}
