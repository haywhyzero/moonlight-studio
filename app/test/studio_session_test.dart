import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/bootstrap.dart';
import 'package:moonlight_studio/domain/services/engine_registry.dart';
import 'package:moonlight_studio/domain/pipeline/pipeline_config.dart';
import 'package:moonlight_studio/domain/pipeline/pipeline_health.dart';
import 'package:moonlight_studio/domain/pipeline/studio_session.dart';
import 'package:moonlight_studio/domain/models/video_frame.dart';
import 'package:moonlight_studio/domain/models/audio_frame.dart';
import 'package:moonlight_studio/domain/models/motion_data.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/domain/models/avatar.dart';
import 'package:moonlight_studio/domain/models/engine_capabilities.dart';
import 'package:moonlight_studio/domain/interfaces/avatar_engine.dart';
import 'package:moonlight_studio/domain/interfaces/virtual_camera_provider.dart';
import 'package:moonlight_studio/domain/interfaces/virtual_microphone_provider.dart';
import 'package:moonlight_studio/engines/motion/mock/mock_motion_tracker.dart';
import 'package:moonlight_studio/engines/avatar/mock/mock_avatar_engine.dart';
import 'package:moonlight_studio/engines/voice/mock/mock_voice_engine.dart';
import 'package:moonlight_studio/engines/avatar/live_portrait/live_portrait_engine.dart';
import 'package:moonlight_studio/engines/avatar/inswapper/inswapper_engine.dart';

PipelineConfig _mockConfig({
  String virtualCameraProviderId = 'obs_virtual_camera',
  String virtualMicrophoneProviderId = 'virtual_audio_cable',
}) =>
    PipelineConfig(
      motionTrackerId: 'mock_motion',
      avatarEngineId: 'mock_avatar',
      voiceEngineId: 'mock_voice',
      virtualCameraProviderId: virtualCameraProviderId,
      virtualMicrophoneProviderId: virtualMicrophoneProviderId,
    );

EngineRegistry _mockRegistry({bool includeVirtualDevices = true}) {
  final r = EngineRegistry();
  r.registerMotionTracker(MockMotionTracker());
  r.registerAvatarEngine(MockAvatarEngine());
  r.registerVoiceEngine(MockVoiceEngine());
  if (includeVirtualDevices) {
    r.registerVirtualCamera(_TestVirtualCameraProvider());
    r.registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
  }
  return r;
}

void main() {
  test('LivePortrait metadata identifies experimental portrait animation', () {
    final engine = LivePortraitEngine();

    expect(engine.capabilities.supportsMotionTransfer, isTrue);
    expect(engine.capabilities.supportsRealtime, isFalse);
    expect(engine.capabilities.motionInput, MotionInput.none);
    expect(engine.name, contains('Portrait Animation'));
    expect(engine.name, contains('Experimental'));
  });

  group('StudioSession', () {
    test('registers the ONNX identity face-swap engine', () {
      final engine = buildEngineRegistry().getAvatarEngine('inswapper_onnx');

      expect(engine, isA<InSwapperEngine>());
      expect(engine!.capabilities.supportsIdentitySwap, isTrue);
      expect(engine.capabilities.supportsMotionTransfer, isFalse);
    });

    test('face-swap engine requires local model paths', () async {
      // Pin explicit missing paths: the real models may be present on a
      // developer machine, which would otherwise spawn the worker instead.
      await expectLater(
        InSwapperEngine().initialize(const EngineConfig({
          'swapperModelPath': 'test/missing/inswapper.onnx',
          'recognitionModelPath': 'test/missing/recognition.onnx',
        })),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('compatible face-swap ONNX model'),
          ),
        ),
      );
    });

    test('identity swap does not require the separate motion tracker',
        () async {
      final camera = _TestVirtualCameraProvider();
      final microphone = _TestVirtualMicrophoneProvider();
      final config = _mockConfig().copyWith(avatarEngineId: 'identity_test');
      final registry = EngineRegistry()
        ..registerAvatarEngine(_TestIdentitySwapEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(camera)
        ..registerVirtualMicrophone(microphone);
      final session = StudioSession(registry: registry, config: config);

      await session.start(avatarImagePath: 'identity.png');
      await session.processVideoFrame(VideoFrame(
        bytes: Uint8List(4),
        width: 1,
        height: 1,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      ));

      expect(session.isRunning, isTrue);
      await session.stop();
    });

    test('development defaults select registered engines', () {
      final config = PipelineConfig.developmentDefault();
      final registry = buildEngineRegistry();

      expect(registry.getMotionTracker(config.motionTrackerId), isNotNull);
      expect(registry.getAvatarEngine(config.avatarEngineId), isNotNull);
      expect(config.motionTrackerId, 'onnx_face_tracker');
      expect(config.avatarEngineId, 'mock_avatar');
      // No hardcoded model paths: the InSwapper engine resolves the managed
      // `%LOCALAPPDATA%\Moonlight Studio\engines\inswapper` folder itself, so
      // a downloaded model is found instead of a stale `models/faceswap` path.
      expect(config.engineSettings['inswapper_onnx'], isNull);
    });

    test('starts and stops using only mock engines', () async {
      final session = StudioSession(
        registry: _mockRegistry(),
        config: _mockConfig(),
      );
      await session.start();
      expect(session.isRunning, isTrue);
      await session.stop();
      expect(session.isRunning, isFalse);
    });

    test('reports a degraded camera without stopping the pipeline', () async {
      final camera = _TestVirtualCameraProvider()
        ..unavailable = 'The camera device is not installed.';
      final registry = EngineRegistry()
        ..registerMotionTracker(MockMotionTracker())
        ..registerAvatarEngine(MockAvatarEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(camera)
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final session = StudioSession(registry: registry, config: _mockConfig());

      await session.start();
      expect(session.health.level, PipelineHealthLevel.degraded);
      expect(session.health.stage, 'virtual camera');

      await session.processVideoFrame(VideoFrame(
        bytes: Uint8List(4),
        width: 1,
        height: 1,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      ));
      expect(camera.publishedFrames, 1);
      // Processing a frame must not wipe the camera setup warning.
      expect(session.health.level, PipelineHealthLevel.degraded);
      expect(session.health.stage, 'virtual camera');

      // Clearing an unrelated capture warning must also not hide it.
      session.reportCaptureWarning('capture fell behind');
      expect(session.health.stage, 'camera capture');
      session.reportCaptureWarning(null);
      expect(session.health.level, PipelineHealthLevel.degraded);
      expect(session.health.stage, 'virtual camera');

      await session.stop();
    });

    test('reports a missing virtual microphone without stopping the camera',
        () async {
      final camera = _TestVirtualCameraProvider();
      final microphone = _FailingVirtualMicrophoneProvider();
      final registry = EngineRegistry()
        ..registerMotionTracker(MockMotionTracker())
        ..registerAvatarEngine(MockAvatarEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(camera)
        ..registerVirtualMicrophone(microphone);
      final session = StudioSession(registry: registry, config: _mockConfig());

      await session.start();
      expect(session.isRunning, isTrue);
      expect(session.health.level, PipelineHealthLevel.degraded);
      expect(session.health.stage, 'virtual microphone');

      await session.processVideoFrame(VideoFrame(
        bytes: Uint8List(4),
        width: 1,
        height: 1,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      ));
      expect(camera.publishedFrames, 1);
      expect(microphone.pushedAudioFrames, 0);
      // A published frame must not clear the missing audio cable warning.
      expect(session.health.level, PipelineHealthLevel.degraded);
      expect(session.health.stage, 'virtual microphone');

      await session.stop();
      await session.dispose();
    });

    test('throws a clear error if a configured engine id is not registered',
        () {
      final session = StudioSession(
        registry: EngineRegistry(), // nothing registered
        config: _mockConfig(),
      );
      expect(() => session.start(), throwsA(isA<StateError>()));
    });

    test('rejects unregistered configured virtual-device providers', () async {
      final session = StudioSession(
        registry: _mockRegistry(includeVirtualDevices: false),
        config: _mockConfig(
          virtualCameraProviderId: 'missing_camera',
          virtualMicrophoneProviderId: 'missing_microphone',
        ),
      );

      await expectLater(
        session.start(),
        throwsA(
          isA<StateError>()
              .having((error) => error.message, 'message',
                  contains('missing_camera'))
              .having((error) => error.message, 'message',
                  contains('missing_microphone')),
        ),
      );
      await session.dispose();
    });

    test('reports cleanup failures after attempting remaining disposals',
        () async {
      final avatar = _FailingDisposeAvatarEngine();
      final camera = _TestVirtualCameraProvider();
      final microphone = _TestVirtualMicrophoneProvider();
      final registry = EngineRegistry()
        ..registerMotionTracker(MockMotionTracker())
        ..registerAvatarEngine(avatar)
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(camera)
        ..registerVirtualMicrophone(microphone);
      final session = StudioSession(registry: registry, config: _mockConfig());

      await session.start();
      await expectLater(
        session.stop(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('avatar dispose failed'),
          ),
        ),
      );

      expect(camera.disposed, isTrue);
      expect(microphone.disposed, isTrue);
      await session.dispose();
    });

    test('does not publish an in-flight frame after the session stops',
        () async {
      final motion = _BlockingMotionTracker();
      final camera = _TestVirtualCameraProvider();
      final registry = EngineRegistry()
        ..registerMotionTracker(motion)
        // MockAvatarEngine declares MotionInput.none, so the tracker would be
        // skipped; use an engine that actually consumes landmarks.
        ..registerAvatarEngine(_InitTrackingAvatarEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(camera)
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final session = StudioSession(registry: registry, config: _mockConfig());
      await session.start();

      final frameFuture = session.processVideoFrame(VideoFrame(
        bytes: Uint8List.fromList(_tinyBmp()),
        width: 2,
        height: 2,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      ));
      await motion.entered.future;
      await session.stop();
      motion.result.complete(MotionData(timestamp: DateTime.now()));
      await frameFuture;

      expect(camera.publishedFrames, 0);
      await session.dispose();
    });

    test('processVideoFrame emits a frame on the preview stream', () async {
      final session = StudioSession(
        registry: _mockRegistry(),
        config: _mockConfig(),
      );
      await session.start();

      final frames = <VideoFrame>[];
      final sub = session.previewController.stream.listen(frames.add);

      // Content doesn't matter here — the compositor is currently not in
      // this path (see StudioSession's doc comment), so processVideoFrame
      // just needs any frame to pass through to the preview stream.
      final ubmp = Uint8List.fromList(_tinyBmp());
      await session.processVideoFrame(VideoFrame(
        bytes: ubmp,
        width: 2,
        height: 2,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      ));

      await Future.delayed(const Duration(milliseconds: 10));
      expect(frames, isNotEmpty);
      await sub.cancel();
      await session.stop();
    });
    test('start() actually initializes every engine, not just virtual devices',
        () async {
      // Regression test: an earlier version called initialize() on the
      // virtual camera/mic but never on the motion tracker, avatar, or
      // voice engine — meaning worker-backed engines (LivePortrait,
      // MuseTalk, Wav2Lip) never actually spawned their
      // Python process or opened an IPC connection, regardless of
      // whether weights were installed. This pins the fix.
      final motion = _InitTrackingMotionTracker();
      final avatar = _InitTrackingAvatarEngine();
      final voice = _InitTrackingVoiceEngine();
      final registry = EngineRegistry()
        ..registerMotionTracker(motion)
        ..registerAvatarEngine(avatar)
        ..registerVoiceEngine(voice)
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());

      final session = StudioSession(registry: registry, config: _mockConfig());
      await session.start();

      expect(motion.initialized, isTrue);
      expect(avatar.initialized, isTrue);
      expect(voice.initialized, isTrue);

      await session.stop();
    });

    test('a voice engine that fails at start keeps raw passthrough alive',
        () async {
      final voice = _FailingVoiceEngine(failStart: true);
      final registry = EngineRegistry()
        ..registerMotionTracker(MockMotionTracker())
        ..registerAvatarEngine(MockAvatarEngine())
        ..registerVoiceEngine(voice)
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final session = StudioSession(registry: registry, config: _mockConfig());

      await session.start();

      final input = AudioFrame(
        samples: Float32List.fromList([0.2, -0.2]),
        sampleRate: 48000,
        channels: 1,
        timestamp: DateTime.utc(2026, 1, 1),
      );
      final output = await session.processAudioFrame(input);

      expect(identical(output, input), isTrue);
      expect(session.audioDegraded, isTrue);
      expect(session.audioWarning, contains('Voice conversion unavailable'));
      expect(voice.disposeCalls, 1);

      await session.stop();
    });

    test('a voice engine that fails mid-run degrades to raw passthrough',
        () async {
      final voice = _FailingVoiceEngine();
      final registry = EngineRegistry()
        ..registerMotionTracker(MockMotionTracker())
        ..registerAvatarEngine(MockAvatarEngine())
        ..registerVoiceEngine(voice)
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final session = StudioSession(registry: registry, config: _mockConfig());
      await session.start();

      final input = AudioFrame(
        samples: Float32List.fromList([0.2, -0.2]),
        sampleRate: 48000,
        channels: 1,
        timestamp: DateTime.utc(2026, 1, 1),
      );
      final output = await session.processAudioFrame(input);

      expect(identical(output, input), isTrue);
      expect(session.audioDegraded, isTrue);
      expect(session.audioWarning, contains('Voice conversion stopped'));
      expect(session.health.level, PipelineHealthLevel.degraded);

      await session.stop();
      // The failed engine is still torn down, so its worker cannot leak.
      expect(voice.disposeCalls, 1);
    });

    test('does not start or warm up a tracker when the avatar declares none',
        () async {
      final motion = _WarmUpTrackingMotionTracker();
      final registry = EngineRegistry()
        ..registerMotionTracker(motion)
        ..registerAvatarEngine(MockAvatarEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final session = StudioSession(registry: registry, config: _mockConfig());

      await session.start();

      expect(motion.initialized, isFalse);
      expect(motion.warmedUp, isFalse);
      await session.stop();
    });

    test('warms up the tracker during start, before the first camera frame',
        () async {
      final motion = _WarmUpTrackingMotionTracker();
      final registry = EngineRegistry()
        ..registerMotionTracker(motion)
        ..registerAvatarEngine(_InitTrackingAvatarEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final session = StudioSession(registry: registry, config: _mockConfig());

      await session.start();

      expect(motion.warmedUp, isTrue);
      await session.stop();
    });

    test('surfaces engine failures and recovery through pipeline health',
        () async {
      final avatar = _FailOnceAvatarEngine();
      final registry = EngineRegistry()
        ..registerAvatarEngine(avatar)
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final config = _mockConfig().copyWith(avatarEngineId: 'fail_once');
      final session = StudioSession(registry: registry, config: config);

      await session.start();
      final frame = VideoFrame(
        bytes: Uint8List.fromList(_tinyBmp()),
        width: 2,
        height: 2,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      );

      await expectLater(
        session.processVideoFrame(frame),
        throwsA(isA<StateError>()),
      );
      expect(session.health.level, PipelineHealthLevel.failed);
      expect(session.health.stage, 'avatar engine');

      await session.processVideoFrame(frame);
      expect(session.health.level, PipelineHealthLevel.ok);

      await session.stop();
      await session.dispose();
    });

    test('publishes the engine output dimensions, not the camera dimensions',
        () async {
      // AD-6 regression: worker engines return a frame whose size differs from
      // the camera frame (e.g. a 512x512 avatar from a 640x360 camera). The
      // pipeline used to overwrite the real size with the source size.
      final registry = EngineRegistry()
        ..registerAvatarEngine(_ResizingAvatarEngine())
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final config = _mockConfig().copyWith(avatarEngineId: 'resizing');
      final session = StudioSession(registry: registry, config: config);
      await session.start();

      final published = session.previewController.stream.first;
      await session.processVideoFrame(VideoFrame(
        bytes: Uint8List.fromList(_tinyBmp()),
        width: 640,
        height: 360,
        format: VideoPixelFormat.bgra8888,
        timestamp: DateTime.now(),
      ));
      final output = await published;

      expect(output.width, 512);
      expect(output.height, 512);

      await session.stop();
      await session.dispose();
    });

    test('frame pacing drops frames that arrive above the cap', () async {
      final engine = _CountingAvatarEngine();
      final registry = EngineRegistry()
        ..registerAvatarEngine(engine)
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final config = PipelineConfig(
        motionTrackerId: 'mock_motion',
        avatarEngineId: engine.id,
        voiceEngineId: 'mock_voice',
        virtualCameraProviderId: 'obs_virtual_camera',
        virtualMicrophoneProviderId: 'virtual_audio_cable',
        engineSettings: const {
          'counting': {'frameRateCap': 5},
        },
      );
      var now = DateTime(2026, 11, 17, 12);
      final session = StudioSession(
        registry: registry,
        config: config,
        clock: () => now,
      );
      await session.start();

      VideoFrame frame() => VideoFrame(
            bytes: Uint8List.fromList(_tinyBmp()),
            width: 2,
            height: 2,
            format: VideoPixelFormat.bgra8888,
            timestamp: DateTime(2026, 11, 17),
          );

      await session.processVideoFrame(frame());
      expect(engine.processed, 1);

      now = now.add(const Duration(milliseconds: 100));
      await session.processVideoFrame(frame());
      expect(engine.processed, 1, reason: 'above 5 fps, frame is dropped');

      now = now.add(const Duration(milliseconds: 150));
      await session.processVideoFrame(frame());
      expect(engine.processed, 2, reason: '200 ms elapsed at a 5 fps cap');

      await session.stop();
      await session.dispose();
    });

    test('frame pacing uses the engine recommended fps by default', () async {
      final engine = _CountingAvatarEngine(recommendedFps: 2);
      final registry = EngineRegistry()
        ..registerAvatarEngine(engine)
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final config = PipelineConfig(
        motionTrackerId: 'mock_motion',
        avatarEngineId: engine.id,
        voiceEngineId: 'mock_voice',
        virtualCameraProviderId: 'obs_virtual_camera',
        virtualMicrophoneProviderId: 'virtual_audio_cable',
      );
      var now = DateTime(2026, 11, 17, 12);
      final session = StudioSession(
        registry: registry,
        config: config,
        clock: () => now,
      );
      await session.start();

      VideoFrame frame() => VideoFrame(
            bytes: Uint8List.fromList(_tinyBmp()),
            width: 2,
            height: 2,
            format: VideoPixelFormat.bgra8888,
            timestamp: DateTime(2026, 11, 17),
          );

      await session.processVideoFrame(frame());
      now = now.add(const Duration(milliseconds: 400));
      await session.processVideoFrame(frame());
      expect(engine.processed, 1);

      now = now.add(const Duration(milliseconds: 200));
      await session.processVideoFrame(frame());
      expect(engine.processed, 2);

      await session.stop();
      await session.dispose();
    });

    test('a frame rate cap of zero disables pacing', () async {
      final engine = _CountingAvatarEngine();
      final registry = EngineRegistry()
        ..registerAvatarEngine(engine)
        ..registerVoiceEngine(MockVoiceEngine())
        ..registerVirtualCamera(_TestVirtualCameraProvider())
        ..registerVirtualMicrophone(_TestVirtualMicrophoneProvider());
      final config = PipelineConfig(
        motionTrackerId: 'mock_motion',
        avatarEngineId: engine.id,
        voiceEngineId: 'mock_voice',
        virtualCameraProviderId: 'obs_virtual_camera',
        virtualMicrophoneProviderId: 'virtual_audio_cable',
        engineSettings: const {
          'counting': {'frameRateCap': 0},
        },
      );
      var now = DateTime(2026, 11, 17, 12);
      final session = StudioSession(
        registry: registry,
        config: config,
        clock: () => now,
      );
      await session.start();

      VideoFrame frame() => VideoFrame(
            bytes: Uint8List.fromList(_tinyBmp()),
            width: 2,
            height: 2,
            format: VideoPixelFormat.bgra8888,
            timestamp: DateTime(2026, 11, 17),
          );

      await session.processVideoFrame(frame());
      await session.processVideoFrame(frame());
      expect(engine.processed, 2);

      await session.stop();
      await session.dispose();
    });
  });
}

class _CountingAvatarEngine extends MockAvatarEngine {
  _CountingAvatarEngine({this.recommendedFps = 30});

  final int recommendedFps;
  int processed = 0;

  @override
  String get id => 'counting';

  @override
  AvatarEngineCapabilities get capabilities => AvatarEngineCapabilities(
        supportsGpu: false,
        supportsCpu: true,
        supportsMotionTransfer: true,
        supportsAudioDrivenLipSync: false,
        supportsRealtime: false,
        motionInput: MotionInput.none,
        recommendedWidth: 2,
        recommendedHeight: 2,
        recommendedFps: recommendedFps,
        minimumMemoryMb: 1,
      );

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async {
    processed++;
    return sourceFrame;
  }
}

class _ResizingAvatarEngine extends MockAvatarEngine {
  @override
  String get id => 'resizing';

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async =>
      VideoFrame(
        bytes: sourceFrame.bytes,
        width: 512,
        height: 512,
        format: sourceFrame.format,
        timestamp: sourceFrame.timestamp,
      );
}

class _TestIdentitySwapEngine implements AvatarEngine {
  @override
  String get id => 'identity_test';

  @override
  String get name => 'Test identity swap';

  @override
  AvatarEngineCapabilities get capabilities => const AvatarEngineCapabilities(
        supportsGpu: false,
        supportsCpu: true,
        supportsMotionTransfer: false,
        supportsIdentitySwap: true,
        supportsAudioDrivenLipSync: false,
        supportsRealtime: false,
        motionInput: MotionInput.none,
        recommendedWidth: 64,
        recommendedHeight: 64,
        recommendedFps: 1,
        minimumMemoryMb: 1,
      );

  @override
  Future<void> initialize(EngineConfig config) async {}

  @override
  Future<AvatarPreparationResult> prepareAvatar(AvatarSource source) async =>
      AvatarPreparationResult(success: true, engineId: id);

  @override
  Future<void> start() async {}

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async =>
      sourceFrame;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _TestVirtualCameraProvider implements VirtualCameraProvider {
  bool disposed = false;
  int publishedFrames = 0;
  String? unavailable;

  @override
  String get id => 'obs_virtual_camera';

  @override
  String? get unavailableReason => unavailable;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> start() async {}

  @override
  Future<void> pushFrame(VideoFrame frame) async {
    publishedFrames++;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _TestVirtualMicrophoneProvider implements VirtualMicrophoneProvider {
  bool disposed = false;
  var pushedAudioFrames = 0;

  @override
  String get id => 'virtual_audio_cable';

  @override
  Future<void> initialize() async {}

  @override
  Future<void> start() async {}

  @override
  Future<void> pushAudio(AudioFrame frame) async {
    pushedAudioFrames++;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FailingVirtualMicrophoneProvider
    extends _TestVirtualMicrophoneProvider {
  @override
  Future<void> initialize() async {
    throw StateError(
      'Could not find an active Windows playback device containing "CABLE '
      'Input".',
    );
  }
}

class _FailingDisposeAvatarEngine extends MockAvatarEngine {
  @override
  Future<void> dispose() async {
    throw StateError('avatar dispose failed');
  }
}

class _BlockingMotionTracker extends MockMotionTracker {
  final entered = Completer<void>();
  final result = Completer<MotionData>();

  @override
  Future<MotionData> process(VideoFrame frame) {
    entered.complete();
    return result.future;
  }
}

class _InitTrackingMotionTracker extends MockMotionTracker {
  bool initialized = false;
  @override
  Future<void> initialize(EngineConfig config) async {
    initialized = true;
    await super.initialize(config);
  }
}

class _WarmUpTrackingMotionTracker extends MockMotionTracker {
  bool initialized = false;
  bool warmedUp = false;

  @override
  Future<void> initialize(EngineConfig config) async {
    initialized = true;
    await super.initialize(config);
  }

  @override
  Future<void> warmUp() async {
    warmedUp = true;
  }
}

class _FailOnceAvatarEngine extends MockAvatarEngine {
  bool _failed = false;

  @override
  String get id => 'fail_once';

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async {
    if (!_failed) {
      _failed = true;
      throw StateError('avatar inference failed');
    }
    return sourceFrame;
  }
}

class _InitTrackingAvatarEngine extends MockAvatarEngine {
  bool initialized = false;

  @override
  AvatarEngineCapabilities get capabilities => const AvatarEngineCapabilities(
        supportsGpu: false,
        supportsCpu: true,
        supportsMotionTransfer: true,
        supportsAudioDrivenLipSync: false,
        supportsRealtime: true,
        motionInput: MotionInput.landmarks,
        recommendedWidth: 64,
        recommendedHeight: 64,
        recommendedFps: 30,
        minimumMemoryMb: 1,
      );

  @override
  Future<void> initialize(EngineConfig config) async {
    initialized = true;
    await super.initialize(config);
  }
}

class _InitTrackingVoiceEngine extends MockVoiceEngine {
  bool initialized = false;
  @override
  Future<void> initialize(EngineConfig config) async {
    initialized = true;
    await super.initialize(config);
  }
}

class _FailingVoiceEngine extends MockVoiceEngine {
  _FailingVoiceEngine({this.failStart = false});

  final bool failStart;
  int disposeCalls = 0;

  @override
  Future<void> initialize(EngineConfig config) async {
    if (failStart) throw StateError('missing model');
    await super.initialize(config);
  }

  @override
  Future<AudioFrame> process(AudioFrame input) async {
    throw StateError('worker died');
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await super.dispose();
  }
}

// Minimal valid 2x2 24-bit BMP, used only so image.decodeImage() succeeds
// in the compositor test above without shipping a binary fixture file.
List<int> _tinyBmp() {
  const width = 2, height = 2;
  const rowSize = ((24 * width + 31) ~/ 32) * 4;
  const pixelDataSize = rowSize * height;
  const fileSize = 54 + pixelDataSize;
  final bytes = List<int>.filled(fileSize, 0);

  void writeU16(int offset, int value) {
    bytes[offset] = value & 0xFF;
    bytes[offset + 1] = (value >> 8) & 0xFF;
  }

  void writeU32(int offset, int value) {
    bytes[offset] = value & 0xFF;
    bytes[offset + 1] = (value >> 8) & 0xFF;
    bytes[offset + 2] = (value >> 16) & 0xFF;
    bytes[offset + 3] = (value >> 24) & 0xFF;
  }

  bytes[0] = 0x42; // 'B'
  bytes[1] = 0x4D; // 'M'
  writeU32(2, fileSize);
  writeU32(10, 54);
  writeU32(14, 40);
  writeU32(18, width);
  writeU32(22, height);
  writeU16(26, 1);
  writeU16(28, 24);
  writeU32(34, pixelDataSize);

  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final offset = 54 + y * rowSize + x * 3;
      bytes[offset] = 0;
      bytes[offset + 1] = 0;
      bytes[offset + 2] = 200;
    }
  }

  return bytes;
}
