import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Cheap, in-process Windows system counters.
///
/// `wmic` was removed from recent Windows builds and spawning a process every
/// two seconds was wasteful anyway. `GetSystemTimes` and `GlobalMemoryStatusEx`
/// are stable kernel32 APIs available on every supported Windows version.
class SystemCounters {
  final double? cpuPercent;
  final double? usedMemoryMb;
  final double? totalMemoryMb;

  const SystemCounters({
    this.cpuPercent,
    this.usedMemoryMb,
    this.totalMemoryMb,
  });
}

class WindowsSystemMetrics {
  static final bool _supported = Platform.isWindows;

  _SystemTimes? _previous;
  bool _bindingsFailed = false;

  _GetSystemTimesDart? _getSystemTimes;
  _GlobalMemoryStatusExDart? _globalMemoryStatusEx;

  /// Returns null when the platform is not Windows or the bindings are
  /// unavailable. CPU is null on the first call (no delta yet).
  SystemCounters? sample() {
    if (!_supported || _bindingsFailed) return null;
    try {
      _loadBindings();
      final times = _readSystemTimes();
      double? cpuPercent;
      final previous = _previous;
      _previous = times;
      if (previous != null) {
        final kernelDelta = times.kernel - previous.kernel;
        final userDelta = times.user - previous.user;
        final idleDelta = times.idle - previous.idle;
        final total = kernelDelta + userDelta;
        if (total > 0) {
          final busy = total - idleDelta;
          cpuPercent = (busy / total * 100).clamp(0, 100).toDouble();
        }
      }

      final memory = _readMemory();
      return SystemCounters(
        cpuPercent: cpuPercent,
        usedMemoryMb: memory == null ? null : memory.$1 - memory.$2,
        totalMemoryMb: memory?.$1,
      );
    } catch (_) {
      _bindingsFailed = true;
      return null;
    }
  }

  void _loadBindings() {
    if (_getSystemTimes != null) return;
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    _getSystemTimes = kernel32.lookupFunction<
        _GetSystemTimesNative, _GetSystemTimesDart>('GetSystemTimes');
    _globalMemoryStatusEx = kernel32.lookupFunction<
        _GlobalMemoryStatusExNative, _GlobalMemoryStatusExDart>(
        'GlobalMemoryStatusEx');
  }

  _SystemTimes _readSystemTimes() {
    final buffer = calloc<Uint64>(3);
    try {
      final ok = _getSystemTimes!(buffer, buffer + 1, buffer + 2);
      if (ok == 0) throw StateError('GetSystemTimes failed');
      return _SystemTimes(
        idle: buffer.elementAt(0).value,
        kernel: buffer.elementAt(1).value,
        user: buffer.elementAt(2).value,
      );
    } finally {
      calloc.free(buffer);
    }
  }

  /// Returns (totalMb, availableMb).
  (double, double)? _readMemory() {
    const size = 64; // sizeof(MEMORYSTATUSEX)
    final buffer = calloc<Uint8>(size);
    try {
      buffer.cast<Uint32>().value = size;
      final ok = _globalMemoryStatusEx!(buffer);
      if (ok == 0) return null;
      // dwLength(4) + dwMemoryLoad(4), then ullTotalPhys, ullAvailPhys.
      final totalBytes = (buffer + 8).cast<Uint64>().value;
      final availableBytes = (buffer + 16).cast<Uint64>().value;
      return (totalBytes / (1024 * 1024), availableBytes / (1024 * 1024));
    } finally {
      calloc.free(buffer);
    }
  }
}

class _SystemTimes {
  final int idle;
  final int kernel;
  final int user;

  const _SystemTimes({
    required this.idle,
    required this.kernel,
    required this.user,
  });
}

typedef _GetSystemTimesDart = int Function(
  Pointer<Uint64> lpIdleTime,
  Pointer<Uint64> lpKernelTime,
  Pointer<Uint64> lpUserTime,
);
typedef _GlobalMemoryStatusExDart = int Function(Pointer<Uint8> lpBuffer);

typedef _GetSystemTimesNative = Int32 Function(
  Pointer<Uint64> lpIdleTime,
  Pointer<Uint64> lpKernelTime,
  Pointer<Uint64> lpUserTime,
);
typedef _GlobalMemoryStatusExNative = Int32 Function(Pointer<Uint8> lpBuffer);
