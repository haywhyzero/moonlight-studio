import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'runtime_paths.dart';
import 'system_python.dart';

/// Stage of a per-engine Python environment build.
enum PythonSetupPhase { preparing, creatingEnvironment, installing, done }

class PythonSetupProgress {
  final PythonSetupPhase phase;

  /// A short line suitable for a status label, e.g. a pip "Collecting" line.
  final String message;

  const PythonSetupProgress(this.phase, this.message);
}

class PythonSetupException implements Exception {
  final String message;

  const PythonSetupException(this.message);

  @override
  String toString() => message;
}

class PythonSetupCancelled implements Exception {
  const PythonSetupCancelled();

  @override
  String toString() => 'Python environment setup was cancelled.';
}

class PythonCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

typedef PythonLineHandler = void Function(String line);

/// Resolves an installed interpreter for [requirement], or null when the
/// machine only has a portable/bundled runtime.
typedef SystemPythonResolver = Future<String?> Function(
  PythonRequirement requirement,
);

/// Runs `executable arguments`, forwarding merged stdout/stderr lines.
///
/// Injectable so tests can record the command line without spawning pip.
typedef PythonProcessRunner = Future<int> Function(
  String executable,
  List<String> arguments, {
  PythonLineHandler? onLine,
  bool Function()? isCancelled,
});

/// Creates the isolated virtual environment each worker needs.
///
/// The setup ships no site-packages. Pip installs a published requirements
/// file into `engines\<installDir>\.venv`, which sits beside the engine's
/// files and is deleted with it. Per-engine environments avoid the conflicting
/// pins the engines carry (Wav2Lip's numpy 1.17 vs LivePortrait's 1.26).
class PythonEnvironmentManager {
  PythonEnvironmentManager({
    required this.enginesRoot,
    Directory? appDirectory,
    PythonProcessRunner? runner,
    SystemPythonResolver? systemPythonResolver,
  })  : _appDirectory = appDirectory,
        _runner = runner ?? _defaultRunner,
        _systemPythonResolver =
            systemPythonResolver ?? _defaultSystemPythonResolver;

  final Directory enginesRoot;
  final Directory? _appDirectory;
  final PythonProcessRunner _runner;
  final SystemPythonResolver _systemPythonResolver;

  static Future<String?> _defaultSystemPythonResolver(
    PythonRequirement requirement,
  ) async {
    final python = await SystemPythonFinder().findCompatible(requirement);
    return python?.executable;
  }

  Directory venvDirectory(String installDir) => Directory(
        _joinAll([enginesRoot.path, installDir, '.venv']),
      );

  /// True once the environment's interpreter exists. Package completeness is
  /// verified by the engine's own startup / environment probe.
  bool isReady(String installDir) =>
      managedEnginePython(installDir, enginesRoot: enginesRoot) != null;

  /// Creates the environment and installs [requirementsStem].txt.
  Future<void> setup({
    required String installDir,
    required String requirementsStem,
    PythonCancelToken? cancel,
    void Function(PythonSetupProgress progress)? onProgress,
  }) async {
    void report(PythonSetupPhase phase, String message) =>
        onProgress?.call(PythonSetupProgress(phase, message));

    void checkCancelled() {
      if (cancel?.isCancelled ?? false) throw const PythonSetupCancelled();
    }

    report(PythonSetupPhase.preparing, 'Locating the requirements file...');
    final requirements = _requirementsFile(requirementsStem);
    if (requirements == null) {
      throw PythonSetupException(
        'python/requirements/$requirementsStem.txt is missing from this '
        'installation. Reinstall Moonlight Studio, then try again.',
      );
    }

    report(PythonSetupPhase.preparing, 'Locating the Python runtime...');
    final requirement = pythonRequirementForStem(requirementsStem);
    // A compatible system Python is preferred so an existing 3.12 install is
    // used instead of forcing a portable download. The portable and bundled
    // runtimes remain the fallback for machines with no Python, and for the
    // legacy engines whose pins still stop at 3.11.
    final base = await _systemPythonResolver(requirement) ??
        findManagedPythonExecutable(enginesRoot: enginesRoot) ??
        findBundledPythonExecutable(
          appDirectory: _appDirectory ?? applicationDirectory(),
        );
    if (base == null) {
      throw PythonSetupException(
        'No compatible Python was found (${requirement.label}). Install '
        'Python from python.org, or install the portable runtime from the '
        'Models tab, then set up this engine again.',
      );
    }

    final venv = venvDirectory(installDir);
    if (!venv.existsSync()) {
      report(
        PythonSetupPhase.creatingEnvironment,
        'Creating the isolated environment...',
      );
      await _runOrThrow(
        base,
        ['-m', 'venv', venv.path],
        cancel: cancel,
        summary: 'Could not create the Python environment',
      );
      checkCancelled();
    }

    final python = managedEnginePython(
      installDir,
      enginesRoot: enginesRoot,
    );
    if (python == null) {
      throw const PythonSetupException(
        'The Python environment was created but its interpreter is missing.',
      );
    }

    // A current pip matters for wheels that use newer metadata; a failure here
    // is not fatal because the runtime may already ship a usable pip.
    try {
      report(PythonSetupPhase.installing, 'Updating pip...');
      await _runOrThrow(
        python,
        [
          '-m',
          'pip',
          'install',
          '--upgrade',
          'pip',
          '--disable-pip-version-check'
        ],
        cancel: cancel,
        summary: 'Could not update pip',
      );
    } on PythonSetupException {
      if (cancel?.isCancelled ?? false) rethrow;
    }
    checkCancelled();

    report(
      PythonSetupPhase.installing,
      'Installing $requirementsStem.txt. This can take several minutes...',
    );
    await _runOrThrow(
      python,
      [
        '-m',
        'pip',
        'install',
        '--disable-pip-version-check',
        '-r',
        requirements,
      ],
      cancel: cancel,
      summary: 'Installing the Python packages failed',
      onLine: (line) => report(PythonSetupPhase.installing, line),
    );
    checkCancelled();
    report(PythonSetupPhase.done, 'Python environment ready.');
  }

  /// Removes the engine's environment without touching its model files.
  Future<void> remove(String installDir) async {
    final directory = venvDirectory(installDir);
    if (!directory.existsSync()) return;
    try {
      await directory.delete(recursive: true);
    } on FileSystemException catch (error) {
      throw PythonSetupException(
        'Could not delete ${directory.path}: ${error.message}. Close any app '
        'that is using this environment and try again.',
      );
    }
  }

  Future<void> _runOrThrow(
    String executable,
    List<String> arguments, {
    PythonCancelToken? cancel,
    required String summary,
    void Function(String line)? onLine,
  }) async {
    final recent = <String>[];
    final code = await _runner(
      executable,
      arguments,
      isCancelled: () => cancel?.isCancelled ?? false,
      onLine: (line) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return;
        recent.add(trimmed);
        while (recent.length > 20) {
          recent.removeAt(0);
        }
        onLine?.call(trimmed);
      },
    );
    if (cancel?.isCancelled ?? false) throw const PythonSetupCancelled();
    if (code != 0) {
      final detail = recent.isEmpty ? '' : ': ${recent.join(' | ')}';
      throw PythonSetupException('$summary (exit $code)$detail');
    }
  }

  String? _requirementsFile(String stem) {
    final relative = _joinAll(['python', 'requirements', '$stem.txt']);
    final roots = <String>[
      if (_appDirectory != null) _appDirectory.path,
      applicationDirectory().path,
      Directory.current.absolute.path,
    ];
    for (final root in roots) {
      var directory = Directory(root);
      for (var i = 0; i < 10; i++) {
        final candidate = File(_joinAll([directory.path, relative]));
        if (candidate.existsSync()) return candidate.path;
        final parent = directory.parent;
        if (parent.path == directory.path) break;
        directory = parent;
      }
    }
    return null;
  }

  static Future<int> _defaultRunner(
    String executable,
    List<String> arguments, {
    PythonLineHandler? onLine,
    bool Function()? isCancelled,
  }) async {
    final process = await Process.start(executable, arguments);
    void emit(String line) {
      if (isCancelled?.call() ?? false) {
        process.kill();
      }
      if (line.trim().isNotEmpty) onLine?.call(line);
    }

    final stdout = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(emit);
    final stderr = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(emit);
    final code = await process.exitCode;
    await stdout.cancel();
    await stderr.cancel();
    return code;
  }
}

String _joinAll(List<String> parts) => parts.join(Platform.pathSeparator);
