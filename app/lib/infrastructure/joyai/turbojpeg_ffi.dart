import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _TjInitCompressNative = ffi.Pointer<ffi.Void> Function();
typedef _TjInitCompress = ffi.Pointer<ffi.Void> Function();

typedef _TjDestroyNative = ffi.Int32 Function(ffi.Pointer<ffi.Void>);
typedef _TjDestroy = int Function(ffi.Pointer<ffi.Void>);

// libjpeg-turbo 2.1 TurboJPEG API:
// int tjCompress2(handle, srcBuf, width, pitch, height, pixelFormat,
//                 jpegBuf, jpegSize, jpegSubsamp, jpegQual, flags);
typedef _TjCompress2Native = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.Uint64>,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
);
typedef _TjCompress2 = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  int,
  int,
  int,
  int,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.Uint64>,
  int,
  int,
  int,
);

typedef _TjFreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8>);
typedef _TjFree = void Function(ffi.Pointer<ffi.Uint8>);

/// libjpeg-turbo bindings for fast BGRA/RGBA -> JPEG encode.
///
/// The pure-Dart `image` package encode path costs ~350-420 ms per 720p
/// frame, which throttles a 15 fps cloud session to ~2.4 fps. TurboJPEG
/// encodes in single-digit milliseconds with SIMD; the centre-crop and
/// downscale run as a cheap nearest-sample pass just before it. The DLLs
/// (turbojpeg.dll + jpeg8.dll, libjpeg-turbo 2.1.5.1) ship next to the
/// executable; see `windows/runner/CMakeLists.txt`.
///
/// Every entry point is best-effort: when the library is missing (dev
/// machines, tests, non-Windows) [isAvailable] is false and callers keep
/// their pure-Dart fallback.
class TurboJpeg {
  TurboJpeg._();

  static const int _tjpfBgrx = 3;
  static const int _tjsamp420 = 2;

  static ffi.DynamicLibrary? _lib;
  static bool _loadAttempted = false;

  static _TjInitCompress? _tjInitCompress;
  static _TjDestroy? _tjDestroy;
  static _TjCompress2? _tjCompress2;
  static _TjFree? _tjFree;

  /// True when turbojpeg loaded and the compress entry points resolve.
  static bool get isAvailable {
    if (!_loadAttempted) {
      _loadAttempted = true;
      try {
        final lib = _openLibrary();
        _tjInitCompress =
            lib.lookupFunction<_TjInitCompressNative, _TjInitCompress>(
                'tjInitCompress');
        _tjDestroy =
            lib.lookupFunction<_TjDestroyNative, _TjDestroy>('tjDestroy');
        _tjCompress2 =
            lib.lookupFunction<_TjCompress2Native, _TjCompress2>(
                'tjCompress2');
        _tjFree = lib.lookupFunction<_TjFreeNative, _TjFree>('tjFree');
        _lib = lib;
      } catch (_) {
        _lib = null;
      }
    }
    return _lib != null;
  }

  static ffi.DynamicLibrary _openLibrary() {
    if (Platform.isWindows) {
      // turbojpeg.dll depends on jpeg8.dll sitting next to it. Point the
      // process DLL search path at the executable directory first so the
      // dependency resolves from the install location, not System32.
      try {
        final exeDir = File(Platform.resolvedExecutable).parent.path;
        final dir = exeDir.toNativeUtf16();
        try {
          ffi
              .DynamicLibrary.process()
              .lookupFunction<
                  ffi.Bool Function(ffi.Pointer<ffi.Void>),
                  bool Function(ffi.Pointer<ffi.Void>)>('SetDllDirectoryW')(
                  dir.cast());
        } finally {
          malloc.free(dir);
        }
      } catch (_) {
        // Fall through: bare open still works when the DLLs are on PATH.
      }
      return ffi.DynamicLibrary.open('turbojpeg.dll');
    }
    return ffi.DynamicLibrary.open('libturbojpeg.so');
  }

  /// Centre-crops [bgra] to the target aspect ratio, downsamples to
  /// [targetWidth] x [targetHeight] (nearest sampling — the JPEG encode
  /// and the cloud pipeline's own scaling hide the difference), then
  /// encodes with TurboJPEG. Returns null when the library is unavailable
  /// or the encode fails, so callers can fall back.
  static Uint8List? encodeJpegBgra(
    Uint8List bgra, {
    required int width,
    required int height,
    required int targetWidth,
    required int targetHeight,
    required int quality,
  }) {
    if (!isAvailable) return null;
    final src = _centreCropDownscale(
      bgra,
      width: width,
      height: height,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
    final cw = src.width;
    final ch = src.height;
    // calloc, not malloc: dstBuf/dstSize must be zeroed so a failed
    // compress can never be read as a garbage size.
    final srcBuf = calloc<ffi.Uint8>(src.bytes.length);
    final dstBuf = calloc<ffi.Pointer<ffi.Uint8>>();
    final dstSize = calloc<ffi.Uint64>();
    ffi.Pointer<ffi.Void>? handle;
    var compressed = false;
    try {
      srcBuf.asTypedList(src.bytes.length).setAll(0, src.bytes);
      handle = _tjInitCompress!();
      final code = _tjCompress2!(
        handle,
        srcBuf,
        cw,
        cw * 4,
        ch,
        _tjpfBgrx,
        dstBuf,
        dstSize,
        _tjsamp420,
        quality,
        0,
      );
      if (code != 0) return null;
      compressed = true;
      final size = dstSize.value;
      final out = Uint8List(size);
      out.setAll(0, dstBuf.value.asTypedList(size));
      return out;
    } catch (_) {
      return null;
    } finally {
      if (compressed) {
        _tjFree!(dstBuf.value);
      }
      if (handle != null) {
        _tjDestroy!(handle);
      }
      calloc.free(srcBuf);
      calloc.free(dstBuf);
      calloc.free(dstSize);
    }
  }

  /// Same as [encodeJpegBgra] but for RGBA byte order; converts on a copy
  /// (swap R and B per pixel) because TurboJPEG reads BGR order.
  static Uint8List? encodeJpegRgba(
    Uint8List rgba, {
    required int width,
    required int height,
    required int targetWidth,
    required int targetHeight,
    required int quality,
  }) {
    if (!isAvailable) return null;
    final converted = Uint8List(rgba.length);
    for (var i = 0; i < rgba.length; i += 4) {
      converted[i] = rgba[i + 2];
      converted[i + 1] = rgba[i + 1];
      converted[i + 2] = rgba[i];
      converted[i + 3] = rgba[i + 3];
    }
    return encodeJpegBgra(
      converted,
      width: width,
      height: height,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
      quality: quality,
    );
  }

  /// Centre-crop + nearest downscale, matching the semantics of the old
  /// `image`-package path (crop to aspect, then resize).
  static _ResizedImage _centreCropDownscale(
    Uint8List bgra, {
    required int width,
    required int height,
    required int targetWidth,
    required int targetHeight,
  }) {
    final targetAspect = targetWidth / targetHeight;
    final sourceAspect = width / height;
    int cropX = 0, cropY = 0, cropW = width, cropH = height;
    if (sourceAspect > targetAspect) {
      cropW = (height * targetAspect).round().clamp(1, width);
      cropX = ((width - cropW) / 2).round();
    } else {
      cropH = (width / targetAspect).round().clamp(1, height);
      cropY = ((height - cropH) / 2).round();
    }
    final out = Uint8List(targetWidth * targetHeight * 4);
    final xScale = cropW / targetWidth;
    final yScale = cropH / targetHeight;
    for (var y = 0; y < targetHeight; y++) {
      final sy = cropY + (y * yScale).floor();
      final rowStart = (sy * width + cropX) * 4;
      final outStart = y * targetWidth * 4;
      for (var x = 0; x < targetWidth; x++) {
        final sx = cropX + (x * xScale).floor();
        final from = rowStart + (sx - cropX) * 4;
        final to = outStart + x * 4;
        out[to] = bgra[from];
        out[to + 1] = bgra[from + 1];
        out[to + 2] = bgra[from + 2];
        out[to + 3] = bgra[from + 3];
      }
    }
    return _ResizedImage(out, targetWidth, targetHeight);
  }
}

class _ResizedImage {
  _ResizedImage(this.bytes, this.width, this.height);

  final Uint8List bytes;
  final int width;
  final int height;
}