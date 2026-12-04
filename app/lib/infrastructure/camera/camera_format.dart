import 'dart:io';
import '../runtime/runtime_paths.dart';

/// One DirectShow capture mode advertised by a camera.
class CameraFormat {
  final int width;
  final int height;

  /// Highest frame rate the mode advertises.
  final int fps;

  /// FFmpeg/AVPixelFormat name reported by `-list_options`
  /// (e.g. `yuyv422`, `nv12`, `bgr0`).
  final String pixelFormat;

  const CameraFormat({
    required this.width,
    required this.height,
    required this.fps,
    required this.pixelFormat,
  });

  @override
  String toString() => '$pixelFormat ${width}x$height@$fps';
}

/// Lists the modes a DirectShow device advertises.
///
/// `ffmpeg -list_options true -f dshow -i video="<name>"` prints one line per
/// mode and exits non-zero because it never opens the device; the options are
/// on stderr. Probing first lets the capture pipeline request a real mode
/// instead of guessing, which is what made cameras that do not offer the
/// guessed size fail with "Could not set video options".
class FfmpegCameraFormats {
  final String ffmpegPath;

  const FfmpegCameraFormats({this.ffmpegPath = 'ffmpeg'});

  Future<List<CameraFormat>> list(String deviceName) async {
    try {
      final result = await Process.run(resolveFfmpegExecutable(ffmpegPath), [
        '-hide_banner',
        '-list_options',
        'true',
        '-f',
        'dshow',
        '-i',
        'video=$deviceName',
      ]);
      return parse(result.stderr as String);
    } catch (error) {
      // ignore: avoid_print
      print('[camera:formats] probe failed for "$deviceName": $error');
      return const [];
    }
  }

  /// Parser kept static and output-only so it can be tested without ffmpeg.
  static List<CameraFormat> parse(String stderrOutput) {
    final formats = <CameraFormat>[];
    final seen = <String>{};
    final pattern = RegExp(
      r'pixel_format=(\S+)\s+min s=(\d+)x(\d+) fps=(\d+)\s+'
      r'max s=(\d+)x(\d+) fps=(\d+)',
    );
    for (final line in stderrOutput.split('\n')) {
      final match = pattern.firstMatch(line);
      if (match == null) continue;
      final pixelFormat = match.group(1)!;
      final width = int.parse(match.group(2)!);
      final height = int.parse(match.group(3)!);
      final minFps = int.parse(match.group(4)!);
      final maxFps = int.parse(match.group(7)!);
      if (width <= 0 || height <= 0) continue;
      final fps = maxFps < minFps ? minFps : maxFps;
      final key = '$pixelFormat:${width}x$height@$fps';
      if (!seen.add(key)) continue;
      formats.add(CameraFormat(
        width: width,
        height: height,
        fps: fps,
        pixelFormat: pixelFormat,
      ));
    }
    return formats;
  }
}

/// Picks the best advertised mode for [targetWidth]x[targetHeight]@[targetFps].
///
/// Exact size wins so the capture path can skip FFmpeg's scale filter. When
/// no exact mode exists, the closest mode with the same aspect ratio wins,
/// then the closest size. Higher-frame-rate modes are slightly preferred up to
/// the target, and uncompressed RGB is preferred over YUV/NV12 because it is
/// cheaper to convert to the pipeline's BGRA.
CameraFormat? chooseCameraFormat(
  List<CameraFormat> formats, {
  required int targetWidth,
  required int targetHeight,
  required int targetFps,
}) {
  if (formats.isEmpty) return null;

  int score(CameraFormat format) {
    var value = 0;
    if (format.width == targetWidth && format.height == targetHeight) {
      value += 1000;
    }
    value -= (format.width - targetWidth).abs() +
        (format.height - targetHeight).abs();

    final targetAspect = targetWidth / targetHeight;
    final aspect = format.width / format.height;
    if ((aspect - targetAspect).abs() < 0.02) value += 100;

    // Prefer at least the target frame rate, but do not reward 60 fps.
    final effectiveFps = format.fps > 30 ? 30 : format.fps;
    value -= (effectiveFps - targetFps).abs() * 2;
    if (format.fps > 30) value -= 5;

    value += switch (format.pixelFormat) {
      'bgr0' || 'bgra' || 'rgb32' => 30,
      'rgb24' || 'bgr24' => 20,
      'yuyv422' || 'yvyu422' => 10,
      _ => 0,
    };

    // 4K modes waste USB bandwidth and CPU without improving the output.
    if (format.width > 1920 || format.height > 1080) value -= 500;
    return value;
  }

  final sorted = List<CameraFormat>.of(formats)
    ..sort((a, b) => score(b) - score(a));
  return sorted.first;
}
