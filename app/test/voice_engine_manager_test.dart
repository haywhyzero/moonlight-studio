import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/interfaces/voice_engine.dart';
import 'package:moonlight_studio/domain/models/audio_frame.dart';
import 'package:moonlight_studio/domain/models/engine_capabilities.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/domain/pipeline/voice_engine_manager.dart';

AudioFrame _frame() => AudioFrame(
      samples: Float32List.fromList([0.1, -0.1, 0.25, -0.25]),
      sampleRate: 48000,
      channels: 1,
      timestamp: DateTime.utc(2026, 1, 1),
    );

class _TestVoiceEngine implements VoiceEngine {
  _TestVoiceEngine({this.failInitialize = false, this.failProcess = false});

  final bool failInitialize;
  final bool failProcess;

  int initializeCalls = 0;
  int processCalls = 0;
  int stopCalls = 0;
  int disposeCalls = 0;

  @override
  String get id => 'test_voice';

  @override
  String get name => 'Test voice';

  @override
  VoiceEngineCapabilities get capabilities => const VoiceEngineCapabilities(
        isRealtime: true,
        requiresReferenceAudio: false,
        recommendedSampleRate: 48000,
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    initializeCalls++;
    if (failInitialize) throw StateError('model missing');
  }

  @override
  Future<AudioFrame> process(AudioFrame input) async {
    processCalls++;
    if (failProcess) throw StateError('worker died');
    return AudioFrame(
      samples: Float32List(input.samples.length),
      sampleRate: input.sampleRate,
      channels: input.channels,
      timestamp: input.timestamp,
    );
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

void main() {
  group('VoiceEngineManager', () {
    test('starts exactly one engine and clears the warning', () async {
      final manager = VoiceEngineManager();
      final engine = _TestVoiceEngine();

      final result = await manager.start(engine, const EngineConfig());

      expect(result.started, isTrue);
      expect(result.warning, isNull);
      expect(manager.engine, same(engine));
      expect(manager.isProcessing, isTrue);
      expect(manager.warning, isNull);
      expect(engine.initializeCalls, 1);
    });

    test('refuses a second engine instead of silently switching', () async {
      final manager = VoiceEngineManager();
      await manager.start(_TestVoiceEngine(), const EngineConfig());

      await expectLater(
        manager.start(_TestVoiceEngine(), const EngineConfig()),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('already active'),
          ),
        ),
      );
    });

    test('start failure disposes the engine and keeps passthrough available',
        () async {
      final manager = VoiceEngineManager();
      final engine = _TestVoiceEngine(failInitialize: true);

      final result = await manager.start(engine, const EngineConfig());

      expect(result.started, isFalse);
      expect(result.warning, contains('Voice conversion unavailable'));
      expect(result.warning, contains('model missing'));
      expect(manager.engine, isNull);
      expect(manager.isProcessing, isFalse);
      expect(manager.warning, result.warning);
      expect(engine.disposeCalls, 1);

      final input = _frame();
      final processed = await manager.process(input);
      expect(identical(processed.frame, input), isTrue);
    });

    test('process failure returns the raw frame and stops calling the engine',
        () async {
      final manager = VoiceEngineManager();
      final engine = _TestVoiceEngine(failProcess: true);
      await manager.start(engine, const EngineConfig());

      final input = _frame();
      final first = await manager.process(input);

      expect(identical(first.frame, input), isTrue);
      expect(first.degraded, isTrue);
      expect(first.warning, contains('Voice conversion stopped'));
      expect(first.warning, contains('worker died'));
      expect(first.detail, isNotNull);
      expect(manager.warning, first.warning);
      expect(manager.isProcessing, isFalse);
      expect(manager.engine, same(engine));

      final second = await manager.process(input);
      expect(second.degraded, isFalse);
      expect(identical(second.frame, input), isTrue);
      expect(engine.processCalls, 1);
    });

    test('a failed engine is still stopped and disposed at teardown', () async {
      final manager = VoiceEngineManager();
      final engine = _TestVoiceEngine(failProcess: true);
      await manager.start(engine, const EngineConfig());
      await manager.process(_frame());

      await manager.stop();
      await manager.dispose();
      await manager.dispose();

      expect(engine.stopCalls, 1);
      expect(engine.disposeCalls, 1);
      expect(manager.engine, isNull);
    });

    test('successful processing returns the engine frame unchanged', () async {
      final manager = VoiceEngineManager();
      final engine = _TestVoiceEngine();
      await manager.start(engine, const EngineConfig());

      final output = await manager.process(_frame());

      expect(output.degraded, isFalse);
      expect(output.frame.samples.every((sample) => sample == 0), isTrue);
      expect(engine.processCalls, 1);
    });
  });
}
