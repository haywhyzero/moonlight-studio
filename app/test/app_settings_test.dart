import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/settings/app_settings.dart';
import 'package:moonlight_studio/app/settings/settings_mapping.dart';
import 'package:moonlight_studio/domain/pipeline/pipeline_config.dart';

AppSettings _fullSettings() => AppSettings(
      general: const GeneralSettings(
        restoreLastSession: false,
        confirmCloudStart: true,
        showPerformanceStats: false,
        reduceMotion: true,
      ),
      video: const VideoSettings(
        cameraId: 'cam-1',
        avatarEngineId: 'joyai_cloud',
        referenceImagePath: r'C:\media\ref.png',
        targetWidth: 840,
        targetHeight: 480,
        targetFps: 24,
      ),
      audio: const AudioSettings(
        microphoneId: 'mic-1',
        virtualMicrophoneProviderId: 'virtual_audio_cable',
      ),
      cloud: const CloudSettings(
        serverUrl: 'https://gpu.example.test',
        wsPath: '/ws',
        authToken: 'runtime-only-secret',
        connectTimeoutSeconds: 20,
        autoReconnect: false,
        maxReconnectAttempts: 2,
        reconnectDelaySeconds: 7,
        width: 840,
        height: 480,
        fps: 24,
        outputQuality: 75,
        detectionMode: 'full',
        promptEnhancement: true,
        maxInFlightFrames: 8,
        mockMode: false,
        prompt: 'cinematic studio lighting',
      ),
      voice: const VoiceSettings(
        mode: VoiceMode.seedVc,
        profileId: 'profile-1',
        referenceAudioPath: r'C:\media\voice.wav',
        effect: 'robot',
        diffusionSteps: 8,
        blockTimeMs: 300,
        seedvcRepoPath: r'C:\src\seed-vc',
        pythonExecutable: r'C:\venvs\seedvc\Scripts\python.exe',
        device: 'cuda:0',
        fp16: false,
        meanvc2RepoPath: r'C:\src\MeanVC2',
        meanvc2PythonExecutable: r'C:\venvs\meanvc2\Scripts\python.exe',
        meanvc2Model: '120ms',
        beatriceVstPath: r'C:\VST3\Beatrice.vst3',
        beatriceModelPath: r'C:\VST3\models\beatrice_paraphernalia_jvs.toml',
        beatricePythonExecutable: r'C:\venvs\beatrice\Scripts\python.exe',
        beatriceVoice: 2,
        beatriceSourcePitch: 48.5,
        beatriceFormantShift: 0.5,
        beatricePitchOffset: -3.0,
        beatriceOutputGainDb: 3.0,
      ),
      voiceProfiles: [
        VoiceProfileRecord(
          id: 'profile-1',
          name: 'Narrator',
          referencePath: r'C:\media\voice.wav',
          createdAt: DateTime.utc(2026, 1, 2),
        ),
      ],
    );

void main() {
  group('AppSettings', () {
    test('round-trips every persisted field', () {
      final original = _fullSettings();
      final restored = AppSettings.fromJson(original.toJson());

      expect(restored.general.reduceMotion, isTrue);
      expect(restored.general.restoreLastSession, isFalse);
      expect(restored.video.avatarEngineId, 'joyai_cloud');
      expect(restored.video.referenceImagePath, r'C:\media\ref.png');
      expect(restored.video.targetWidth, 840);
      expect(restored.audio.microphoneId, 'mic-1');
      expect(restored.cloud.serverUrl, 'https://gpu.example.test');
      expect(restored.cloud.prompt, 'cinematic studio lighting');
      expect(restored.cloud.detectionMode, 'full');
      expect(restored.cloud.promptEnhancement, isTrue);
      expect(restored.voice.mode, VoiceMode.seedVc);
      expect(restored.voice.diffusionSteps, 8);
      expect(restored.voice.blockTimeMs, 300);
      expect(restored.voice.seedvcRepoPath, r'C:\src\seed-vc');
      expect(restored.voice.pythonExecutable,
          r'C:\venvs\seedvc\Scripts\python.exe');
      expect(restored.voice.device, 'cuda:0');
      expect(restored.voice.fp16, isFalse);
      expect(restored.voice.meanvc2RepoPath, r'C:\src\MeanVC2');
      expect(restored.voice.meanvc2PythonExecutable,
          r'C:\venvs\meanvc2\Scripts\python.exe');
      expect(restored.voice.meanvc2Model, '120ms');
      expect(restored.voice.beatriceVstPath, r'C:\VST3\Beatrice.vst3');
      expect(
        restored.voice.beatriceModelPath,
        r'C:\VST3\models\beatrice_paraphernalia_jvs.toml',
      );
      expect(
        restored.voice.beatricePythonExecutable,
        r'C:\venvs\beatrice\Scripts\python.exe',
      );
      expect(restored.voice.beatriceVoice, 2);
      expect(restored.voice.beatriceSourcePitch, 48.5);
      expect(restored.voice.beatriceFormantShift, 0.5);
      expect(restored.voice.beatricePitchOffset, -3.0);
      expect(restored.voice.beatriceOutputGainDb, 3.0);
      expect(restored.voiceProfiles.single.name, 'Narrator');
    });

    test('uses the built-in cloud origin when no override is stored', () {
      const settings = AppSettings();

      expect(settings.cloud.serverUrl, isEmpty);
      expect(settings.cloud.resolvedServerUrl, kDefaultCloudServerUrl);
      expect(settings.cloud.isConfigured, isTrue);
    });

    test('debug builds keep a stored cloud origin override', () {
      const settings = AppSettings(
        cloud: CloudSettings(serverUrl: 'https://staging.example.test'),
      );

      expect(
        settings.cloud.resolvedServerUrl,
        'https://staging.example.test',
      );
    });

    test('never persists the cloud auth token', () {
      final json = _fullSettings().toJson();
      final cloud = json['cloud'] as Map<String, dynamic>;

      expect(cloud.containsKey('authToken'), isFalse);
      expect(json.toString(), isNot(contains('runtime-only-secret')));

      final restored = AppSettings.fromJson(json);
      expect(restored.cloud.authToken, isEmpty);
    });

    test('falls back safely on missing and malformed sections', () {
      final restored = AppSettings.fromJson({
        'schemaVersion': 99,
        'general': 'not-a-map',
        'video': {'targetFps': 'fast'},
        'voice': {'mode': 'unknown-mode', 'meanvc2Model': '200ms'},
      });

      expect(restored.general.confirmCloudStart, isTrue);
      expect(restored.video.targetFps, 24);
      expect(restored.voice.mode, VoiceMode.original);
      expect(restored.voice.pythonExecutable, 'python');
      expect(restored.voice.meanvc2PythonExecutable, 'python');
      expect(restored.voice.meanvc2RepoPath, isEmpty);
      expect(restored.voice.meanvc2Model, '120ms');
      expect(restored.voice.beatriceVstPath, isEmpty);
      expect(restored.voice.beatriceModelPath, isEmpty);
      expect(restored.voice.beatricePythonExecutable, 'python');
      expect(restored.voice.beatriceVoice, 0);
      expect(restored.voice.beatriceSourcePitch, 52.0);
      expect(AppSettings.schemaVersion, 1);
    });

    test('maps voice modes to the engines that implement them', () {
      expect(voiceEngineIdFor(VoiceMode.original), 'passthrough');
      expect(voiceEngineIdFor(VoiceMode.seedVc), 'seed_vc');
      expect(voiceEngineIdFor(VoiceMode.meanVc2), 'meanvc2');
      expect(voiceEngineIdFor(VoiceMode.beatrice), 'beatrice');
      expect(voiceEngineIdFor(VoiceMode.effects), 'realtime_effects');
      expect(voiceModeForEngine('seed_vc'), VoiceMode.seedVc);
      expect(voiceModeForEngine('meanvc2'), VoiceMode.meanVc2);
      expect(voiceModeForEngine('beatrice'), VoiceMode.beatrice);
      expect(voiceModeForEngine('passthrough'), VoiceMode.original);
      expect(voiceModeForEngine('unknown'), VoiceMode.original);
    });
  });

  group('pipelineConfigFromSettings', () {
    test('merges cloud, voice and capture settings into engine settings', () {
      final base = PipelineConfig.developmentDefault();
      final config = pipelineConfigFromSettings(base, _fullSettings());

      expect(config.avatarEngineId, 'joyai_cloud');
      expect(config.voiceEngineId, 'seed_vc');
      expect(config.virtualMicrophoneProviderId, 'virtual_audio_cable');

      final cloud = config.engineSettings['joyai_cloud']!;
      expect(cloud['serverUrl'], 'https://gpu.example.test');
      expect(cloud['authToken'], 'runtime-only-secret');
      expect(cloud['prompt'], 'cinematic studio lighting');
      expect(cloud['frameRateCap'], 24);
      expect(cloud['promptEnhancement'], isTrue);

      final voice = config.engineSettings['seed_vc']!;
      expect(voice['referenceAudioPath'], r'C:\media\voice.wav');
      expect(voice['diffusionSteps'], 8);
      expect(voice['blockTimeMs'], 300);
      expect(voice['seedvcRepoPath'], r'C:\src\seed-vc');
      expect(voice['device'], 'cuda:0');
      expect(voice['fp16'], isFalse);

      final mean = config.engineSettings['meanvc2']!;
      expect(mean['referenceAudioPath'], r'C:\media\voice.wav');
      expect(mean['meanvc2RepoPath'], r'C:\src\MeanVC2');
      expect(mean['pythonExecutable'], r'C:\venvs\meanvc2\Scripts\python.exe');
      expect(mean['model'], '120ms');

      final beatrice = config.engineSettings['beatrice']!;
      expect(beatrice['vstPath'], r'C:\VST3\Beatrice.vst3');
      expect(
        beatrice['modelPath'],
        r'C:\VST3\models\beatrice_paraphernalia_jvs.toml',
      );
      expect(
        beatrice['pythonExecutable'],
        r'C:\venvs\beatrice\Scripts\python.exe',
      );
      expect(beatrice['voiceIndex'], 2);
      expect(beatrice['averageSourcePitch'], 48.5);
      expect(beatrice['formantShift'], 0.5);
      expect(beatrice['pitchOffset'], -3.0);
      expect(beatrice['outputGainDb'], 3.0);

      expect(config.engineSettings['realtime_effects']!['effect'], 'robot');
    });
  });
}
