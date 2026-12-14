import 'dart:io';

import 'system_python.dart';

/// Where downloaded engines and runtimes live for the current user.
///
/// Model weights, portable Python, FFmpeg, and any other multi-gigabyte
/// payload live here instead of `{app}` so app upgrades never overwrite them,
/// and a standard user can manage them without admin rights. The uninstaller
/// offers to delete this folder.
Directory defaultEnginesRoot() {
  final separator = Platform.pathSeparator;
  final localAppData = Platform.environment['LOCALAPPDATA']?.trim();
  final base = localAppData == null || localAppData.isEmpty
      ? Directory.systemTemp.path
      : localAppData;
  return Directory(
    '$base${separator}Moonlight Studio${separator}engines',
  );
}

/// Directory that holds the running executable.
///
/// For an installed build this is the setup's `{app}` folder, which is also
/// the working directory of the Start-menu and desktop shortcuts. In a
/// `flutter test` run it points at the test runner, so nothing resolves there
/// unless the caller passes [executablePath].
Directory applicationDirectory({String? executablePath}) {
  final path = (executablePath ?? Platform.resolvedExecutable).trim();
  if (path.isEmpty) return Directory.current.absolute;
  return File(path).parent;
}

/// A managed engine folder, or `null` when it has not been installed yet.
///
/// [installDir] matches the entry's `installDir` in `assets/models/catalog.json`.
String? managedModelDirectory(
  String installDir, {
  Directory? enginesRoot,
}) {
  final root = enginesRoot ?? defaultEnginesRoot();
  final directory = Directory(_join(root.path, installDir));
  return directory.existsSync() ? directory.path : null;
}

/// The portable Python installed by the model manager, if present.
///
/// The catalog entry extracts a python-build-standalone style archive with
/// `stripRoot: true`, so `python.exe` ends up directly in the install folder.
/// The nested layout is accepted too so a plain `python/` subfolder archive
/// also works without editing the catalog.
String? findManagedPythonExecutable({
  Directory? enginesRoot,
  bool? windows,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final names = isWindows ? const ['python.exe'] : const ['python3', 'python'];
  final root = (enginesRoot ?? defaultEnginesRoot()).path;
  final installRoot = _join(root, 'python-runtime');
  final direct = _firstExistingFile([
    for (final base in [installRoot, _join(installRoot, 'python')])
      for (final name in names) _join(base, name),
  ]);
  if (direct != null) return direct;
  // Bounded fallback: one wrapper folder below the install root. The
  // python-build-standalone archive nests python.exe inside a versioned
  // python/ folder; when extraction leaves that wrapper in place (the
  // archive also contained a stray file, so stripRoot could not flatten
  // it) the interpreter still lives one level down under the folder name.
  return _firstExistingFileInSubfolders(
      installRoot, names, const ['', 'python']);
}

/// A Python runtime bundled beside the app, if the setup ships one.
///
/// The hybrid installer does not include Python by default; this exists so a
/// fully bundled build (or a developer drop-in) keeps working without code
/// changes.
String? findBundledPythonExecutable({
  Directory? appDirectory,
  String? executablePath,
  bool? windows,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final names = isWindows ? const ['python.exe'] : const ['python3', 'python'];
  final app =
      (appDirectory ?? applicationDirectory(executablePath: executablePath))
          .path;
  return _firstExistingFile([
    for (final base in [
      _join(_join(app, 'runtime'), 'python'),
      _join(_join(_join(app, 'runtime'), 'python'), 'python'),
    ])
      for (final name in names) _join(base, name),
  ]);
}

/// The portable FFmpeg installed by the model manager, if present.
///
/// Official Windows builds extract to an `ffmpeg-<version>-essentials_build`
/// wrapper that `stripRoot` removes, leaving `bin/ffmpeg.exe`.
String? findManagedFfmpegExecutable({
  Directory? enginesRoot,
  bool? windows,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final names = isWindows ? const ['ffmpeg.exe'] : const ['ffmpeg'];
  final root = _join((enginesRoot ?? defaultEnginesRoot()).path, 'ffmpeg');
  final direct = _firstExistingFile([
    for (final base in [root, _join(root, 'bin')])
      for (final name in names) _join(base, name),
  ]);
  if (direct != null) return direct;
  // Bounded fallback: one wrapper folder below the install root. Gyan.builds
  // extract to ffmpeg-<version>-essentials_build/bin/ffmpeg.exe; when
  // extraction leaves that wrapper in place (the archive also contained a
  // stray file, so stripRoot could not flatten it) the binary still lives
  // one level down.
  return _firstExistingFileInSubfolders(root, names, const ['', 'bin']);
}

/// An FFmpeg shipped beside the app, if the setup bundles one.
String? findBundledFfmpegExecutable({
  Directory? appDirectory,
  String? executablePath,
  bool? windows,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final names = isWindows ? const ['ffmpeg.exe'] : const ['ffmpeg'];
  final app =
      (appDirectory ?? applicationDirectory(executablePath: executablePath))
          .path;
  final root = _join(_join(app, 'runtime'), 'ffmpeg');
  return _firstExistingFile([
    for (final base in [root, _join(root, 'bin')])
      for (final name in names) _join(base, name),
  ]);
}

/// Resolves the FFmpeg command for capture and device discovery.
///
/// An explicit path always wins. The literal `ffmpeg` (and an empty value)
/// means "use a bundled or model-manager install first, then PATH", so a
/// developer machine keeps using the PATH build while an installed copy picks
/// up the managed download automatically.
String resolveFfmpegExecutable(
  String configured, {
  Directory? appDirectory,
  Directory? enginesRoot,
  String? executablePath,
  bool? windows,
}) {
  final value = configured.trim();
  final lower = value.toLowerCase();
  final isBare = value.isEmpty || lower == 'ffmpeg' || lower == 'ffmpeg.exe';
  if (!isBare) return value;
  final bundled = findBundledFfmpegExecutable(
    appDirectory: appDirectory,
    executablePath: executablePath,
    windows: windows,
  );
  if (bundled != null) return bundled;
  final managed = findManagedFfmpegExecutable(
    enginesRoot: enginesRoot,
    windows: windows,
  );
  if (managed != null) return managed;
  return value.isEmpty ? 'ffmpeg' : value;
}

/// The InsightFace folder the ONNX face tracker loads, if installed.
///
/// The dedicated `face-tracker` entry keeps only the detector and landmark
/// models (~21 MB). The larger `liveportrait` pack contains the same files
/// under `insightface/`, so either install satisfies the tracker.
String? managedFaceTrackerDirectory({Directory? enginesRoot}) {
  final root = enginesRoot ?? defaultEnginesRoot();
  for (final base in [
    _join(root.path, 'face-tracker'),
    _join(_join(root.path, 'liveportrait'), 'insightface'),
  ]) {
    final det = _joinAll([base, 'models', 'buffalo_l', 'det_10g.onnx']);
    final landmarks = _joinAll([base, 'models', 'buffalo_l', '2d106det.onnx']);
    if (File(det).existsSync() && File(landmarks).existsSync()) return base;
  }
  return null;
}

/// The per-engine virtual environment the model manager created, if any.
///
/// Each engine gets its own environment because their package pins conflict
/// (for example, Wav2Lip needs numpy 1.17 while LivePortrait needs 1.26).
/// [installDir] is the catalog entry's install folder, so the environment
/// lives with the engine and is removed when the engine is uninstalled.
String? managedEnginePython(
  String installDir, {
  Directory? enginesRoot,
  bool? windows,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final root = (enginesRoot ?? defaultEnginesRoot()).path;
  final venv = _joinAll([root, installDir, '.venv']);
  return _firstExistingFile(
    isWindows
        ? [
            _joinAll([venv, 'Scripts', 'python.exe'])
          ]
        : [
            _joinAll([venv, 'bin', 'python3']),
            _joinAll([venv, 'bin', 'python']),
          ],
  );
}

/// Resolves the interpreter a worker should launch for [installDir].
///
/// An explicit path (or a deliberate command such as `py`) wins. Otherwise a
/// per-engine environment installed by the model manager is preferred; when
/// none exists the configured value is returned unchanged so
/// `WorkerManager.resolvePythonExecutable` can fall back to the managed
/// runtime, a bundled runtime, or PATH.
String resolveEnginePython(
  String configured,
  String installDir, {
  Directory? enginesRoot,
  bool? windows,
}) {
  final value = configured.trim();
  final lower = value.toLowerCase();
  final isBare = value.isEmpty ||
      lower == 'python' ||
      lower == 'python3' ||
      lower == 'python.exe';
  if (!isBare) return value;
  final engine = managedEnginePython(
    installDir,
    enginesRoot: enginesRoot,
    windows: windows,
  );
  if (engine != null) return engine;
  return value.isEmpty ? 'python' : value;
}

/// The interpreter an environment probe should use for [installDir].
///
/// Differs from [resolveEnginePython] in that it also considers the shared
/// managed runtime, because a probe runs before the worker and should report
/// what that worker would actually use.
String resolveEngineProbePython(
  String configured,
  String installDir, {
  Directory? enginesRoot,
  bool? windows,
}) {
  final engine = managedEnginePython(
    installDir,
    enginesRoot: enginesRoot,
    windows: windows,
  );
  if (engine != null) return engine;
  final managed = managedPythonForCommand(
    configured,
    enginesRoot: enginesRoot,
    windows: windows,
  );
  if (managed != null) return managed;
  if (!_isDefaultPythonCommand(configured)) return configured.trim();
  final system = findSystemPythonExecutableSync(windows: windows);
  if (system != null) return system;
  final value = configured.trim();
  return value.isEmpty ? 'python' : value;
}

String _join(String root, String child) {
  if (root.endsWith(Platform.pathSeparator)) return '$root$child';
  return '$root${Platform.pathSeparator}$child';
}

String _joinAll(List<String> parts) => parts.reduce(_join);

String? _firstExistingFile(Iterable<String> candidates) {
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

/// First existing <root>/<subdir>[/<leaf>]/<name> file, keeping the search
/// to one folder of nesting so a large install tree is never scanned fully.
String? _firstExistingFileInSubfolders(
  String root,
  List<String> names,
  List<String> leaves,
) {
  final directory = Directory(root);
  if (!directory.existsSync()) return null;
  try {
    for (final entry in directory.listSync(followLinks: false)) {
      if (entry is! Directory) continue;
      final found = _firstExistingFile([
        for (final leaf in leaves)
          for (final name in names)
            leaf.isEmpty
                ? _join(entry.path, name)
                : _join(_join(entry.path, leaf), name),
      ]);
      if (found != null) return found;
    }
  } catch (_) {
    return null;
  }
  return null;
}

/// The managed interpreter for a default-style command such as `python`.
///
/// Environment probes use this so they check the same interpreter the worker
/// will launch after the portable runtime is installed. An explicit path, or a
/// deliberate alternative command (`py`, `python3.11`), always wins.
String? managedPythonForCommand(
  String configured, {
  Directory? enginesRoot,
  bool? windows,
}) {
  if (!_isDefaultPythonCommand(configured)) return null;
  return findManagedPythonExecutable(
      enginesRoot: enginesRoot, windows: windows);
}

bool _isDefaultPythonCommand(String configured) {
  final value = configured.trim();
  final lower = value.toLowerCase();
  return value.isEmpty ||
      lower == 'python' ||
      lower == 'python3' ||
      lower == 'python.exe';
}
