import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../core/logging/session_log.dart';
import '../../domain/models/engine_config.dart';
import '../runtime/runtime_paths.dart';
import '../runtime/system_python.dart';

class WorkerStateParser {
  static WorkerState? fromStdout(String line, WorkerState current) {
    if (current == WorkerState.degraded ||
        current == WorkerState.error ||
        current == WorkerState.stopped) {
      return null;
    }
    final statusLine = line.trim();
    if (statusLine.startsWith('LOADING_MODEL')) return WorkerState.loadingModel;
    if (statusLine.startsWith('DEGRADED')) return WorkerState.degraded;
    if (statusLine == 'READY') return WorkerState.ready;
    if (statusLine == 'PROCESSING') return WorkerState.processing;
    return null;
  }

  static WorkerState? fromStderr(String line) {
    if (line.toLowerCase().contains('traceback') || line.startsWith('FATAL ')) {
      return WorkerState.error;
    }
    return null;
  }
}

/// Starts, monitors, and cleanly tears down a Python worker subprocess.
/// One WorkerManager per worker (liveportrait / musetalk / wav2lip / ...) —
/// see python/workers/*.
class WorkerManager {
  final String workerName;
  final String pythonExecutable;

  /// Path to the worker's main.py, relative to the repository root (the
  /// folder containing `python/`). Resolved at start() — see
  /// _resolveScript for why this isn't just used as-is.
  final String scriptPath;
  final int port;
  final List<String> processArguments;

  /// Extra environment variables for the worker process. Merged with the
  /// parent environment (Flutter passes the parent env by default), so this
  /// only needs the keys that differ — see [onnxWorkerEnvironment].
  final Map<String, String> environment;

  Process? _process;
  final _stateController = StreamController<WorkerState>.broadcast();
  WorkerState _state = WorkerState.stopped;
  bool _exited = false;
  final Queue<String> _recentLog = Queue<String>();

  /// Rate limit for worker stdout/stderr → SessionLog. A cold MeanVC2 load
  /// floods thousands of short progress lines; even buffered logging cannot
  /// keep up, and the queue grows unbounded. State/error lines always pass;
  /// everything else is capped (see [_log]). The dropped count is reported
  /// once per second so the log stays honest about the gap.
  static const Duration _logWindow = Duration(seconds: 1);
  static const int _maxLogLinesPerWindow = 20;
  int _logLinesThisWindow = 0;
  int _logLinesDroppedThisWindow = 0;
  DateTime? _logWindowStart;

  /// Per-launch bearer token shared with the worker (M12). Generated fresh
  /// on every start() so a token leaked by one run never outlives it, and
  /// passed to the worker through MOONLIGHT_WORKER_TOKEN. The IPC client
  /// presents it as `Authorization: Bearer <token>`.
  String _authToken = '';
  String get authToken => _authToken;

  static String _newAuthToken() {
    final random = Random.secure();
    return List<String>.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  WorkerManager({
    required this.workerName,
    required this.scriptPath,
    required this.port,
    this.pythonExecutable = 'python',
    this.processArguments = const [],
    this.environment = const {},

    /// Directory to search upward from when resolving a bare command such as
    /// `python` to a repository `.venv`. MeanVC2 passes its checkout directory
    /// so it launches from its own isolated environment rather than the app's
    /// `.venv` (which lacks `torch`). Other workers omit it and use CWD.
    Directory? searchDirectory,
  }) : _searchDirectory = searchDirectory;

  final Directory? _searchDirectory;
  Directory? get searchDirectory => _searchDirectory;

  /// Resolves the interpreter used to launch a worker.
  ///
  /// An explicitly configured path always wins. This matters for engines that
  /// live in their own environment (MeanVC2, Seed-VC, Beatrice): the app's
  /// repository `.venv` must never replace a path the user configured, because
  /// that environment may not contain the model's dependencies.
  ///
  /// A bare command (`python`, `py`, ...) keeps the historical behaviour of
  /// preferring a repository `.venv` when one can be found, so development
  /// launches stay reproducible.
  static String resolvePythonExecutable(
    String configured, {
    Directory? startDirectory,
    bool? windows,
  }) {
    final trimmed = configured.trim();
    final isWindows = windows ?? Platform.isWindows;
    final looksLikePath = trimmed.contains('/') ||
        trimmed.contains('\\') ||
        (isWindows && trimmed.toLowerCase().endsWith('.exe')) ||
        (trimmed.isNotEmpty && File(trimmed).isAbsolute);
    if (looksLikePath) return trimmed;

    final discovered = _findRepositoryVenv(
      startDirectory ?? Directory.current.absolute,
      isWindows: isWindows,
    );
    if (discovered != null) return discovered;

    // Installed builds have no repository `.venv`. Prefer a runtime the model
    // manager downloaded, then one shipped beside the app, and only then fall
    // back to whatever `python` is on PATH.
    final managed = findManagedPythonExecutable(windows: isWindows);
    if (managed != null) return managed;

    final bundled = findBundledPythonExecutable(windows: isWindows);
    if (bundled != null) return bundled;

    // A system Python is the normal path for an installed build when the user
    // did not download the portable runtime. Return its absolute path so a
    // bare `python` that is not on PATH still works.
    final system = findSystemPythonExecutableSync(windows: isWindows);
    if (system != null) return system;

    if (trimmed.isNotEmpty) return trimmed;
    return isWindows ? 'python' : 'python3';
  }

  static String? _findRepositoryVenv(
    Directory start, {
    required bool isWindows,
  }) {
    var dir = start.absolute;
    while (dir != dir.parent) {
      final candidate = isWindows
          ? File('${dir.path}${Platform.pathSeparator}.venv'
              '${Platform.pathSeparator}Scripts'
              '${Platform.pathSeparator}python.exe')
          : File('${dir.path}${Platform.pathSeparator}.venv'
              '${Platform.pathSeparator}bin'
              '${Platform.pathSeparator}python');
      if (candidate.existsSync()) return candidate.path;
      dir = dir.parent;
    }
    return null;
  }

  String _resolvePythonExecutable() => WorkerManager.resolvePythonExecutable(
        pythonExecutable,
        startDirectory: _searchDirectory,
      );

  static bool _isPythonInterpreter(String executable) {
    final name = executable.replaceAll('\\', '/').split('/').last.toLowerCase();
    return name == 'python' ||
        name == 'python3' ||
        name == 'python.exe' ||
        name == 'python3.exe' ||
        (name.startsWith('python3.') && name.endsWith('.exe'));
  }

  Stream<WorkerState> get stateChanges => _stateController.stream;
  WorkerState get state => _state;

  /// True once the subprocess has terminated (crash or clean exit).
  bool get hasExited => _exited;

  /// Last ~15 lines of the worker's stdout/stderr, for error messages.
  String get recentLog => _recentLog.join('\n');

  /// Waits until the worker reports READY. A degraded worker is not valid
  /// for an engine configured to produce output.
  Future<void> waitUntilReady({
    Duration timeout = const Duration(minutes: 5),
  }) {
    if (_process == null) {
      throw StateError('$workerName worker has not been started.');
    }

    final completer = Completer<void>();
    void inspect(WorkerState state) {
      if (completer.isCompleted) return;
      if (state == WorkerState.ready) {
        completer.complete();
      } else if (state == WorkerState.degraded ||
          state == WorkerState.error ||
          state == WorkerState.stopped) {
        completer.completeError(StateError(
          '$workerName worker is not ready (state: ${state.name}).'
          '${recentLog.isEmpty ? '' : '\n$recentLog'}',
        ));
      }
    }

    final subscription = stateChanges.listen(inspect);
    inspect(_state);
    return completer.future
        .timeout(
          timeout,
          onTimeout: () => throw TimeoutException(
            '$workerName worker did not report READY within '
            '${timeout.inSeconds}s.'
            '${recentLog.isEmpty ? '' : '\n$recentLog'}',
          ),
        )
        .whenComplete(subscription.cancel);
  }

  void _setState(WorkerState s) {
    _state = s;
    SessionLog.write(workerName, 'state -> ${s.name}');
    _stateController.add(s);
  }

  static final RegExp _ansiEscape = RegExp(r'\x1B\[[0-9;]*[A-Za-z]');

  void _log(String line) {
    // ONNX Runtime writes colour codes to stderr; keep the log readable.
    final trimmed = line.replaceAll(_ansiEscape, '').trim();
    if (trimmed.isEmpty) return;
    _recentLog.addLast(trimmed);
    while (_recentLog.length > 15) {
      _recentLog.removeFirst();
    }
    // Skip lines that are pure progress-bar churn (carriage-return updates,
    // === bars). State/error lines always reach the session log; the rest is
    // rate-limited so a flooding worker cannot stall the UI isolate (the
    // original freeze: log tail stopped at `state -> starting`).
    final isProgressChurn =
        trimmed.length >= 240 || trimmed.contains('\r');
    // "error" is matched case-sensitively on purpose: a case-insensitive
    // match also caught benign lines such as "0 errors" or "error_rate",
    // which let a chatty worker bypass the rate limit entirely.
    final isImportant = trimmed.startsWith('READY') ||
        trimmed.startsWith('LOADING_MODEL') ||
        trimmed.startsWith('DEGRADED') ||
        trimmed.startsWith('PROCESSING') ||
        trimmed.contains('Traceback') ||
        trimmed.contains('Error') ||
        trimmed.contains('ERROR');
    if (!isProgressChurn && (isImportant || _withinLogBudget())) {
      SessionLog.write(workerName, trimmed);
    }
    // No print() here: in a release build stdout is a pipe nobody drains, and
    // a worker that floods it (tqdm, JIT traces) blocks on a full pipe, which
    // stalls the worker and freezes the UI. SessionLog is the only sink.
  }

  /// True while this worker is under its per-second session-log budget.
  /// When a window rolls over with drops, one summary line is emitted first
  /// so the gap is visible instead of silent.
  bool _withinLogBudget() {
    final now = DateTime.now();
    final start = _logWindowStart;
    if (start == null || now.difference(start) >= _logWindow) {
      if (_logLinesDroppedThisWindow > 0) {
        SessionLog.write(
          workerName,
          '…($_logLinesDroppedThisWindow log lines suppressed in '
          'the last ${_logWindow.inSeconds}s)',
        );
      }
      _logWindowStart = now;
      _logLinesThisWindow = 0;
      _logLinesDroppedThisWindow = 0;
    }
    if (_logLinesThisWindow >= _maxLogLinesPerWindow) {
      _logLinesDroppedThisWindow++;
      return false;
    }
    _logLinesThisWindow++;
    return true;
  }

  /// `flutter run` executes with the app/ folder as the working directory,
  /// but python/ lives next to app/, not inside it — so a plain relative
  /// path like "python/workers/x/main.py" points at nothing. Walk up from
  /// the working directory until the script is found.
  ///
  /// Installed builds also check the executable's own folder first, so a
  /// launch that did not inherit `{app}` as its working directory still finds
  /// the staged `python/` tree.
  String _resolveScript() {
    final separator = Platform.pathSeparator;
    final nextToExe = File(
      '${applicationDirectory().path}$separator$scriptPath',
    );
    if (nextToExe.existsSync()) return nextToExe.path;

    var dir = Directory.current.absolute;
    for (var i = 0; i < 8; i++) {
      final candidate = File('${dir.path}$separator$scriptPath');
      if (candidate.existsSync()) return candidate.path;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    throw StateError(
      'Could not find $scriptPath searching upward from ${Directory.current.path}. '
      'The python/ worker scripts are missing from this installation. '
      'Reinstall Moonlight Studio, or run the app from inside the '
      'moonlight-studio repository.',
    );
  }

  Future<void> start() async {
    _setState(WorkerState.starting);
    _exited = false;
    _recentLog.clear();
    final script = _resolveScript();
    _authToken = _newAuthToken();
    final workerEnvironment = <String, String>{
      ...environment,
      'MOONLIGHT_WORKER_TOKEN': _authToken,
    };

    // '-u' forces unbuffered stdout/stderr. Several workers (MeanVC2's
    // upstream run_rt.py in particular) use bare print() without
    // flush=True; with a pipe instead of a console Python block-buffers
    // those lines, so progress and even READY/LOADING_MODEL state lines
    // only appear at exit or when the buffer fills (seen as
    // 'stops at state -> starting' on a cold machine). Force unbuffered
    // via both argv and env for safety.
    final pythonExecutableResolved = _resolvePythonExecutable();
    final pythonArguments = <String>[
      if (_isPythonInterpreter(pythonExecutableResolved)) '-u',
      script,
      '--port',
      '$port',
      ...processArguments,
    ];
    _process = await Process.start(
      pythonExecutableResolved,
      pythonArguments,
      environment: <String, String>{
        ...workerEnvironment,
        if (!workerEnvironment.containsKey('PYTHONUNBUFFERED'))
          'PYTHONUNBUFFERED': '1',
      },
    );

    _process!.stdout
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      _parseStdoutForState(line);
      _log(line);
    });
    _process!.stderr
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      _log(line);
      final nextState = WorkerStateParser.fromStderr(line);
      if (nextState != null) _setState(nextState);
    });

    unawaited(_process!.exitCode.then((code) {
      _exited = true;
      if (_state != WorkerState.stopped) {
        _setState(code == 0 ? WorkerState.stopped : WorkerState.error);
        if (code != 0) _log('worker exited with code $code');
      }
    }));
  }

  void _parseStdoutForState(String line) {
    final nextState = WorkerStateParser.fromStdout(line, _state);
    if (nextState != null) _setState(nextState);
  }

  Future<void> stop() async {
    _setState(WorkerState.stopped);
    final process = _process;
    if (process == null) return;
    process.kill();
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(const Duration(seconds: 3));
    }
    if (identical(_process, process)) _process = null;
  }

  Future<void> restart() async {
    await stop();
    await start();
  }
}
