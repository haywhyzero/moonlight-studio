import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;

import '../../domain/interfaces/virtual_camera_provider.dart';
import '../../domain/models/video_frame.dart';
import 'moonlight_camera_writer.dart';

/// Publishes processed frames to this project's own user-mode DirectShow
/// filter ("Moonlight Studio Camera"), so any other application can select it
/// as a normal webcam without OBS in the loop.
///
/// The filter is `native/moonlight-vcam/`. It must be registered once per
/// machine/user (`regsvr32 /s moonlight-vcam.dll`, no admin required); until
/// then this provider keeps the mapping alive but reports a degraded state
/// with the exact remediation, because a missing camera device is a setup
/// problem, not a reason to stop the whole pipeline.
///
/// Orientation: the DirectShow filter writes its scanlines bottom-up, and the
/// consumers used in practice (Chrome/Google Meet included) read RGB32 from a
/// source filter as top-down. The combined effect is an upside-down image
/// outside Studio while the in-app preview is correct. [pushFrame] therefore
/// flips rows on this output path only; the frame handed to the preview and
/// the rest of the pipeline is never modified.
class MoonlightVirtualCameraProvider implements VirtualCameraProvider {
  MoonlightVirtualCameraProvider({
    bool Function()? registrationCheck,
    CameraFrameSink Function()? sinkFactory,
    this.verticalFlip = true,
  })  : _registrationCheck = registrationCheck ?? isCameraRegistered,
        _sinkFactory = sinkFactory ?? MoonlightCameraWriter.open;

  static const String providerId = 'moonlight_studio_camera';

  /// {8F2C4A51-3D7B-4C1E-9A55-2B7E104D8C61} — keep in sync with vcam_dll.cpp.
  static const String cameraClsid =
      '{8F2C4A51-3D7B-4C1E-9A55-2B7E104D8C61}';

  final bool Function() _registrationCheck;
  final CameraFrameSink Function() _sinkFactory;

  /// Whether rows are flipped before they enter the virtual-camera mapping.
  /// Enabled by default; tests can turn it off to prove the transformation is
  /// opt-in.
  final bool verticalFlip;

  CameraFrameSink? _writer;
  Timer? _heartbeatTimer;
  bool _started = false;
  String? _unavailableReason;
  Uint8List? _scratch;
  Uint8List? _flipScratch;

  @override
  String get id => providerId;

  @override
  String? get unavailableReason => _unavailableReason;

  @override
  Future<void> initialize() async {
    _unavailableReason = null;
    _writer?.close();
    _writer = null;

    if (!Platform.isWindows) {
      _unavailableReason =
          'The Moonlight Studio Camera is only available on Windows.';
      return;
    }

    if (!_registrationCheck()) {
      _unavailableReason =
          'The Moonlight Studio Camera device is not installed, so other '
          'apps cannot select it. Register '
          'native/moonlight-vcam/build/moonlight-vcam.dll with regsvr32.exe '
          '(no admin required), or run the bundled installer. Preview still '
          'works without it.';
      return;
    }

    try {
      _writer = _sinkFactory();
    } catch (error) {
      _writer = null;
      _unavailableReason = error.toString();
    }
  }

  @override
  Future<void> start() async {
    _started = true;
    _heartbeatTimer?.cancel();
    final writer = _writer;
    if (writer != null) {
      writer.heartbeat();
      // Refresh even while idle so the filter can tell "Studio is running but
      // has no frame yet" apart from "Studio is not running".
      _heartbeatTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => writer.heartbeat(),
      );
    }
  }

  @override
  Future<void> pushFrame(VideoFrame frame) async {
    final writer = _writer;
    if (!_started || writer == null) return;

    final Uint8List bytes;
    final int width;
    final int height;
    try {
      final converted = _toBgra(frame);
      width = converted.width;
      height = converted.height;
      // Flip only the copy that leaves this process. `converted.bytes` may be
      // the caller's frame buffer, so never flip in place: the preview widget
      // and lip-sync/avatar stages already consumed that same buffer.
      bytes = verticalFlip
          ? _flipRows(converted.bytes, width, height)
          : converted.bytes;
    } on _UnsupportedFrameError catch (error) {
      _unavailableReason = error.message;
      return;
    }

    try {
      writer.write(bytes: bytes, width: width, height: height,
          timestamp: frame.timestamp);
      // A frame made it through: clear a previous frame-level complaint.
      _unavailableReason = null;
    } on ArgumentError catch (error) {
      _unavailableReason = error.toString();
    } catch (error) {
      _unavailableReason = error.toString();
    }
  }

  _BgraFrame _toBgra(VideoFrame frame) {
    switch (frame.format) {
      case VideoPixelFormat.bgra8888:
        return _BgraFrame(frame.bytes, frame.width, frame.height);
      case VideoPixelFormat.rgba8888:
        final source = frame.bytes;
        final required = frame.width * frame.height * 4;
        if (source.length != required) {
          throw _UnsupportedFrameError(
            'Virtual camera received ${source.length} RGBA bytes for '
            '${frame.width}x${frame.height}; expected $required.',
          );
        }
        final scratch = _scratchFor(required);
        for (var i = 0; i < required; i += 4) {
          scratch[i] = source[i + 2];
          scratch[i + 1] = source[i + 1];
          scratch[i + 2] = source[i];
          scratch[i + 3] = source[i + 3];
        }
        return _BgraFrame(scratch, frame.width, frame.height);
      case VideoPixelFormat.encodedPng:
        // Only reached when an engine is configured with `transport: json`
        // (the slow fallback). Decoding here costs a pass over the frame but
        // keeps the camera working instead of silently going black.
        final decoded = img.decodeImage(frame.bytes);
        if (decoded == null) {
          throw const _UnsupportedFrameError(
            'Virtual camera could not decode the compressed frame.',
          );
        }
        return _BgraFrame(
          decoded.getBytes(order: img.ChannelOrder.bgra),
          decoded.width,
          decoded.height,
        );
      case VideoPixelFormat.nv12:
      case VideoPixelFormat.yuv420:
        throw _UnsupportedFrameError(
          'Virtual camera cannot publish ${frame.format.name} frames yet. '
          'Configure the avatar engine with `transport: binary` so frames '
          'arrive as BGRA.',
        );
    }
  }

  Uint8List _scratchFor(int bytes) {
    final existing = _scratch;
    if (existing != null && existing.length == bytes) return existing;
    final created = Uint8List(bytes);
    _scratch = created;
    return created;
  }

  /// Copies [source] into a reused buffer with its rows reversed.
  ///
  /// [source] is never modified. Returns [source] unchanged when its length does
  /// not match [width] x [height] x 4 so the writer still reports the precise
  /// "expects N bytes" error instead of this helper throwing a range error.
  Uint8List _flipRows(Uint8List source, int width, int height) {
    final stride = width * 4;
    final required = stride * height;
    if (source.length != required) return source;

    final destination = _flipScratchFor(required);
    for (var y = 0; y < height; y++) {
      final dstOffset = y * stride;
      final srcOffset = (height - 1 - y) * stride;
      destination.setRange(dstOffset, dstOffset + stride, source, srcOffset);
    }
    return destination;
  }

  Uint8List _flipScratchFor(int bytes) {
    final existing = _flipScratch;
    if (existing != null && existing.length == bytes) return existing;
    final created = Uint8List(bytes);
    _flipScratch = created;
    return created;
  }

  @override
  Future<void> stop() async {
    _started = false;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  @override
  Future<void> dispose() async {
    await stop();
    _writer?.close();
    _writer = null;
    _scratch = null;
    _flipScratch = null;
  }

  /// True when the camera CLSID is registered for this user (per-user
  /// `regsvr32`, the normal case) or for all users (elevated install).
  static bool isCameraRegistered() {
    if (!Platform.isWindows) return false;
    try {
      final advapi32 = DynamicLibrary.open('advapi32.dll');
      final regGetValue = advapi32.lookupFunction<_RegGetValueNative,
          _RegGetValueDart>('RegGetValueW');
      final subKey = 'Software\\Classes\\CLSID\\$cameraClsid\\InprocServer32'
          .toNativeUtf16();
      final buffer = calloc<Uint8>(1024);
      final size = calloc<Uint32>(1);
      try {
        const hkeyCurrentUser = 0x80000001;
        const hkeyLocalMachine = 0x80000002;
        const rrfRtRegSz = 0x00000002;
        const errorMoreData = 234;
        for (final root in [hkeyCurrentUser, hkeyLocalMachine]) {
          size.value = 1024;
          final result = regGetValue(
            root,
            subKey,
            nullptr,
            rrfRtRegSz,
            nullptr,
            buffer.cast<Void>(),
            size,
          );
          if (result == 0 || result == errorMoreData) return true;
        }
      } finally {
        calloc.free(subKey);
        calloc.free(buffer);
        calloc.free(size);
      }
    } catch (_) {
      // Missing advapi32 or a blocked registry read: report "not installed"
      // rather than pretending the camera works.
    }
    return false;
  }
}

class _BgraFrame {
  const _BgraFrame(this.bytes, this.width, this.height);

  final Uint8List bytes;
  final int width;
  final int height;
}

class _UnsupportedFrameError {
  const _UnsupportedFrameError(this.message);

  final String message;
}

typedef _RegGetValueNative = Int32 Function(
  IntPtr hkey,
  Pointer<Utf16> subKey,
  Pointer<Utf16> value,
  Uint32 flags,
  Pointer<Uint32> type,
  Pointer<Void> data,
  Pointer<Uint32> dataSize,
);
typedef _RegGetValueDart = int Function(
  int hkey,
  Pointer<Utf16> subKey,
  Pointer<Utf16> value,
  int flags,
  Pointer<Uint32> type,
  Pointer<Void> data,
  Pointer<Uint32> dataSize,
);
