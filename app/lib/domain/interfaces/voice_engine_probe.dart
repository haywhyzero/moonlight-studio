import '../models/engine_config.dart';
import '../models/voice_engine_status.dart';

/// Optional contract for voice engines that can report whether their local
/// prerequisites are present.
///
/// Implementations must be cheap and side-effect free: check paths and run a
/// short import probe, but never start the worker or load model weights. The
/// UI calls this before Start; the audio path never does.
abstract class VoiceEngineProbe {
  Future<VoiceEngineStatus> checkStatus(EngineConfig config);
}
