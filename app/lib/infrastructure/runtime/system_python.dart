import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A Python 3 interpreter that is already installed on the machine.
///
/// Unlike the portable runtime the model manager can download, these are
/// discovered at runtime. The app prefers a compatible interpreter so a user
/// who already has Python 3.12 is not forced to download a second copy.
class SystemPython {
  final String executable;
  final int major;
  final int minor;

  /// Where the interpreter was found, for example `PATH` or `py launcher`.
  final String source;

  const SystemPython({
    required this.executable,
    required this.major,
    required this.minor,
    this.source = '',
  });

  String get version => '$major.$minor';

  String get label => 'Python $version';
}

/// The Python versions an engine's published requirements support.
///
/// Most engines pin wheels that work on 3.10–3.12. The legacy lip-sync stacks
/// (Wav2Lip and MuseTalk) still pin packages that do not build on 3.12, so
/// they stay on 3.10–3.11 and fall back to the portable 3.11 runtime.
class PythonRequirement {
  final int minMinor;
  final int maxMinor;

  const PythonRequirement({this.minMinor = 10, this.maxMinor = 12});

  static const standard = PythonRequirement();
  static const legacy = PythonRequirement(minMinor: 10, maxMinor: 11);

  bool accepts(SystemPython python) =>
      python.major == 3 && python.minor >= minMinor && python.minor <= maxMinor;

  String get label => 'Python 3.$minMinor–3.$maxMinor';
}

/// Maps a `python/requirements/<stem>.txt` file to its supported range.
PythonRequirement pythonRequirementForStem(String? stem) {
  switch ((stem ?? '').trim().toLowerCase()) {
    case 'wav2lip':
    case 'musetalk':
      return PythonRequirement.legacy;
    default:
      return PythonRequirement.standard;
  }
}

/// Runs a process. Injectable so discovery can be tested without Python.
typedef PythonProbeRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// Finds Python 3 interpreters that are already on the machine.
///
/// The probe asks the interpreter for its version and its real executable
/// path, which also filters out the Microsoft Store `WindowsApps` alias: that
/// stub opens the Store instead of printing a version.
class SystemPythonFinder {
  SystemPythonFinder({
    bool? windows,
    Map<String, String>? environment,
    PythonProbeRunner? run,
    this.timeout = const Duration(seconds: 8),
  })  : _windows = windows ?? Platform.isWindows,
        _environment = environment ?? Platform.environment,
        _run = run ?? _defaultRun;

  final bool _windows;
  final Map<String, String> _environment;
  final PythonProbeRunner _run;
  final Duration timeout;

  /// Every working Python 3, newest minor version first.
  Future<List<SystemPython>> discover() async {
    final found = <String, SystemPython>{};
    for (final candidate in _candidates()) {
      final python = await _probe(candidate);
      if (python == null) continue;
      final key = _normalize(python.executable);
      found.putIfAbsent(key, () => python);
    }
    final result = found.values.toList(growable: false);
    result.sort((a, b) {
      final major = b.major.compareTo(a.major);
      if (major != 0) return major;
      return b.minor.compareTo(a.minor);
    });
    return result;
  }

  /// The newest interpreter that satisfies [requirement], or null.
  Future<SystemPython?> findCompatible(PythonRequirement requirement) async {
    for (final python in await discover()) {
      if (requirement.accepts(python)) return python;
    }
    return null;
  }

  /// The newest Python 3, even when it is outside every engine's range.
  ///
  /// Used only for the "Python runtime" status row, so the user can see that
  /// Python exists even when it is too new for the pinned engine wheels.
  Future<SystemPython?> findAny() async {
    final all = await discover();
    return all.isEmpty ? null : all.first;
  }

  List<_Candidate> _candidates() {
    final result = <_Candidate>[];
    void add(String executable, List<String> prefix, String source) {
      final value = executable.trim();
      if (value.isEmpty) return;
      result.add(_Candidate(value, prefix, source));
    }

    if (_windows) {
      // Use the full path from PATH instead of a bare `python`: on Windows the
      // first `python` is often the Microsoft Store alias, which opens the
      // Store instead of printing a version.
      for (final directory in (_environment['PATH'] ?? '').split(';')) {
        final root = directory.trim();
        if (root.isEmpty || _isStoreAlias(root)) continue;
        for (final name in const ['python.exe', 'python3.exe']) {
          final executable = _join(root, name);
          if (File(executable).existsSync()) {
            add(executable, const [], 'PATH');
          }
        }
      }
      // The launcher resolves the default Python 3 without relying on PATH.
      add('py', const ['-3'], 'py launcher');
      for (final root in _windowsInstallRoots()) {
        final directory = Directory(root);
        if (!directory.existsSync()) continue;
        try {
          for (final entry in directory.listSync(followLinks: false)) {
            if (entry is! Directory) continue;
            final name = entry.uri.pathSegments
                .where((segment) => segment.isNotEmpty)
                .last;
            if (!RegExp(r'^Python3\d+$').hasMatch(name)) continue;
            final executable = _join(entry.path, 'python.exe');
            if (File(executable).existsSync()) {
              add(executable, const [], 'installed');
            }
          }
        } catch (_) {
          // An unreadable Program Files folder just means "not found here".
        }
      }
    } else {
      add('python3', const [], 'PATH');
      add('python', const [], 'PATH');
    }
    return result;
  }

  Iterable<String> _windowsInstallRoots() sync* {
    final local = _environment['LOCALAPPDATA']?.trim();
    final programFiles = _environment['PROGRAMFILES']?.trim();
    final programFilesX86 = _environment['PROGRAMFILES(X86)']?.trim();
    final systemDrive = _environment['SystemDrive']?.trim();
    if (local != null && local.isNotEmpty) {
      yield _join(_join(local, 'Programs'), 'Python');
    }
    if (programFiles != null && programFiles.isNotEmpty) {
      yield _join(programFiles, 'Python');
    }
    if (programFilesX86 != null && programFilesX86.isNotEmpty) {
      yield _join(programFilesX86, 'Python');
    }
    yield _join(
      systemDrive == null || systemDrive.isEmpty ? 'C:' : systemDrive,
      'Python',
    );
  }

  Future<SystemPython?> _probe(_Candidate candidate) async {
    if (_windows && _isStoreAlias(candidate.executable)) return null;
    try {
      final result = await _run(
        candidate.executable,
        [
          ...candidate.prefix,
          '-c',
          'import sys; print(sys.version_info[0]); '
              'print(sys.version_info[1]); print(sys.executable)',
        ],
      ).timeout(timeout);
      if (result.exitCode != 0) return null;
      final lines = const LineSplitter()
          .convert(result.stdout.toString())
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList(growable: false);
      if (lines.length < 3) return null;
      final major = int.tryParse(lines[0]);
      final minor = int.tryParse(lines[1]);
      final executable = lines[2];
      if (major == null || major != 3 || minor == null || executable.isEmpty) {
        return null;
      }
      if (_windows && _isStoreAlias(executable)) return null;
      return SystemPython(
        executable: executable,
        major: major,
        minor: minor,
        source: candidate.source,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<ProcessResult> _defaultRun(
    String executable,
    List<String> arguments,
  ) =>
      Process.run(executable, arguments);

  String _normalize(String path) {
    final absolute = File(path).absolute.path;
    return _windows ? absolute.toLowerCase() : absolute;
  }
}

/// A synchronous best-effort interpreter lookup for code paths that cannot
/// await a probe, such as `WorkerManager.resolvePythonExecutable`.
///
/// It only checks the usual locations; [SystemPythonFinder] is authoritative
/// when a version check is possible.
String? findSystemPythonExecutableSync({
  bool? windows,
  Map<String, String>? environment,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final env = environment ?? Platform.environment;
  if (isWindows) {
    for (final directory in (env['PATH'] ?? '').split(';')) {
      final root = directory.trim();
      if (root.isEmpty || _isStoreAlias(root)) continue;
      final executable = _join(root, 'python.exe');
      if (File(executable).existsSync()) return executable;
    }
    final local = env['LOCALAPPDATA']?.trim();
    final programFiles = env['PROGRAMFILES']?.trim();
    final programFilesX86 = env['PROGRAMFILES(X86)']?.trim();
    final systemDrive = env['SystemDrive']?.trim();
    final roots = <String>[
      if (local != null && local.isNotEmpty)
        _join(_join(local, 'Programs'), 'Python'),
      if (programFiles != null && programFiles.isNotEmpty)
        _join(programFiles, 'Python'),
      if (programFilesX86 != null && programFilesX86.isNotEmpty)
        _join(programFilesX86, 'Python'),
      _join(
        systemDrive == null || systemDrive.isEmpty ? 'C:' : systemDrive,
        'Python',
      ),
    ];
    final matches = <String>[];
    for (final root in roots) {
      final directory = Directory(root);
      if (!directory.existsSync()) continue;
      try {
        for (final entry in directory.listSync(followLinks: false)) {
          if (entry is! Directory) continue;
          final name = entry.uri.pathSegments
              .where((segment) => segment.isNotEmpty)
              .last;
          if (!RegExp(r'^Python3\d+$').hasMatch(name)) continue;
          final executable = _join(entry.path, 'python.exe');
          if (File(executable).existsSync()) matches.add(executable);
        }
      } catch (_) {
        // Ignore unreadable folders.
      }
    }
    if (matches.isNotEmpty) {
      // Prefer the highest minor version. The folder name carries it.
      matches.sort((a, b) => b.toLowerCase().compareTo(a.toLowerCase()));
      return matches.first;
    }
    return null;
  }
  for (final name in const ['python3', 'python']) {
    for (final directory in (env['PATH'] ?? '').split(':')) {
      final root = directory.trim();
      if (root.isEmpty) continue;
      final executable = _join(root, name);
      if (File(executable).existsSync()) return executable;
    }
  }
  return null;
}

bool _isStoreAlias(String path) {
  final normalized = path.toLowerCase().replaceAll('/', '\\');
  return normalized.contains('\\windowsapps\\') ||
      normalized.endsWith('\\windowsapps');
}

String _join(String root, String child) {
  if (root.endsWith(Platform.pathSeparator)) return '$root$child';
  return '$root${Platform.pathSeparator}$child';
}

class _Candidate {
  final String executable;
  final List<String> prefix;
  final String source;

  const _Candidate(this.executable, this.prefix, this.source);
}
