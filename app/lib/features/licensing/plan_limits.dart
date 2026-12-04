/// Plan-derived capture limits.
///
/// The website advertises an output ceiling per plan (720p/24 on Starter,
/// 1080p/30 on Creator, 1080p/60 on Studio). Settings store what the user
/// asked for; this helper decides what the pipeline is actually allowed to
/// open. Keeping it pure makes the clamp unit-testable without starting a
/// session or a real camera.
library;

import 'dart:math';

import '../../app/settings/app_settings.dart';
import 'license_models.dart';

/// Clamps capture size and frame rate to the entitlement's ceiling.
///
/// Resolution is scaled by a single factor so the aspect ratio is preserved
/// (1920×1080 on a 1280×720 plan becomes exactly 1280×720), then rounded down
/// to even numbers because yuv420p capture requires even dimensions.
VideoSettings planLimitedVideo(
  VideoSettings video,
  Entitlement? entitlement,
) {
  if (entitlement == null) return video;

  final maxWidth = entitlement.maxWidth;
  final maxHeight = entitlement.maxHeight;
  final maxFps = entitlement.maxFps;

  var width = video.targetWidth;
  var height = video.targetHeight;

  if (maxWidth > 0 &&
      maxHeight > 0 &&
      (width > maxWidth || height > maxHeight)) {
    final scale = min(
      1.0,
      min(maxWidth / width, maxHeight / height),
    );
    width = _even((width * scale).floor());
    height = _even((height * scale).floor());
  }

  final fps = maxFps > 0 ? min(video.targetFps, maxFps) : video.targetFps;

  if (width == video.targetWidth &&
      height == video.targetHeight &&
      fps == video.targetFps) {
    return video;
  }
  return video.copyWith(
    targetWidth: width,
    targetHeight: height,
    targetFps: fps,
  );
}

int _even(int value) {
  if (value <= 2) return 2;
  return value.isEven ? value : value - 1;
}
