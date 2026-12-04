import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Byte-for-byte Dart mirror of `native/moonlight-vcam/src/vcam_shared.h`.
///
/// The DirectShow filter reads this mapping; any offset change here is a
/// breaking change and must bump [version] on both sides. The header offsets
/// below are spelled out explicitly (instead of relying on Dart struct
/// layout) because the filter uses the MSVC `#pragma pack(8)` layout.
class MoonlightCameraShared {
  MoonlightCameraShared._();

  static const String mappingName = r'Local\MoonlightStudioCamera';

  static const int magic = 0x43564C4D; // 'MLVC'
  static const int version = 1;
  static const int slotCount = 3;
  static const int maxWidth = 1920;
  static const int maxHeight = 1080;
  static const int slotStride = maxWidth * 4;
  static const int slotBytes = slotStride * maxHeight;
  static const int formatBgra = 0;

  /// sizeof(Shared) header up to the first slot: magic, version, slotCount,
  /// slotBytes, maxWidth, maxHeight, heartbeatMs (8 bytes), writerPid,
  /// reserved0.
  static const int headerBytes = 40;
  static const int slotSize = 32 + slotBytes;
  static const int mappedBytes = headerBytes + slotCount * slotSize;

  // Header offsets.
  static const int magicOffset = 0;
  static const int versionOffset = 4;
  static const int slotCountOffset = 8;
  static const int slotBytesOffset = 12;
  static const int maxWidthOffset = 16;
  static const int maxHeightOffset = 20;
  static const int heartbeatOffset = 24;
  static const int writerPidOffset = 32;
  static const int reserved0Offset = 36;

  // Slot offsets, relative to the start of a slot.
  static const int sequenceOffset = 0;
  static const int widthOffset = 8;
  static const int heightOffset = 12;
  static const int strideOffset = 16;
  static const int formatOffset = 20;
  static const int timestampOffset = 24;
  static const int pixelsOffset = 32;
}

/// The write surface [MoonlightVirtualCameraProvider] depends on.
///
/// [MoonlightCameraWriter] is the production implementation. Tests substitute
/// a recording fake so the orientation applied on the virtual-camera path can
/// be asserted without owning the real shared mapping.
abstract interface class CameraFrameSink {
  void heartbeat();

  void write({
    required Uint8List bytes,
    required int width,
    required int height,
    DateTime? timestamp,
  });

  void close();
}

/// Writes frames into the shared mapping consumed by the
/// "Moonlight Studio Camera" DirectShow filter.
///
/// Three slots are written round-robin. Each slot's sequence is bumped to an
/// odd value before its pixels are touched and to the next even value after,
/// so the reader can detect a torn frame without any locking. The writer owns
/// the mapping for its whole lifetime: a second Studio instance (or a stale
/// writer) is rejected instead of corrupting the frame sequence.
class MoonlightCameraWriter implements CameraFrameSink {
  MoonlightCameraWriter._(this._mapping, this._view);

  final int _mapping;
  final Pointer<Uint8> _view;

  int _sequence = 0;
  int _nextSlot = 0;
  bool _closed = false;

  static _Kernel32Bindings? _kernel32;
  static bool _loadFailed = false;

  /// Creates and initializes the mapping.
  ///
  /// Throws [StateError] with an actionable message when the mapping already
  /// exists (another instance is publishing) or Windows refuses to create or
  /// map it.
  factory MoonlightCameraWriter.open() {
    if (!Platform.isWindows) {
      throw StateError(
        'The Moonlight Studio Camera is only available on Windows.',
      );
    }
    final bindings = _bind();
    final name = MoonlightCameraShared.mappingName.toNativeUtf16();
    try {
      // GetLastError() is only meaningful when it is cleared first: another
      // FFI call in the app may have left ERROR_ALREADY_EXISTS (183) behind.
      bindings.setLastError(0);
      final mapping = bindings.createFileMapping(
        -1, // INVALID_HANDLE_VALUE: page-file backed
        nullptr,
        0x04, // PAGE_READWRITE
        0,
        MoonlightCameraShared.mappedBytes,
        name,
      );
      if (mapping == 0) {
        throw StateError(
          'Could not create the Moonlight Studio Camera shared memory '
          '(Windows error ${bindings.getLastError()}).',
        );
      }
      if (bindings.getLastError() == 183) {
        // ERROR_ALREADY_EXISTS. Opening the mapping would mean two writers
        // racing on the same sequence numbers, so refuse instead.
        bindings.closeHandle(mapping);
        throw StateError(
          'Moonlight Studio Camera is already in use by another Moonlight '
          'Studio session. Stop the other session and try again.',
        );
      }

      final view =
          bindings.mapViewOfFile(mapping, 0xF001F, 0, 0, 0); // FILE_MAP_ALL_ACCESS
      if (view == nullptr) {
        final error = bindings.getLastError();
        bindings.closeHandle(mapping);
        throw StateError(
          'Could not map the Moonlight Studio Camera shared memory '
          '(Windows error $error).',
        );
      }

      final writer = MoonlightCameraWriter._(mapping, view.cast<Uint8>());
      writer._initializeHeader();
      return writer;
    } finally {
      calloc.free(name);
    }
  }

  void _initializeHeader() {
    _u32(MoonlightCameraShared.magicOffset).value = MoonlightCameraShared.magic;
    _u32(MoonlightCameraShared.versionOffset).value =
        MoonlightCameraShared.version;
    _u32(MoonlightCameraShared.slotCountOffset).value =
        MoonlightCameraShared.slotCount;
    _u32(MoonlightCameraShared.slotBytesOffset).value =
        MoonlightCameraShared.slotBytes;
    _u32(MoonlightCameraShared.maxWidthOffset).value =
        MoonlightCameraShared.maxWidth;
    _u32(MoonlightCameraShared.maxHeightOffset).value =
        MoonlightCameraShared.maxHeight;
    _u32(MoonlightCameraShared.writerPidOffset).value = pid;
    _u32(MoonlightCameraShared.reserved0Offset).value = 0;
    heartbeat();
  }

  /// Refreshes the liveness timestamp the filter uses to distinguish "Studio
  /// is not running" from "Studio is running but has no frame yet".
  @override
  void heartbeat() {
    if (_closed) return;
    _i64(MoonlightCameraShared.heartbeatOffset).value = _nowMs();
  }

  /// Publishes one tightly packed BGRA frame.
  ///
  /// [bytes] must be exactly `width * height * 4` bytes. Frames larger than
  /// the contract's maximum are rejected rather than cropped.
  @override
  void write({
    required Uint8List bytes,
    required int width,
    required int height,
    DateTime? timestamp,
  }) {
    if (_closed) throw StateError('MoonlightCameraWriter is closed.');
    if (width <= 0 ||
        height <= 0 ||
        width > MoonlightCameraShared.maxWidth ||
        height > MoonlightCameraShared.maxHeight) {
      throw ArgumentError(
        'Moonlight Studio Camera supports up to '
        '${MoonlightCameraShared.maxWidth}x${MoonlightCameraShared.maxHeight}'
        '; got ${width}x$height.',
      );
    }
    final required = width * height * 4;
    if (bytes.length != required) {
      throw ArgumentError(
        'Moonlight Studio Camera expects $required BGRA bytes for '
        '${width}x$height, got ${bytes.length}.',
      );
    }

    final slot = _nextSlot;
    _nextSlot = (slot + 1) % MoonlightCameraShared.slotCount;
    final base = MoonlightCameraShared.headerBytes +
        slot * MoonlightCameraShared.slotSize;

    // Odd sequence: the reader must not publish this slot while it is being
    // filled. The previous even value in this slot is already stale.
    final odd = _sequence + 1;
    _i64(base + MoonlightCameraShared.sequenceOffset).value = odd;

    _u32(base + MoonlightCameraShared.widthOffset).value = width;
    _u32(base + MoonlightCameraShared.heightOffset).value = height;
    _u32(base + MoonlightCameraShared.strideOffset).value = width * 4;
    _u32(base + MoonlightCameraShared.formatOffset).value =
        MoonlightCameraShared.formatBgra;
    final stamp = timestamp ?? DateTime.now();
    _i64(base + MoonlightCameraShared.timestampOffset).value =
        stamp.microsecondsSinceEpoch * 10;

    final pixels = (_view + base + MoonlightCameraShared.pixelsOffset)
        .asTypedList(required);
    pixels.setRange(0, required, bytes);

    // Even sequence: complete. This is the publication point.
    final even = odd + 1;
    _i64(base + MoonlightCameraShared.sequenceOffset).value = even;
    _sequence = even;
    heartbeat();
  }

  /// Copies the newest complete frame back out of the mapping. Used by tests
  /// and by the in-app self check; returns null before the first frame.
  Uint8List? readBackLatestFrame() {
    if (_closed) return null;
    int best = -1;
    int bestSequence = 0;
    for (var i = 0; i < MoonlightCameraShared.slotCount; i++) {
      final base = MoonlightCameraShared.headerBytes +
          i * MoonlightCameraShared.slotSize;
      final sequence = _i64(base + MoonlightCameraShared.sequenceOffset).value;
      if (sequence <= 0 || sequence.isOdd) continue;
      if (sequence > bestSequence) {
        bestSequence = sequence;
        best = i;
      }
    }
    if (best < 0) return null;
    final base = MoonlightCameraShared.headerBytes +
        best * MoonlightCameraShared.slotSize;
    final width = _u32(base + MoonlightCameraShared.widthOffset).value;
    final height = _u32(base + MoonlightCameraShared.heightOffset).value;
    final bytes = width * height * 4;
    if (bytes <= 0 || bytes > MoonlightCameraShared.slotBytes) return null;
    return Uint8List.fromList(
      (_view + base + MoonlightCameraShared.pixelsOffset).asTypedList(bytes),
    );
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    final bindings = _bind();
    bindings.unmapViewOfFile(_view.cast<Void>());
    bindings.closeHandle(_mapping);
  }

  Pointer<Uint32> _u32(int offset) => (_view + offset).cast<Uint32>();

  Pointer<Int64> _i64(int offset) => (_view + offset).cast<Int64>();

  static int _nowMs() => _bind().getTickCount64() & 0x7FFFFFFFFFFFFFFF;

  static _Kernel32Bindings _bind() {
    if (_loadFailed) {
      throw StateError('kernel32.dll is unavailable.');
    }
    final existing = _kernel32;
    if (existing != null) return existing;
    try {
      final bindings = _Kernel32Bindings(DynamicLibrary.open('kernel32.dll'));
      _kernel32 = bindings;
      return bindings;
    } catch (_) {
      _loadFailed = true;
      rethrow;
    }
  }
}

class _Kernel32Bindings {
  _Kernel32Bindings(DynamicLibrary library)
      : createFileMapping = library.lookupFunction<
            _CreateFileMappingNative, _CreateFileMappingDart>(
            'CreateFileMappingW'),
        mapViewOfFile = library.lookupFunction<
            _MapViewOfFileNative, _MapViewOfFileDart>('MapViewOfFile'),
        unmapViewOfFile = library.lookupFunction<
            _UnmapViewOfFileNative, _UnmapViewOfFileDart>('UnmapViewOfFile'),
        closeHandle = library
            .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle'),
        getLastError = library
            .lookupFunction<_GetLastErrorNative, _GetLastErrorDart>(
            'GetLastError'),
        setLastError = library
            .lookupFunction<_SetLastErrorNative, _SetLastErrorDart>(
            'SetLastError'),
        getTickCount64 = library
            .lookupFunction<_GetTickCount64Native, _GetTickCount64Dart>(
            'GetTickCount64');

  final _CreateFileMappingDart createFileMapping;
  final _MapViewOfFileDart mapViewOfFile;
  final _UnmapViewOfFileDart unmapViewOfFile;
  final _CloseHandleDart closeHandle;
  final _GetLastErrorDart getLastError;
  final _SetLastErrorDart setLastError;
  final _GetTickCount64Dart getTickCount64;
}

typedef _CreateFileMappingNative = IntPtr Function(
  IntPtr file,
  Pointer<Void> attributes,
  Uint32 protect,
  Uint32 sizeHigh,
  Uint32 sizeLow,
  Pointer<Utf16> name,
);
typedef _CreateFileMappingDart = int Function(
  int file,
  Pointer<Void> attributes,
  int protect,
  int sizeHigh,
  int sizeLow,
  Pointer<Utf16> name,
);

typedef _MapViewOfFileNative = Pointer<Void> Function(
  IntPtr mapping,
  Uint32 access,
  Uint32 offsetHigh,
  Uint32 offsetLow,
  IntPtr viewSize,
);
typedef _MapViewOfFileDart = Pointer<Void> Function(
  int mapping,
  int access,
  int offsetHigh,
  int offsetLow,
  int viewSize,
);

typedef _UnmapViewOfFileNative = Int32 Function(Pointer<Void> view);
typedef _UnmapViewOfFileDart = int Function(Pointer<Void> view);

typedef _CloseHandleNative = Int32 Function(IntPtr handle);
typedef _CloseHandleDart = int Function(int handle);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

typedef _SetLastErrorNative = Void Function(Uint32 error);
typedef _SetLastErrorDart = void Function(int error);

typedef _GetTickCount64Native = Uint64 Function();
typedef _GetTickCount64Dart = int Function();
