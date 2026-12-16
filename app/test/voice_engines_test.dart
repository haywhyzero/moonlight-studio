import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/audio_frame.dart';
import 'package:moonlight_studio/domain/models/engine_capabilities.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/engines/voice/beatrice/beatrice_voice_engine.dart';
import 'package:moonlight_studio/engines/voice/mean_vc2/mean_vc2_voice_engine.dart';
import 'package:moonlight_studio/engines/voice/mock/mock_voice_engine.dart';
import 'package:moonlight_studio/engines/voice/passthrough/passthrough_voice_engine.dart';
import 'package:moonlight_studio/engines/voice/realtime_effects/realtime_voice_effect_engine.dart';
import 'package:moonlight_studio/engines/voice/seed_vc/seed_vc_voice_engine.dart';

AudioFrame _frame() => AudioFrame(
      samples: Float32List.fromList([0.1, -0.1, 0.25, -0.25]),
      sampleRate: 48000,
      channels: 1,
      timestamp: DateTime.utc(2026, 1, 1),
    );

void main() {
  group('PassthroughVoiceEngine', () {
    test('returns the exact microphone frame unchanged', () async {
      final engine = PassthroughVoiceEngine();
      await engine.initialize(const EngineConfig());

      final input = _frame();
      final output = await engine.process(input);

      expect(identical(output, input), isTrue);
      expect(output.samples, input.samples);
      expect(output.sampleRate, 48000);
      expect(engine.capabilities.requiresReferenceAudio, isFalse);
    });
  });

  group('SeedVcVoiceEngine', () {
    test('refuses to start without a reference recording', () async {
      final engine = SeedVcVoiceEngine();
      await expectLater(
        engine.initialize(const EngineConfig()),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('reference recording'),
          ),
        ),
      );
    });

    test('reports a missing reference file with its path', () async {
      final engine = SeedVcVoiceEngine();
      const missing = r'C:\definitely\not\here\voice.wav';

      await expectLater(
        engine.initialize(const EngineConfig({
          'referenceAudioPath': missing,
        })),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('could not be found'), contains(missing)),
          ),
        ),
      );
    });
  });

  group('MeanVc2VoiceEngine', () {
    test('refuses to start without a reference recording', () async {
      final engine = MeanVc2VoiceEngine();
      await expectLater(
        engine.initialize(const EngineConfig()),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('reference recording'),
          ),
        ),
      );
    });

    test('refuses to start without a MeanVC2 checkout', () async {
      final temp = Directory.systemTemp.createTempSync('meanvc2-test');
      addTearDown(() => temp.deleteSync(recursive: true));
      final reference = File('${temp.path}${Platform.pathSeparator}ref.wav')
        ..writeAsBytesSync(const [0, 0, 0, 0]);

      final engine = MeanVc2VoiceEngine(enginesRoot: temp);
      await expectLater(
        engine.initialize(
          EngineConfig({'referenceAudioPath': reference.path}),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('not installed'),
          ),
        ),
      );
    });

    test('rejects an unknown model before starting the worker', () async {
      final temp = Directory.systemTemp.createTempSync('meanvc2-test');
      addTearDown(() => temp.deleteSync(recursive: true));
      final reference = File('${temp.path}${Platform.pathSeparator}ref.wav')
        ..writeAsBytesSync(const [0, 0, 0, 0]);

      final engine = MeanVc2VoiceEngine(enginesRoot: temp);
      await expectLater(
        engine.initialize(
          EngineConfig({
            'referenceAudioPath': reference.path,
            'meanvc2RepoPath': temp.path,
            'model': '200ms',
          }),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('Unsupported MeanVC2 model'), contains('200ms')),
          ),
        ),
      );
    });
  });

  group('BeatriceVoiceEngine', () {
    test('refuses to start without the official VST3', () async {
    final temp = Directory.systemTemp.createTempSync('beatrice-test');
    addTearDown(() => temp.deleteSync(recursive: true));
      final engine = BeatriceVoiceEngine(enginesRoot: temp);
      await expectLater(
        engine.initialize(const EngineConfig()),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('VST3'),
          ),
        ),
      );
    });

    test('refuses to start without a model pack', () async {
      final temp = Directory.systemTemp.createTempSync('beatrice-test');
      addTearDown(() => temp.deleteSync(recursive: true));
      final vst = File('${temp.path}${Platform.pathSeparator}Beatrice.vst3')
        ..writeAsBytesSync(const [0, 0, 0, 0]);

      final engine = BeatriceVoiceEngine(enginesRoot: temp);
      await expectLater(
        engine.initialize(EngineConfig({'vstPath': vst.path})),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('model pack'),
          ),
        ),
      );
    });

    test('reports missing prerequisites without starting a worker', () async {
      final engine = BeatriceVoiceEngine();
      final status = await engine.checkStatus(
        const EngineConfig({
          'pythonExecutable': r'C:\definitely\not\here\python.exe',
        }),
      );

      expect(status.isAvailable, isFalse);
      expect(status.summary, contains('not ready'));
    });
  });

  group('Voice engine metadata', () {
    test('passthrough declares a passthrough model and CPU availability',
        () async {
      final engine = PassthroughVoiceEngine();

      expect(engine.capabilities.modelKind, VoiceModelKind.passthrough);
      expect(engine.capabilities.supportsCpu, isTrue);
      expect(engine.capabilities.supportsGpu, isFalse);
      expect(
        (await engine.checkStatus(const EngineConfig())).isAvailable,
        isTrue,
      );
    });

    test('DSP declares an effect, never a cloning model', () async {
      final engine = RealtimeVoiceEffectEngine();

      expect(engine.capabilities.modelKind, VoiceModelKind.effect);
      expect(engine.capabilities.requiresReferenceAudio, isFalse);
      expect(
        (await engine.checkStatus(const EngineConfig())).isAvailable,
        isTrue,
      );
    });

    test('Seed-VC declares zero-shot reference conversion', () {
      final engine = SeedVcVoiceEngine();

      expect(
        engine.capabilities.modelKind,
        VoiceModelKind.zeroShotReference,
      );
      expect(engine.capabilities.requiresReferenceAudio, isTrue);
      expect(engine.capabilities.supportsGpu, isTrue);
      expect(engine.capabilities.supportsCpu, isTrue);
    });

    test('MeanVC2 declares zero-shot reference conversion on CPU only', () {
      final engine = MeanVc2VoiceEngine();

      expect(
        engine.capabilities.modelKind,
        VoiceModelKind.zeroShotReference,
      );
      expect(engine.capabilities.requiresReferenceAudio, isTrue);
      expect(engine.capabilities.supportsCpu, isTrue);
      expect(engine.capabilities.supportsGpu, isFalse);
      expect(engine.capabilities.isRealtime, isTrue);
    });

    test('Beatrice declares a prepared model and needs no reference', () {
      final engine = BeatriceVoiceEngine();

      expect(engine.capabilities.modelKind, VoiceModelKind.preparedModel);
      expect(engine.capabilities.requiresReferenceAudio, isFalse);
      expect(engine.capabilities.supportsCpu, isTrue);
      expect(engine.capabilities.supportsGpu, isFalse);
      expect(engine.capabilities.isRealtime, isTrue);
    });

    test('mock engine is available so tests never depend on a worker',
        () async {
      final engine = MockVoiceEngine();

      expect(engine.capabilities.modelKind, VoiceModelKind.passthrough);
      expect(
        (await engine.checkStatus(const EngineConfig())).isAvailable,
        isTrue,
      );
    });
  });
}
