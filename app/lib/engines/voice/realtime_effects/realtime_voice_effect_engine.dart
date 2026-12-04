import 'dart:math';
import 'dart:typed_data';
import '../../../domain/interfaces/voice_engine.dart';
import '../../../domain/interfaces/voice_engine_probe.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/voice_engine_status.dart';

enum VoiceEffectType {
  none,
  pitchUp,
  pitchDown,
  robot,
  radio,
  echo,
  rain,
  crowd,
  wind,
}

/// Pure-Dart, in-process DSP voice effects. No model files, no Python
/// worker, runs on anything. This is deliberately NOT voice cloning —
/// see docs/engines.md "Voice" section for why that distinction matters
/// for how this engine is presented in the UI.
///
/// The `rain`/`crowd`/`wind` entries synthesise a quiet ambience bed under
/// the voice. They are generated from noise, not sampled from recordings,
/// so the engine stays dependency-free; the UI labels them as ambience
/// rather than hiding them among the voice-changing effects.
class RealtimeVoiceEffectEngine implements VoiceEngine, VoiceEngineProbe {
  VoiceEffectType effect = VoiceEffectType.none;
  final List<double> _echoBuffer = [];

  // Ambience state. The noise generator is xorshift32 so output is
  // repeatable and cheap enough to run per sample at 48 kHz.
  int _noiseState = 0x9E3779B9;
  int _ambienceSample = 0;
  double _ambienceLow = 0;
  double _ambienceLow2 = 0;

  @override
  String get id => 'realtime_effects';
  @override
  String get name => 'Real-Time Voice Effects';

  @override
  VoiceEngineCapabilities get capabilities => const VoiceEngineCapabilities(
        isRealtime: true,
        requiresReferenceAudio: false,
        recommendedSampleRate: 48000,
        supportsCpu: true,
        supportsGpu: false,
        modelKind: VoiceModelKind.effect,
      );

  @override
  Future<VoiceEngineStatus> checkStatus(EngineConfig config) async =>
      const VoiceEngineStatus.available(
        'DSP voice effects run in-process and are always available.',
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    final effectName = config.getOr<String>('effect', 'none');
    effect = VoiceEffectType.values.firstWhere(
      (e) => e.name == effectName,
      orElse: () => throw ArgumentError.value(
        effectName,
        'effect',
        'Unsupported voice effect',
      ),
    );
    _resetAmbience();
    _echoBuffer.clear();
  }

  @override
  Future<AudioFrame> process(AudioFrame input) async {
    switch (effect) {
      case VoiceEffectType.none:
        return input;
      case VoiceEffectType.pitchUp:
        return _resamplePitch(input, 1.25);
      case VoiceEffectType.pitchDown:
        return _resamplePitch(input, 0.8);
      case VoiceEffectType.robot:
        return _ringModulate(input, 60);
      case VoiceEffectType.radio:
        return _bandLimitAndDistort(input);
      case VoiceEffectType.echo:
        return _addEcho(input);
      case VoiceEffectType.rain:
      case VoiceEffectType.crowd:
      case VoiceEffectType.wind:
        return _addAmbience(input, effect);
    }
  }

  /// Simple time-domain resample-based pitch shift. Cheap, real-time safe,
  /// noticeably changes pitch at the cost of some naturalness — a fair
  /// trade for v1. A phase-vocoder based shift can replace this later
  /// behind the same interface without touching the rest of the app.
  AudioFrame _resamplePitch(AudioFrame input, double factor) {
    final src = input.samples;
    final outLen = (src.length / factor).floor();
    final out = Float32List(outLen);
    for (var i = 0; i < outLen; i++) {
      final srcIndex = i * factor;
      final i0 = srcIndex.floor().clamp(0, src.length - 1);
      final i1 = (i0 + 1).clamp(0, src.length - 1);
      final frac = srcIndex - i0;
      out[i] = src[i0] * (1 - frac) + src[i1] * frac;
    }
    return AudioFrame(
      samples: out,
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  AudioFrame _ringModulate(AudioFrame input, double carrierHz) {
    final src = input.samples;
    final out = Float32List(src.length);
    for (var i = 0; i < src.length; i++) {
      final t = i / input.sampleRate;
      out[i] = (src[i] * sin(2 * pi * carrierHz * t)).clamp(-1.0, 1.0);
    }
    return AudioFrame(
      samples: out,
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  AudioFrame _bandLimitAndDistort(AudioFrame input) {
    final src = input.samples;
    final out = Float32List(src.length);
    double prev = 0;
    for (var i = 0; i < src.length; i++) {
      // crude one-pole high-pass + soft clip to emulate a radio/telephone tone
      final hp = src[i] - prev * 0.95;
      prev = src[i];
      out[i] = (hp * 2.2).clamp(-1.0, 1.0);
    }
    return AudioFrame(
      samples: out,
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  AudioFrame _addEcho(AudioFrame input) {
    final src = input.samples;
    final delaySamples = (input.sampleRate * 0.12).round();
    final out = Float32List(src.length);
    _echoBuffer.addAll(src);
    for (var i = 0; i < src.length; i++) {
      final delayed = (_echoBuffer.length - src.length + i - delaySamples);
      final echoVal = (delayed >= 0 && delayed < _echoBuffer.length)
          ? _echoBuffer[delayed] * 0.35
          : 0.0;
      out[i] = (src[i] + echoVal).clamp(-1.0, 1.0);
    }
    if (_echoBuffer.length > input.sampleRate * 2) {
      _echoBuffer.removeRange(
          0, _echoBuffer.length - (input.sampleRate * 2).round());
    }
    return AudioFrame(
      samples: out,
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  /// Mixes a synthesised ambience bed under the voice. The voice is kept at
  /// full level; the bed is intentionally quiet so speech stays intelligible.
  /// This is environment *sound*, not a change to the speaker's voice.
  AudioFrame _addAmbience(AudioFrame input, VoiceEffectType kind) {
    final src = input.samples;
    final out = Float32List(src.length);
    final sampleRate = input.sampleRate.toDouble();

    // One-pole cutoff plus output gain per ambience. Rain wants bright hiss,
    // crowd a mid-band murmur, wind a low rumble.
    final (lowCoeff, gain) = switch (kind) {
      VoiceEffectType.rain => (0.10, 0.16),
      VoiceEffectType.crowd => (0.09, 0.16),
      VoiceEffectType.wind => (0.02, 0.16),
      _ => (0.02, 0.0),
    };

    for (var i = 0; i < src.length; i++) {
      final white = _nextWhiteNoise();
      _ambienceLow += lowCoeff * (white - _ambienceLow);
      _ambienceLow2 += (lowCoeff * 0.35) * (_ambienceLow - _ambienceLow2);

      final seconds = (_ambienceSample + i) / sampleRate;
      final bed = switch (kind) {
        VoiceEffectType.rain =>
          (white - _ambienceLow) * (0.75 + 0.25 * sin(2 * pi * 0.09 * seconds)),
        VoiceEffectType.crowd => (_ambienceLow - _ambienceLow2) *
            (0.6 + 0.4 * sin(2 * pi * 0.4 * seconds)) *
            2.5,
        VoiceEffectType.wind =>
          _ambienceLow * (0.45 + 0.55 * sin(2 * pi * 0.12 * seconds)) * 6.0,
        _ => 0.0,
      };

      out[i] = (src[i] + bed * gain).clamp(-1.0, 1.0);
    }
    _ambienceSample += src.length;

    return AudioFrame(
      samples: out,
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  /// xorshift32 mapped to [-1, 1). Deterministic across runs, which keeps
  /// ambience tests stable and avoids importing `dart:math`'s Random.
  double _nextWhiteNoise() {
    var x = _noiseState;
    x ^= (x << 13) & 0xFFFFFFFF;
    x ^= x >> 17;
    x ^= (x << 5) & 0xFFFFFFFF;
    _noiseState = x & 0xFFFFFFFF;
    return (_noiseState / 0x80000000) - 1.0;
  }

  void _resetAmbience() {
    _noiseState = 0x9E3779B9;
    _ambienceSample = 0;
    _ambienceLow = 0;
    _ambienceLow2 = 0;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    _echoBuffer.clear();
    _resetAmbience();
  }
}
