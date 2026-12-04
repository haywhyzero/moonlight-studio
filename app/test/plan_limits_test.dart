import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/settings/app_settings.dart';
import 'package:moonlight_studio/features/licensing/license_models.dart';
import 'package:moonlight_studio/features/licensing/plan_limits.dart';

Entitlement _entitlement({
  int maxWidth = 1280,
  int maxHeight = 720,
  int maxFps = 24,
}) =>
    Entitlement(
      id: 'ent',
      planId: 'starter',
      planName: 'Starter',
      term: 'monthly',
      startsAt: DateTime.utc(2026, 1, 1),
      expiresAt: DateTime.utc(2026, 2, 1),
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      maxFps: maxFps,
    );

void main() {
  group('planLimitedVideo', () {
    test('leaves settings alone without an entitlement', () {
      const video =
          VideoSettings(targetWidth: 1920, targetHeight: 1080, targetFps: 60);
      expect(planLimitedVideo(video, null), same(video));
    });

    test('scales 1080p60 down to a Starter 720p24 cap', () {
      const video = VideoSettings(
        targetWidth: 1920,
        targetHeight: 1080,
        targetFps: 60,
      );
      final limited = planLimitedVideo(video, _entitlement());
      expect(limited.targetWidth, 1280);
      expect(limited.targetHeight, 720);
      expect(limited.targetFps, 24);
    });

    test('keeps a smaller resolution but still caps the frame rate', () {
      const video = VideoSettings(
        targetWidth: 840,
        targetHeight: 480,
        targetFps: 60,
      );
      final limited = planLimitedVideo(video, _entitlement());
      expect(limited.targetWidth, 840);
      expect(limited.targetHeight, 480);
      expect(limited.targetFps, 24);
    });

    test('allows 1080p30 on Creator but not 60 fps', () {
      const video = VideoSettings(
        targetWidth: 1920,
        targetHeight: 1080,
        targetFps: 60,
      );
      final limited = planLimitedVideo(
        video,
        _entitlement(maxWidth: 1920, maxHeight: 1080, maxFps: 30),
      );
      expect(limited.targetWidth, 1920);
      expect(limited.targetHeight, 1080);
      expect(limited.targetFps, 30);
    });

    test('keeps Studio settings that already fit', () {
      const video = VideoSettings(
        targetWidth: 1920,
        targetHeight: 1080,
        targetFps: 60,
      );
      expect(
        planLimitedVideo(
          video,
          _entitlement(maxWidth: 1920, maxHeight: 1080, maxFps: 60),
        ),
        same(video),
      );
    });

    test('scaled dimensions stay even for yuv420p capture', () {
      const video = VideoSettings(
        targetWidth: 1366,
        targetHeight: 768,
        targetFps: 30,
      );
      final limited = planLimitedVideo(video, _entitlement());
      expect(limited.targetWidth.isEven, isTrue);
      expect(limited.targetHeight.isEven, isTrue);
      expect(limited.targetWidth, lessThanOrEqualTo(1280));
      expect(limited.targetHeight, lessThanOrEqualTo(720));
    });
  });
}
