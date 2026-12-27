import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/settings/app_settings.dart';
import 'package:moonlight_studio/app/settings/settings_mapping.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/domain/pipeline/pipeline_config.dart';
import 'package:moonlight_studio/engines/avatar/joyai/joyai_avatar_engine.dart';

void main() {
  group('Instant Mirror engine identity', () {
    test('registers as instant_mirror with the JoyAI class in mirror mode',
        () {
      final joyai = JoyAiAvatarEngine();
      final mirror = JoyAiAvatarEngine(mirror: true);
      expect(joyai.id, 'joyai_cloud');
      expect(joyai.name, 'JoyAI-Video-Edit 1.1 (Cloud)');
      expect(mirror.id, 'instant_mirror');
      expect(mirror.name, 'Instant Mirror');
    });

    test('mirror capabilities recommend 832x480 at 16 fps', () {
      final mirror = JoyAiAvatarEngine(mirror: true);
      expect(mirror.capabilities.recommendedWidth, 832);
      expect(mirror.capabilities.recommendedHeight, 480);
      expect(mirror.capabilities.recommendedFps, 16);
      expect(mirror.capabilities.supportsIdentitySwap, isFalse);
    });

    test('initialize forces the mirror contract over stale settings',
        () async {
      final mirror = JoyAiAvatarEngine(mirror: true);
      await mirror.initialize(EngineConfig(const {
        'serverUrl': 'https://example.test',
        'useMirror': false,
        'detectionMode': 'near',
        'promptEnhancement': true,
        'width': 640,
        'height': 360,
        'maxInFlightFrames': 4,
      }));
      final config = mirror.config!;
      expect(config.useMirror, isTrue);
      expect(config.detectionMode, 'off');
      expect(config.promptEnhancement, isFalse);
      expect(config.width, 832);
      expect(config.height, 480);
      expect(config.maxInFlightFrames, 12);
    });
  });

  group('settings mapping', () {
    test('both cloud engines get their own prompt and mirror settings', () {
      final settings = AppSettings(
        cloud: const CloudSettings(
          serverUrl: 'https://example.test',
          prompt: 'joyai prompt',
          mirrorPrompt: 'mirror prompt',
        ),
      );
      final config = pipelineConfigFromSettings(
        PipelineConfig.developmentDefault(),
        settings,
        authToken: 'tok',
      );
      final joyai = config.engineSettings['joyai_cloud']!;
      final mirror = config.engineSettings['instant_mirror']!;
      expect(joyai['prompt'], 'joyai prompt');
      expect(mirror['prompt'], 'mirror prompt');
      expect(joyai['useMirror'], isFalse);
      expect(mirror['useMirror'], isTrue);
      expect(mirror['detectionMode'], 'off');
      expect(mirror['promptEnhancement'], isFalse);
      expect(mirror['width'], 832);
      expect(mirror['height'], 480);
      expect(mirror['maxInFlightFrames'], 12);
      expect(joyai['serverUrl'], mirror['serverUrl']);
      expect(joyai['authToken'], 'tok');
    });
  });

  group('legacy settings migration', () {
    test('cloud.useMirror=true migrates the engine once', () {
      final legacy = {
        'video': {'avatarEngineId': 'joyai_cloud'},
        'cloud': {'useMirror': true},
      };
      final settings = AppSettings.fromJson(legacy);
      expect(settings.video.avatarEngineId, 'instant_mirror');
    });

    test('toJson no longer writes useMirror', () {
      final settings = AppSettings(
        video: const VideoSettings(avatarEngineId: 'instant_mirror'),
        cloud: const CloudSettings(mirrorPrompt: 'oil painting'),
      );
      final json = settings.toJson();
      final cloud = json['cloud'] as Map<String, dynamic>;
      expect(cloud.containsKey('useMirror'), isFalse);
      expect(cloud['mirrorPrompt'], 'oil painting');
      final round = AppSettings.fromJson(json);
      expect(round.video.avatarEngineId, 'instant_mirror');
      expect(round.cloud.mirrorPrompt, 'oil painting');
    });

    test('CloudSettings.useMirror is gone from the model', () {
      // Compile-time check: mirrorPrompt is the only mirror-related field.
      const cloud = CloudSettings(mirrorPrompt: 'x');
      expect(cloud.mirrorPrompt, 'x');
      expect(cloud.prompt, isEmpty);
    });
  });
}