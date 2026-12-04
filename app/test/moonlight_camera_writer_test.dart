import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/virtual_camera/moonlight_camera_writer.dart';

void main() {
  group('MoonlightCameraShared layout', () {
    test('matches native/moonlight-vcam/src/vcam_shared.h', () {
      // sizeof(Shared) with #pragma pack(8): 40-byte header, then slots of
      // 8 (sequence) + 4*4 (metadata) + 8 (timestamp) + pixels.
      expect(MoonlightCameraShared.headerBytes, 40);
      expect(MoonlightCameraShared.slotBytes, 1920 * 4 * 1080);
      expect(MoonlightCameraShared.slotSize, 32 + 1920 * 4 * 1080);
      expect(
        MoonlightCameraShared.mappedBytes,
        40 + 3 * (32 + 1920 * 4 * 1080),
      );
      expect(MoonlightCameraShared.pixelsOffset, 32);
      expect(MoonlightCameraShared.heartbeatOffset, 24);
    });
  });

  group(
    'MoonlightCameraWriter',
    () {
      test('publishes a frame that reads back byte-for-byte', () {
        final writer = MoonlightCameraWriter.open();
        addTearDown(writer.close);

        final pixels = Uint8List.fromList([
          1, 2, 3, 255, //
          4, 5, 6, 255,
          7, 8, 9, 255,
          10, 11, 12, 255,
        ]);
        writer.write(bytes: pixels, width: 2, height: 2);

        expect(writer.readBackLatestFrame(), pixels);
      });

      test('rejects frames larger than the contract maximum', () {
        final writer = MoonlightCameraWriter.open();
        addTearDown(writer.close);

        expect(
          () => writer.write(
            bytes: Uint8List(4),
            width: MoonlightCameraShared.maxWidth + 1,
            height: 1,
          ),
          throwsArgumentError,
        );
      });

      test('refuses a second writer while one owns the mapping', () {
        final writer = MoonlightCameraWriter.open();
        addTearDown(writer.close);

        expect(MoonlightCameraWriter.open, throwsStateError);
      });
    },
    skip: Platform.isWindows ? false : 'Windows-only shared memory contract',
  );
}
