import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/settings/settings_providers.dart';
import '../../infrastructure/runtime/python_environment.dart';
import '../../infrastructure/runtime/runtime_paths.dart'
    show
        findBundledFfmpegExecutable,
        findManagedFfmpegExecutable,
        findManagedPythonExecutable;
import '../../infrastructure/runtime/sound_device_probe.dart';
import '../../infrastructure/runtime/system_python.dart';
import 'model_catalog.dart';
import 'model_installer.dart';

/// The per-user folder all managed engines live in. Overridden in tests.
final modelEnginesRootProvider =
    Provider<Directory>((ref) => defaultEnginesRoot());

final modelInstallerProvider = Provider<ModelInstaller>((ref) {
  return ModelInstaller(enginesRoot: ref.watch(modelEnginesRootProvider));
});

final systemPythonFinderProvider = Provider<SystemPythonFinder>((ref) {
  return SystemPythonFinder();
});

/// Looks up an installed Windows device by name. Overridden in tests.
typedef SoundDeviceProbe = Future<String?> Function(String match);

final soundDeviceProbeProvider = Provider<SoundDeviceProbe>((ref) {
  return findSoundDeviceName;
});

/// The detected status for a system component, or null when [entry] does not
/// declare detection.
Future<ModelEntryStatus?> detectedSystemStatus(
  ModelEntry entry,
  SoundDeviceProbe probe,
) async {
  final detection = entry.detection;
  if (detection == null) return null;
  final device = await probe(detection.match);
  if (device == null || device.trim().isEmpty) {
    return const ModelEntryStatus(
      installed: false,
      managed: false,
      path: '',
    );
  }
  return ModelEntryStatus(
    installed: true,
    managed: false,
    path: device.trim(),
    version: entry.version,
  );
}

final pythonEnvironmentProvider = Provider<PythonEnvironmentManager>((ref) {
  final finder = ref.watch(systemPythonFinderProvider);
  return PythonEnvironmentManager(
    enginesRoot: ref.watch(modelEnginesRootProvider),
    systemPythonResolver: (requirement) async {
      final python = await finder.findCompatible(requirement);
      return python?.executable;
    },
  );
});

enum ModelActionResult { success, cancelled, failed }

class ModelActionReport {
  final ModelActionResult result;
  final String? message;

  const ModelActionReport(this.result, [this.message]);
}

class ModelManagerState {
  final ModelCatalog? catalog;
  final Map<String, ModelEntryStatus> statuses;
  final Map<String, ModelInstallProgress> progress;
  final Map<String, String> errors;
  final Set<String> busy;
  final Map<String, bool> pythonReady;
  final Map<String, PythonSetupProgress> pythonProgress;
  final Map<String, String> pythonErrors;
  final Set<String> pythonBusy;
  final bool loading;
  final String? loadError;

  const ModelManagerState({
    this.catalog,
    this.statuses = const {},
    this.progress = const {},
    this.errors = const {},
    this.busy = const {},
    this.pythonReady = const {},
    this.pythonProgress = const {},
    this.pythonErrors = const {},
    this.pythonBusy = const {},
    this.loading = false,
    this.loadError,
  });

  ModelEntryStatus statusOf(ModelEntry entry) =>
      statuses[entry.id] ?? ModelEntryStatus.empty;

  ModelInstallProgress? progressOf(ModelEntry entry) => progress[entry.id];

  String? errorOf(ModelEntry entry) => errors[entry.id];

  bool isBusy(ModelEntry entry) => busy.contains(entry.id);

  bool pythonReadyOf(ModelEntry entry) => pythonReady[entry.id] ?? false;

  PythonSetupProgress? pythonProgressOf(ModelEntry entry) =>
      pythonProgress[entry.id];

  String? pythonErrorOf(ModelEntry entry) => pythonErrors[entry.id];

  bool isPythonBusy(ModelEntry entry) => pythonBusy.contains(entry.id);

  ModelManagerState copyWith({
    ModelCatalog? catalog,
    Map<String, ModelEntryStatus>? statuses,
    Map<String, ModelInstallProgress>? progress,
    Map<String, String>? errors,
    Set<String>? busy,
    Map<String, bool>? pythonReady,
    Map<String, PythonSetupProgress>? pythonProgress,
    Map<String, String>? pythonErrors,
    Set<String>? pythonBusy,
    bool? loading,
    String? loadError,
    bool clearLoadError = false,
    bool clearCatalog = false,
  }) =>
      ModelManagerState(
        catalog: clearCatalog ? null : (catalog ?? this.catalog),
        statuses: statuses ?? this.statuses,
        progress: progress ?? this.progress,
        errors: errors ?? this.errors,
        busy: busy ?? this.busy,
        pythonReady: pythonReady ?? this.pythonReady,
        pythonProgress: pythonProgress ?? this.pythonProgress,
        pythonErrors: pythonErrors ?? this.pythonErrors,
        pythonBusy: pythonBusy ?? this.pythonBusy,
        loading: loading ?? this.loading,
        loadError: clearLoadError ? null : (loadError ?? this.loadError),
      );
}

/// Owns the catalog, on-disk status, and in-flight installs.
///
/// The controller writes settings itself so installing a model is one action:
/// download, verify, extract, then update the matching VoiceSettings path.
class ModelManagerController extends StateNotifier<ModelManagerState> {
  ModelManagerController(this._ref) : super(const ModelManagerState());

  final Ref _ref;
  final Map<String, ModelCancelToken> _tokens = {};
  final Map<String, PythonCancelToken> _pythonTokens = {};

  ModelInstaller get _installer => _ref.read(modelInstallerProvider);

  PythonEnvironmentManager get _python => _ref.read(pythonEnvironmentProvider);

  Future<void> load() async {
    if (state.loading) return;
    state = state.copyWith(loading: true, clearLoadError: true);
    try {
      final catalog = await ModelCatalog.load();
      final statuses = <String, ModelEntryStatus>{};
      final pythonReady = <String, bool>{};
      for (final entry in catalog.entries) {
        statuses[entry.id] = await _inspect(entry);
        if (entry.usesPython) {
          pythonReady[entry.id] = _python.isReady(entry.installDir);
        }
      }
      state = state.copyWith(
        catalog: catalog,
        statuses: statuses,
        pythonReady: pythonReady,
        loading: false,
        clearLoadError: true,
      );
    } catch (error) {
      state = state.copyWith(
        loading: false,
        loadError: 'Could not load the model catalog: $error',
      );
    }
  }

  Future<void> refresh() async {
    final catalog = state.catalog;
    if (catalog == null) {
      await load();
      return;
    }
    final statuses = <String, ModelEntryStatus>{};
    final pythonReady = <String, bool>{};
    for (final entry in catalog.entries) {
      statuses[entry.id] = await _inspect(entry);
      if (entry.usesPython) {
        pythonReady[entry.id] = _python.isReady(entry.installDir);
      }
    }
    state = state.copyWith(
      statuses: statuses,
      pythonReady: pythonReady,
    );
  }

  Future<ModelActionReport> download(ModelEntry entry) {
    if (entry.installer != null) {
      return _run(
        entry,
        (token) => _installer.downloadAndRunVendorInstaller(
          entry,
          cancel: token,
          onProgress: (progress) => _setProgress(entry, progress),
        ),
      );
    }
    return _run(
      entry,
      (token) => _installer.downloadAndInstall(
        entry,
        cancel: token,
        onProgress: (progress) => _setProgress(entry, progress),
      ),
    );
  }

  Future<ModelActionReport> installFromFile(ModelEntry entry, File file) {
    return _run(
      entry,
      (token) => _installer.installFromFile(
        entry,
        file,
        cancel: token,
        onProgress: (progress) => _setProgress(entry, progress),
      ),
    );
  }

  void cancel(ModelEntry entry) {
    _tokens[entry.id]?.cancel();
  }

  Future<ModelActionReport> uninstall(ModelEntry entry) async {
    if (state.isBusy(entry) || state.isPythonBusy(entry)) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'Wait for the current operation to finish.',
      );
    }
    try {
      final directory = _installer.entryDirectory(entry).path;
      await _installer.delete(entry);
      await _clearBindings(entry, onlyUnder: directory);
      await refresh();
      return const ModelActionReport(ModelActionResult.success);
    } catch (error) {
      final message = error is ModelInstallException
          ? error.message
          : 'Could not delete ${entry.name}: $error';
      state = state.copyWith(errors: {...state.errors, entry.id: message});
      return ModelActionReport(ModelActionResult.failed, message);
    }
  }

  /// Creates the engine's isolated environment and installs its packages.
  ///
  /// The model files must already be installed: the environment lives inside
  /// the entry's install folder and would otherwise be deleted with it.
  Future<ModelActionReport> setupPython(ModelEntry entry) async {
    final stem = entry.pythonRequirements;
    if (stem == null) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'This entry does not need a Python environment.',
      );
    }
    if (state.isPythonBusy(entry)) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'The Python environment is already being set up.',
      );
    }
    if (!state.statusOf(entry).installed) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'Install the engine files first, then set up Python.',
      );
    }
    final token = PythonCancelToken();
    _pythonTokens[entry.id] = token;
    state = state.copyWith(
      pythonBusy: {...state.pythonBusy, entry.id},
      pythonProgress: {
        ...state.pythonProgress,
        entry.id: const PythonSetupProgress(
          PythonSetupPhase.preparing,
          'Starting...',
        ),
      },
      pythonErrors: {
        for (final item in state.pythonErrors.entries)
          if (item.key != entry.id) item.key: item.value,
      },
    );
    try {
      await _python.setup(
        installDir: entry.installDir,
        requirementsStem: stem,
        cancel: token,
        onProgress: (progress) {
          if (!mounted) return;
          state = state.copyWith(
            pythonProgress: {...state.pythonProgress, entry.id: progress},
          );
        },
      );
      await refresh();
      return const ModelActionReport(ModelActionResult.success);
    } on PythonSetupCancelled {
      return const ModelActionReport(ModelActionResult.cancelled);
    } catch (error) {
      final message = error is PythonSetupException
          ? error.message
          : 'Setting up Python for ${entry.name} failed: $error';
      state = state.copyWith(
        pythonErrors: {...state.pythonErrors, entry.id: message},
      );
      return ModelActionReport(ModelActionResult.failed, message);
    } finally {
      _pythonTokens.remove(entry.id);
      state = state.copyWith(
        pythonBusy: {
          for (final id in state.pythonBusy)
            if (id != entry.id) id,
        },
        pythonProgress: {
          for (final item in state.pythonProgress.entries)
            if (item.key != entry.id) item.key: item.value,
        },
      );
    }
  }

  void cancelPython(ModelEntry entry) {
    _pythonTokens[entry.id]?.cancel();
  }

  /// Deletes the engine's Python environment but keeps its model files.
  Future<ModelActionReport> removePython(ModelEntry entry) async {
    if (state.isPythonBusy(entry)) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'Wait for the current operation to finish.',
      );
    }
    try {
      await _python.remove(entry.installDir);
      await refresh();
      return const ModelActionReport(ModelActionResult.success);
    } catch (error) {
      final message = error is PythonSetupException
          ? error.message
          : 'Could not delete the Python environment: $error';
      state = state.copyWith(
        pythonErrors: {...state.pythonErrors, entry.id: message},
      );
      return ModelActionReport(ModelActionResult.failed, message);
    }
  }

  /// Clears the settings paths for a model without deleting its files. Used
  /// when the app detected a checkout the user manages themselves.
  Future<ModelActionReport> forget(ModelEntry entry) async {
    if (entry.settings.isEmpty) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'This entry has no settings path to clear.',
      );
    }
    try {
      await _clearBindings(entry);
      await refresh();
      return const ModelActionReport(ModelActionResult.success);
    } catch (error) {
      final message = 'Could not clear the ${entry.name} path: $error';
      state = state.copyWith(errors: {...state.errors, entry.id: message});
      return ModelActionReport(ModelActionResult.failed, message);
    }
  }

  Future<ModelActionReport> _run(
    ModelEntry entry,
    Future<ModelInstallResult> Function(ModelCancelToken token) action,
  ) async {
    if (state.isBusy(entry)) {
      return const ModelActionReport(
        ModelActionResult.failed,
        'This model is already being installed.',
      );
    }
    final token = ModelCancelToken();
    _tokens[entry.id] = token;
    state = state.copyWith(
      busy: {...state.busy, entry.id},
      progress: {
        ...state.progress,
        entry.id: const ModelInstallProgress(
          phase: ModelInstallPhase.downloading,
        ),
      },
      errors: {
        for (final item in state.errors.entries)
          if (item.key != entry.id) item.key: item.value,
      },
    );
    try {
      final result = await action(token);
      await _applySettings(result.settings);
      await refresh();
      final installer = entry.installer;
      if (installer != null &&
          installer.reboot &&
          !state.statusOf(entry).installed) {
        return ModelActionReport(
          ModelActionResult.success,
          '${entry.name} setup finished. Reboot Windows to finish the '
          'installation.',
        );
      }
      return const ModelActionReport(ModelActionResult.success);
    } on ModelInstallCancelled {
      return const ModelActionReport(ModelActionResult.cancelled);
    } catch (error) {
      final message = error is ModelInstallException
          ? error.message
          : 'Installing ${entry.name} failed: $error';
      state = state.copyWith(
        errors: {...state.errors, entry.id: message},
      );
      return ModelActionReport(ModelActionResult.failed, message);
    } finally {
      _tokens.remove(entry.id);
      state = state.copyWith(
        busy: {
          for (final id in state.busy)
            if (id != entry.id) id,
        },
        progress: {
          for (final item in state.progress.entries)
            if (item.key != entry.id) item.key: item.value,
        },
      );
    }
  }

  void _setProgress(ModelEntry entry, ModelInstallProgress progress) {
    if (!mounted) return;
    state = state.copyWith(
      progress: {...state.progress, entry.id: progress},
    );
  }

  Future<ModelEntryStatus> _inspect(ModelEntry entry) async {
    final detected = await detectedSystemStatus(
      entry,
      _ref.read(soundDeviceProbeProvider),
    );
    if (detected != null) return detected;
    final status =
        await _installer.inspect(entry, configuredPath: _configuredPath(entry));
    if (status.installed) return status;
    // The portable runtime entry is also satisfied by an installed system
    // Python. The per-engine setup still enforces each engine's version range.
    if (entry.id == 'python-runtime') {
      final managed = findManagedPythonExecutable(
        enginesRoot: _ref.read(modelEnginesRootProvider),
      );
      if (managed != null) {
        return ModelEntryStatus(
          installed: true,
          managed: true,
          path: managed,
          version: entry.version,
        );
      }
      final python = await _ref.read(systemPythonFinderProvider).findAny();
      if (python == null) return status;
      return ModelEntryStatus(
        installed: true,
        managed: false,
        path: python.executable,
        version: python.version,
      );
    }
    if (entry.id == 'ffmpeg') {
      // The catalog `verify` check only accepts the bin/ layout. An
      // extraction that left the essentials_build wrapper in place, a
      // bundled copy beside the app, or an ffmpeg already on PATH all
      // satisfy the app at runtime, so report them as installed too.
      final root = _ref.read(modelEnginesRootProvider);
      final managed = findManagedFfmpegExecutable(enginesRoot: root);
      if (managed != null) {
        return ModelEntryStatus(
          installed: true,
          managed: true,
          path: managed,
          version: entry.version,
        );
      }
      final bundled = findBundledFfmpegExecutable();
      if (bundled != null) {
        return ModelEntryStatus(
          installed: true,
          managed: false,
          path: bundled,
          version: entry.version,
        );
      }
      final onPath = await _whereOnPath('ffmpeg.exe');
      if (onPath != null) {
        return ModelEntryStatus(
          installed: true,
          managed: false,
          path: onPath,
          version: entry.version,
        );
      }
    }
    return status;
  }

  String? _configuredPath(ModelEntry entry) {
    final bindings = entry.settings;
    if (bindings.isEmpty) return null;
    final voice = _ref.read(appSettingsProvider).voice;
    return switch (bindings.first.field) {
      ModelSettingField.seedvcRepoPath => voice.seedvcRepoPath,
      ModelSettingField.meanvc2RepoPath => voice.meanvc2RepoPath,
      ModelSettingField.beatriceVstPath => voice.beatriceVstPath,
      ModelSettingField.beatriceModelPath => voice.beatriceModelPath,
    };
  }

  Future<void> _applySettings(Map<ModelSettingField, String> paths) async {
    if (paths.isEmpty) return;
    await _ref.read(appSettingsProvider.notifier).update((settings) {
      var voice = settings.voice;
      for (final entry in paths.entries) {
        voice = switch (entry.key) {
          ModelSettingField.seedvcRepoPath =>
            voice.copyWith(seedvcRepoPath: entry.value),
          ModelSettingField.meanvc2RepoPath =>
            voice.copyWith(meanvc2RepoPath: entry.value),
          ModelSettingField.beatriceVstPath =>
            voice.copyWith(beatriceVstPath: entry.value),
          ModelSettingField.beatriceModelPath =>
            voice.copyWith(beatriceModelPath: entry.value),
        };
      }
      return settings.copyWith(voice: voice);
    });
  }

  Future<void> _clearBindings(
    ModelEntry entry, {
    String? onlyUnder,
  }) async {
    if (entry.settings.isEmpty) return;
    final fields = entry.settings.map((binding) => binding.field).toSet();
    bool stale(String value) =>
        onlyUnder == null || _isInside(value, onlyUnder);
    await _ref.read(appSettingsProvider.notifier).update((settings) {
      var voice = settings.voice;
      for (final field in fields) {
        voice = switch (field) {
          ModelSettingField.seedvcRepoPath => stale(voice.seedvcRepoPath)
              ? voice.copyWith(seedvcRepoPath: '')
              : voice,
          ModelSettingField.meanvc2RepoPath => stale(voice.meanvc2RepoPath)
              ? voice.copyWith(meanvc2RepoPath: '')
              : voice,
          ModelSettingField.beatriceVstPath => stale(voice.beatriceVstPath)
              ? voice.copyWith(beatriceVstPath: '')
              : voice,
          ModelSettingField.beatriceModelPath => stale(voice.beatriceModelPath)
              ? voice.copyWith(beatriceModelPath: '')
              : voice,
        };
      }
      return settings.copyWith(voice: voice);
    });
  }
}

final modelManagerProvider =
    StateNotifierProvider<ModelManagerController, ModelManagerState>((ref) {
  return ModelManagerController(ref);
});

bool _isInside(String value, String directory) {
  final path = value.trim().toLowerCase().replaceAll('/', '\\');
  final root = directory.trim().toLowerCase().replaceAll('/', '\\');
  if (path.isEmpty || root.isEmpty) return false;
  if (path == root) return true;
  final prefix = root.endsWith('\\') ? root : '$root\\';
  return path.startsWith(prefix);
}

/// First `ffmpeg.exe` reachable on PATH, or null. Uses `where.exe` so a
/// winget/system install counts even when this process predates it.
Future<String?> _whereOnPath(String executable) async {
  try {
    final result = await Process.run(
      'where.exe',
      [executable],
      stdoutEncoding: const SystemEncoding(),
      stderrEncoding: const SystemEncoding(),
    ).timeout(const Duration(seconds: 6));
    if (result.exitCode != 0) return null;
    for (final line in result.stdout.toString().split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
  } catch (_) {
    // A failed probe just means "not found on PATH".
  }
  return null;
}
