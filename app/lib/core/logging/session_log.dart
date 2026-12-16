import 'dart:async';
import 'dart:collection';
import 'dart:io';

/// Append-only diagnostics log for one application run.
///
/// `flutter run` keeps its console output only in the terminal, so testers
/// lose the worker errors and health messages when a window closes or a
/// clipboard entry is overwritten. Important lines are mirrored here:
/// worker stdout/stderr, FFmpeg capture messages, health changes and
/// per-frame engine timings.
///
/// Writing is buffered and flushed from a periodic timer so the UI isolate
/// is never blocked on disk IO (a worker flooding stderr used to freeze the
/// window: its log tail stopped mid-line at `state -> starting`).
/// [flushSync] keeps a last-resort synchronous path for crash-time tails.
/// Logging must never break startup, so every file operation is guarded.
class SessionLog {
  SessionLog._();

  static RandomAccessFile? _file;
  static Directory? _directory;
  static String? _filePath;
  static int _bytesWritten = 0;

  /// Pending lines, newest last. Flushed in batches by [_flushTimer].
  static final Queue<String> _pending = Queue<String>();
  static Timer? _flushTimer;
  static bool _flushing = false;

  /// Flush cadence. Short enough that the log tail lags by <1 s in practice.
  static const _flushInterval = Duration(milliseconds: 250);

  /// Lines written synchronously per flush batch cap; larger backlogs wait
  /// for the next tick instead of monopolising the isolate.
  static const _maxLinesPerFlush = 200;

  /// 20 MB is far beyond a normal session; the cap only protects against a
  /// misbehaving component spamming the file.
  static const int _maxBytes = 20 * 1024 * 1024;

  static String? get filePath => _filePath;
  static String? get directoryPath => _directory?.path;

  static void start() {
    if (_file != null) return;
    try {
      final base =
          Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
      final directory = Directory(
        '$base${Platform.pathSeparator}MoonlightStudio'
        '${Platform.pathSeparator}logs',
      )..createSync(recursive: true);
      final now = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final stamp = '${now.year}${two(now.month)}${two(now.day)}-'
          '${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final file = File(
        '${directory.path}${Platform.pathSeparator}session-$stamp.log',
      );
      _file = file.openSync(mode: FileMode.write);
      _directory = directory;
      _filePath = file.path;
      _bytesWritten = 0;
      write(
        'app',
        'session start pid=$pid ${Platform.operatingSystemVersion} '
        'cwd=${Directory.current.path}',
      );
    } catch (_) {
      // Diagnostics are best-effort; never fail app startup for them.
      _file = null;
      _directory = null;
      _filePath = null;
    }
  }

  /// Appends one line. [source] is a short tag such as `inswapper`,
  /// `camera:ffmpeg` or `health`.
  ///
  /// Never touches disk directly: the line is queued and flushed in batches
  /// by a timer, so a chatty worker cannot stall the UI isolate with
  /// synchronous IO. Queued lines are dropped once the byte cap is hit.
  static void write(String source, String message) {
    if (_file == null || _bytesWritten >= _maxBytes) return;
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final timestamp = '${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.'
        '${now.millisecond.toString().padLeft(3, '0')}';
    final line = '[$timestamp] [$source] '
        '${message.replaceAll('\r\n', '\n')}\n';
    _pending.addLast(line);
    _bytesWritten += line.length;
    _flushTimer ??= Timer.periodic(_flushInterval, (_) => _flushPending());
  }

  /// Drains up to [_maxLinesPerFlush] queued lines. Runs on the timer tick;
  /// the actual write awaits the file so this never blocks the isolate.
  static Future<void> _flushPending() async {
    if (_flushing) return;
    final file = _file;
    if (file == null || _pending.isEmpty) return;
    _flushing = true;
    try {
      final batch = StringBuffer();
      var count = 0;
      while (_pending.isNotEmpty && count < _maxLinesPerFlush) {
        batch.write(_pending.removeFirst());
        count++;
      }
      await file.writeString(batch.toString());
      await file.flush();
    } catch (_) {
      // The file can disappear if the user cleans the folder mid-run.
      _file = null;
      _pending.clear();
    } finally {
      _flushing = false;
      if (_pending.isEmpty) {
        _flushTimer?.cancel();
        _flushTimer = null;
      }
    }
  }

  /// Synchronous last-resort flush (crash/shutdown paths only). Drains the
  /// whole queue in one `writeStringSync` so the tail survives; callers must
  /// accept the brief isolate block — this is not the per-line path.
  static void flushSync() {
    final file = _file;
    if (file == null || _pending.isEmpty) return;
    try {
      final batch = StringBuffer();
      while (_pending.isNotEmpty) {
        batch.write(_pending.removeFirst());
      }
      file.writeStringSync(batch.toString());
      file.flushSync();
    } catch (_) {
      _file = null;
      _pending.clear();
    }
  }

  /// Saves the health banner text next to the session log so it can be
  /// recovered even when the clipboard is overwritten. Returns the path, or
  /// null when logging is unavailable.
  static String? saveDiagnostics(String text) {
    final directory = _directory;
    if (directory == null) return null;
    try {
      final now = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final stamp = '${now.year}${two(now.month)}${two(now.day)}-'
          '${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final file = File(
        '${directory.path}${Platform.pathSeparator}diagnostics-$stamp.txt',
      );
      file.writeAsStringSync(text);
      write('diagnostics', 'saved ${file.path}');
      return file.path;
    } catch (_) {
      return null;
    }
  }

  static Future<void> stop() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    await _flushPending();
    final file = _file;
    _file = null;
    _pending.clear();
    if (file == null) return;
    try {
      await file.flush();
      await file.close();
    } catch (_) {
      // Nothing useful can be done while shutting down.
    }
  }
}
