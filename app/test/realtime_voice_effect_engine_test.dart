import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/audio_frame.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/engines/voice/realtime_effects/realtime_voice_effect_engine.dart';

AudioFrame _frame({double value = 0.4, int length = 48000}) => AudioFrame(
      samples: Float32List.fromList(List<double>.filled(length, value)),
      sampleRate: 48000,
      channels: 1,
      timestamp: DateTime.utc(2026, 1, 1),
    );

double _mean(Float32List samples) =>
    samples.reduce((a, b) => a + b) / samples.length;

double _rmsDifference(Float32List a, Float32List b) {
  var sum = 0.0;
  for (var i = 0; i < a.length; i++) {
    final diff = a[i] - b[i];
    sum += diff * diff;
  }
  return sqrt(sum / a.length);
}

void main() {
  group('RealtimeVoiceEffectEngine configuration', () {
    test('accepts each effect exposed by the engine', () async {
      final engine = RealtimeVoiceEffectEngine();

      for (final effect in VoiceEffectType.values) {
        await engine.initialize(EngineConfig({'effect': effect.name}));
        expect(engine.effect, effect);
      }

      await engine.dispose();
    });

    test('rejects unsupported effects instead of silently selecting none',
        () async {
      final engine = RealtimeVoiceEffectEngine();

      await expectLater(
        engine.initialize(const EngineConfig({'effect': 'underwater'})),
        throwsArgumentError,
      );
    });

    test('none returns the input frame untouched', () async {
      final engine = RealtimeVoiceEffectEngine();
      await engine.initialize(const EngineConfig({'effect': 'none'}));

      final input = _frame(length: 16);
      final output = await engine.process(input);

      expect(identical(output, input), isTrue);

      await engine.dispose();
    });
  });

  group('synthesised ambience effects', () {
    for (final effect in [
      VoiceEffectType.rain,
      VoiceEffectType.crowd,
      VoiceEffectType.wind,
    ]) {
      test('${effect.name} mixes a quiet bed under the voice', () async {
        final engine = RealtimeVoiceEffectEngine();
        await engine.initialize(EngineConfig({'effect': effect.name}));

        final input = _frame();
        final output = await engine.process(input);

        expect(output.samples.length, input.samples.length);
        expect(output.sampleRate, input.sampleRate);
        expect(output.channels, input.channels);

        // The voice level survives: a constant 0.4 input stays centred on 0.4.
        expect(_mean(output.samples), closeTo(0.4, 0.03));

        // The bed is present but quieter than the voice.
        final bedEnergy = _rmsDifference(output.samples, input.samples);
        expect(bedEnergy, greaterThan(1e-4));
        expect(bedEnergy, lessThan(0.2));

        // Nothing clips outside the normal float audio range.
        expect(output.samples.every((s) => s >= -1 && s <= 1), isTrue);

        await engine.dispose();
      });
    }

    test('a fresh engine reproduces the same ambience', () async {
      Future<Float32List> run() async {
        final engine = RealtimeVoiceEffectEngine();
        await engine.initialize(
          const EngineConfig({'effect': 'crowd'}),
        );
        final output = await engine.process(_frame(length: 2048));
        await engine.dispose();
        return output.samples;
      }

      expect(await run(), await run());
    });
  });
}
