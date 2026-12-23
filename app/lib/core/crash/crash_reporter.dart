import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Crash capture, recovery prompt and email crash reports.
///
/// Uncaught framework and isolate errors are written to a crash dump in the
/// app support folder. On the next launch [scanForPendingReports] finds them
/// so the shell can offer to email the report to support or discard it.
class CrashReporter {
  CrashReporter._();

  static final CrashReporter instance = CrashReporter._();

  /// Support mailbox crash reports are sent to.
  static const String supportEmail = 'moonlight-support@aerovyx.net';

  static const String _folderName = 'crash-reports';

  Future<Directory> _crashDirectory() async {
    final root = await getApplicationSupportDirectory();
    return Directory('${root.path}${Platform.pathSeparator}$_folderName');
  }

  /// Installs the global error hooks. Call once from `main` before `runApp`.
  void install() {
    FlutterError.onError = (details) {
      // Keep the default console output, then record the dump.
      FlutterError.dumpErrorToConsole(details);
      _writeDump('framework', details.exceptionAsString(), details.stack);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      _writeDump('isolate', error.toString(), stack);
      return true;
    };
  }

  /// Wraps [body] so uncaught async errors are also captured.
  Future<void> runGuarded(FutureOr<void> Function() body) async {
    await runZonedGuarded<Future<void>>(
      () async => body(),
      (error, stack) => _writeDump('zone', error.toString(), stack),
    );
  }

  Future<void> _writeDump(
    String source,
    String error,
    StackTrace? stack,
  ) async {
    try {
      final dir = await _crashDirectory();
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final now = DateTime.now();
      final name =
          'crash-${now.millisecondsSinceEpoch}.json';
      final report = <String, dynamic>{
        'source': source,
        'time': now.toIso8601String(),
        'error': error,
        'stack': stack?.toString() ?? '',
        'sent': false,
      };
      await File('${dir.path}${Platform.pathSeparator}$name')
          .writeAsString(jsonEncode(report));
    } catch (_) {
      // A crash reporter that itself throws must never take the app down.
    }
  }

  /// Crash dumps written since the last successful launch scan.
  Future<List<CrashReportFile>> scanForPendingReports() async {
    try {
      final dir = await _crashDirectory();
      if (!dir.existsSync()) return const [];
      final reports = <CrashReportFile>[];
      await for (final entity in dir.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        try {
          final data =
              jsonDecode(await entity.readAsString()) as Map<String, dynamic>;
          if (data['sent'] == true) continue;
          reports.add(
            CrashReportFile(
              file: entity,
              time: DateTime.tryParse('${data['time']}') ??
                  DateTime.fromMillisecondsSinceEpoch(0),
              summary: '${data['error']}',
            ),
          );
        } catch (_) {
          // Corrupt dump: drop it rather than prompt about it.
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
      reports.sort((a, b) => b.time.compareTo(a.time));
      return reports;
    } catch (_) {
      return const [];
    }
  }

  /// Marks every pending dump as handled so the prompt does not repeat.
  Future<void> dismissAll() async {
    try {
      final dir = await _crashDirectory();
      if (!dir.existsSync()) return;
      await for (final entity in dir.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        try {
          final data =
              jsonDecode(await entity.readAsString()) as Map<String, dynamic>;
          data['sent'] = true;
          await entity.writeAsString(jsonEncode(data));
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Builds an .eml with the dump attached and hands it to the default mail
  /// client addressed to [supportEmail]. Returns false if the mail client
  /// could not be started.
  Future<bool> sendReportByEmail(CrashReportFile report) async {
    if (!Platform.isWindows) return false;
    try {
      final bytes = await report.file.readAsBytes();
      final attachment = base64.encode(bytes);
      final boundary = '----moonlight-crash-${report.file.path.hashCode}';
      final lines = <String>[
        'To: $supportEmail',
        'Subject: Moonlight Studio crash report '
            '(${report.time.toIso8601String()})',
        'MIME-Version: 1.0',
        'Content-Type: multipart/mixed; boundary="$boundary"',
        '',
        '--$boundary',
        'Content-Type: text/plain; charset=utf-8',
        '',
        'Moonlight Studio crashed on this machine.',
        'Time: ${report.time.toIso8601String()}',
        '',
        report.summary,
        '',
        '--$boundary',
        'Content-Type: application/json; name=crash.json',
        'Content-Disposition: attachment; filename=crash.json',
        'Content-Transfer-Encoding: base64',
        '',
        attachment,
        '',
        '--$boundary--',
        '',
      ];
      final dir = await _crashDirectory();
      final eml = File(
        '${dir.path}${Platform.pathSeparator}'
        'crash-report-${report.file.path.hashCode}.eml',
      );
      await eml.writeAsString(lines.join('\r\n'), flush: true);
      final result = await Process.run(
        'cmd',
        ['/c', 'start', '', eml.path],
      );
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }
}

class CrashReportFile {
  final File file;
  final DateTime time;
  final String summary;

  const CrashReportFile({
    required this.file,
    required this.time,
    required this.summary,
  });
}