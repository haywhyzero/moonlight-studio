import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/camera/camera_format.dart';

const _ffmpegOutput = '''
[dshow @ 000001] DirectShow video device options (from video devices)
[dshow @ 000001]  Pin "Capture" (1):
[dshow @ 000001]   pixel_format=yuyv422  min s=640x480 fps=15 max s=640x480 fps=30
[dshow @ 000001]   pixel_format=yuyv422  min s=1280x720 fps=10 max s=1280x720 fps=30
[dshow @ 000001]   pixel_format=nv12  min s=640x360 fps=30 max s=640x360 fps=30
[dshow @ 000001]  Pin "Capture" (2):
[dshow @ 000001]   pixel_format=bgr0  min s=320x240 fps=30 max s=320x240 fps=30
''';

void main() {
  group('FfmpegCameraFormats.parse', () {
    test('extracts pixel format, size and frame rate', () {
      final formats = FfmpegCameraFormats.parse(_ffmpegOutput);

      expect(formats, hasLength(4));
      expect(formats.first.pixelFormat, 'yuyv422');
      expect(formats.first.width, 640);
      expect(formats.first.height, 480);
      expect(formats.first.fps, 30);
      expect(formats[2].width, 640);
      expect(formats[2].height, 360);
    });

    test('ignores unrelated stderr lines and duplicates', () {
      final formats = FfmpegCameraFormats.parse('''
[dshow @ 0] Could not set video options
[dshow @ 0]   pixel_format=yuyv422  min s=640x480 fps=30 max s=640x480 fps=30
[dshow @ 0]   pixel_format=yuyv422  min s=640x480 fps=30 max s=640x480 fps=30
''');

      expect(formats, hasLength(1));
    });
  });

  group('chooseCameraFormat', () {
    test('returns null when the device advertises nothing', () {
      expect(
        chooseCameraFormat(
          const [],
          targetWidth: 640,
          targetHeight: 360,
          targetFps: 24,
        ),
        isNull,
      );
    });

    test('prefers an exact size so no scaling is needed', () {
      final chosen = chooseCameraFormat(
        const [
          CameraFormat(
              width: 1280, height: 720, fps: 30, pixelFormat: 'bgr0'),
          CameraFormat(
              width: 640, height: 360, fps: 30, pixelFormat: 'yuyv422'),
        ],
        targetWidth: 640,
        targetHeight: 360,
        targetFps: 24,
      );

      expect(chosen?.width, 640);
      expect(chosen?.height, 360);
    });

    test('falls back to the cheapest size to scale from', () {
      final chosen = chooseCameraFormat(
        const [
          CameraFormat(
              width: 1920, height: 1080, fps: 30, pixelFormat: 'bgr0'),
          CameraFormat(
              width: 640, height: 480, fps: 30, pixelFormat: 'yuyv422'),
        ],
        targetWidth: 640,
        targetHeight: 360,
        targetFps: 24,
      );

      expect(chosen?.width, 640);
      expect(chosen?.height, 480);
    });

    test('caps the useful frame rate at 30 fps', () {
      final chosen = chooseCameraFormat(
        const [
          CameraFormat(
              width: 640, height: 360, fps: 60, pixelFormat: 'yuyv422'),
          CameraFormat(
              width: 640, height: 360, fps: 30, pixelFormat: 'yuyv422'),
        ],
        targetWidth: 640,
        targetHeight: 360,
        targetFps: 24,
      );

      // 60 fps is slightly penalised: the pipeline targets 24 and the extra
      // bandwidth only adds capture cost.
      expect(chosen?.fps, 30);
    });
  });
}
