import 'dart:io';

/// Append-only diagnostics log for one application run.
///
/// `flutter run` keeps its console output only in the terminal, so testers
/// lose the worker errors and health messages when a window closes or a
/// clipboard entry is overwritten. Important lines are mirrored here:
/// worker stdout/stderr, FFmpeg capture messages, health changes and
/// per-frame engine timings.
///
/// Writing is synchronous so the tail of the log survives a process crash.
/// Logging must never break startup, so every file operation is guarded.
class SessionLog {
  SessionLog._();

  static RandomAccessFile? _file;
  static Directory? _directory;
  static String? _filePath;
  static int _bytesWritten = 0;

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
  static void write(String source, String message) {
    final file = _file;
    if (file == null || _bytesWritten >= _maxBytes) return;
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final timestamp = '${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.'
        '${now.millisecond.toString().padLeft(3, '0')}';
    final line = '[$timestamp] [$source] '
        '${message.replaceAll('\r\n', '\n')}\n';
    try {
      file.writeStringSync(line);
      _bytesWritten += line.length;
    } catch (_) {
      // The file can disappear if the user cleans the folder mid-run.
      _file = null;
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
    final file = _file;
    _file = null;
    if (file == null) return;
    try {
      await file.flush();
      await file.close();
    } catch (_) {
      // Nothing useful can be done while shutting down.
    }
  }
}
