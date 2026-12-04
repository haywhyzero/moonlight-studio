import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/settings/app_settings.dart';
import 'package:moonlight_studio/app/settings/settings_providers.dart';
import 'package:moonlight_studio/app/settings/settings_store.dart';
import 'package:moonlight_studio/domain/models/joyai_config.dart';
import 'package:moonlight_studio/features/licensing/license_providers.dart';
import 'package:moonlight_studio/features/studio/studio_providers.dart';
import 'package:moonlight_studio/infrastructure/audio/audio_source.dart';
import 'package:moonlight_studio/infrastructure/camera/camera_source.dart';

const _camera = CameraDevice(id: 'camera', label: 'Camera');
const _microphone = AudioDevice(id: 'microphone', label: 'Microphone');

ProviderContainer _containerWith(
  AppSettings settings, {
  List<Override> overrides = const [],
}) {
  final container = ProviderContainer(
    overrides: [
      settingsStoreProvider
          .overrideWithValue(SettingsStore.memory(initial: settings)),
      licenseEnforcementEnabledProvider.overrideWithValue(false),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  group('StudioStatus', () {
    test('labels and active/busy states match the documented states', () {
      expect(StudioStatus.idle.label, 'Idle');
      expect(StudioStatus.initializing.label, 'Initializing');
      expect(StudioStatus.ready.label, 'Ready');
      expect(StudioStatus.connecting.label, 'Connecting');
      expect(StudioStatus.processing.label, 'Processing');
      expect(StudioStatus.stopping.label, 'Stopping');
      expect(StudioStatus.disconnected.label, 'Disconnected');
      expect(StudioStatus.error.label, 'Error');

      expect(StudioStatus.idle.isActive, isFalse);
      expect(StudioStatus.error.isActive, isFalse);
      expect(StudioStatus.initializing.isActive, isTrue);
      expect(StudioStatus.ready.isActive, isTrue);
      expect(StudioStatus.disconnected.isActive, isTrue);
      expect(StudioStatus.processing.isStreaming, isTrue);
      expect(StudioStatus.stopping.isBusy, isTrue);
      expect(StudioStatus.initializing.isBusy, isTrue);
      expect(StudioStatus.ready.isBusy, isFalse);
    });
  });

  group('StudioController', () {
    test('refuses to start an engine that is not registered', () async {
      final container = _containerWith(
        const AppSettings(
          video: VideoSettings(
            avatarEngineId: 'missing_engine',
            referenceImagePath: r'C:\media\ref.png',
          ),
        ),
      );
      final controller = container.read(studioControllerProvider.notifier);

      await controller.start(camera: _camera, microphone: _microphone);

      final snapshot = container.read(studioControllerProvider);
      expect(snapshot.status, StudioStatus.error);
      expect(snapshot.error, contains('not registered'));
      expect(container.read(activeSessionProvider), isNull);
    });

    test('cloud streaming requires explicit consent before any capture',
        () async {
      final container = _containerWith(
        const AppSettings(
          video: VideoSettings(
            avatarEngineId: 'joyai_cloud',
            referenceImagePath: r'C:\media\ref.png',
          ),
          cloud: CloudSettings(
            serverUrl: 'https://gpu.example.test',
            prompt: 'cinematic lighting',
          ),
        ),
      );
      final controller = container.read(studioControllerProvider.notifier);

      await controller.start(
        camera: _camera,
        microphone: _microphone,
        cloudConsent: false,
      );

      final snapshot = container.read(studioControllerProvider);
      expect(snapshot.status, StudioStatus.error);
      expect(snapshot.error, contains('explicit confirmation'));
      expect(container.read(activeSessionProvider), isNull);
    });

    test('cloud streaming explains a missing service origin', () async {
      final container = _containerWith(
        const AppSettings(
          video: VideoSettings(
            avatarEngineId: 'joyai_cloud',
            referenceImagePath: r'C:\media\ref.png',
          ),
          cloud: CloudSettings(prompt: 'cinematic lighting'),
        ),
        overrides: [
          joyaiConfigProvider.overrideWithValue(
            const JoyAiConfig(serverUrl: ''),
          ),
        ],
      );
      final controller = container.read(studioControllerProvider.notifier);

      await controller.start(
        camera: _camera,
        microphone: _microphone,
        cloudConsent: true,
      );

      final snapshot = container.read(studioControllerProvider);
      expect(snapshot.status, StudioStatus.error);
      expect(snapshot.error, contains('no built-in service origin'));
    });

    test('cloud streaming blocks an empty transformation prompt', () async {
      final container = _containerWith(
        const AppSettings(
          video: VideoSettings(
            avatarEngineId: 'joyai_cloud',
            referenceImagePath: r'C:\media\ref.png',
          ),
          cloud: CloudSettings(serverUrl: 'https://gpu.example.test'),
        ),
      );
      final controller = container.read(studioControllerProvider.notifier);

      await controller.start(
        camera: _camera,
        microphone: _microphone,
        cloudConsent: true,
      );

      final snapshot = container.read(studioControllerProvider);
      expect(snapshot.status, StudioStatus.error);
      expect(snapshot.error, contains('prompt'));
    });

    test('local engines require a reference image before starting', () async {
      final container = _containerWith(
        const AppSettings(
          video: VideoSettings(avatarEngineId: 'liveportrait'),
        ),
      );
      final controller = container.read(studioControllerProvider.notifier);

      await controller.start(camera: _camera, microphone: _microphone);

      final snapshot = container.read(studioControllerProvider);
      expect(snapshot.status, StudioStatus.error);
      expect(snapshot.error, contains('reference image'));
    });
  });
}
