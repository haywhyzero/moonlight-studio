// Standalone check of the TurboJPEG FFI binding (no Flutter runtime needed).
// Run from the app directory: dart run tool/test_turbojpeg.dart <dllDir>
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as ffi_pkg;
import 'package:moonlight_studio/infrastructure/joyai/turbojpeg_ffi.dart';

void main(List<String> args) {
  if (args.isEmpty) {
    stderr.writeln('usage: dart run tool/test_turbojpeg.dart <dirWithDlls>');
    exitCode = 2;
    return;
  }
  final dir = args[0];
  // Prime the process loader so TurboJpeg's bare open hits the cache.
  final dirPtr = dir.toCharPointer();
  ffi.DynamicLibrary.process()
      .lookupFunction<ffi.Bool Function(ffi.Pointer<ffi.Void>),
          bool Function(ffi.Pointer<ffi.Void>)>('SetDllDirectoryW')(dirPtr);
  final tj = ffi.DynamicLibrary.open('$dir\\turbojpeg.dll');
  print('loaded=$tj available=${TurboJpeg.isAvailable}');
  if (!TurboJpeg.isAvailable) {
    exitCode = 1;
    return;
  }

  const w = 1280, h = 720;
  final bgra = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      bgra[i] = x; // B
      bgra[i + 1] = y; // G
      bgra[i + 2] = 200; // R
      bgra[i + 3] = 255; // A
    }
  }

  // Warm-up.
  TurboJpeg.encodeJpegBgra(bgra,
      width: w, height: h, targetWidth: 640, targetHeight: 360, quality: 50);

  var total = 0;
  const n = 20;
  Uint8List? last;
  for (var i = 0; i < n; i++) {
    final t0 = Stopwatch()..start();
    last = TurboJpeg.encodeJpegBgra(bgra,
        width: w, height: h, targetWidth: 640, targetHeight: 360, quality: 50);
    t0.stop();
    total += t0.elapsedMicroseconds;
    if (last == null) {
      stderr.writeln('encode returned null');
      exitCode = 1;
      return;
    }
  }
  final result = last;
  if (result == null) {
    stderr.writeln('no frames encoded');
    exitCode = 1;
    return;
  }
  final okMagic = result[0] == 0xFF && result[1] == 0xD8 && result[2] == 0xFF;
  print('avg=${total / n / 1000}ms bytes=${result.length} jpegMagic=$okMagic');
  exitCode = okMagic ? 0 : 1;
}

extension on String {
  ffi.Pointer<ffi.Void> toCharPointer() {
    // Small helper: allocate a native UTF-16 string.
    final units = codeUnits;
    final p = ffi_pkg.calloc<ffi.Uint16>(units.length + 1);
    for (var i = 0; i < units.length; i++) {
      p[i] = units[i];
    }
    p[units.length] = 0;
    return p.cast();
  }
}