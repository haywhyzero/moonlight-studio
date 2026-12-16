import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../runtime/runtime_paths.dart';

/// Result of checking whether the selected interpreter can run MeanVC2.
///
/// This is a real check: the checkout, the model files for the selected model,
/// and the imports the worker needs. It never loads a checkpoint or starts the
/// worker.
class MeanVc2EnvironmentResult {
  final bool ready;
  final String summary;
  final List<String> details;

  const MeanVc2EnvironmentResult({
    required this.ready,
    required this.summary,
    this.details = const [],
  });
}

class MeanVc2EnvironmentProbe {
  static const Map<String, List<String>> _modelAssets = {
    '40ms': [
      'ckpts/pretrained_models/meanvc2_40ms_40ms.safetensors',
      'src/config/config_40ms_40ms.json',
      'preprocess/ckpts/fastu2pp_80ms.pt',
    ],
    '120ms': [
      'ckpts/pretrained_models/meanvc2_120ms_40ms.safetensors',
      'src/config/config_120ms_40ms.json',
      'preprocess/ckpts/fastu2pp_160ms.pt',
    ],
  };

  static const List<String> _commonAssets = [
    'runtime/run_rt.py',
    'ckpts/vocos/vocos.pt',
    'preprocess/ckpts/wavlm_large_finetune.pth',
    'preprocess/ckpts/wavlm_large_cfg.pt',
  ];

  Future<MeanVc2EnvironmentResult> check({
    required String pythonExecutable,
    required String repoPath,
    required String model,
  }) async {
    final details = <String>[];
    var ready = true;

    final repo = repoPath.trim();
    if (repo.isEmpty) {
      ready = false;
      details.add(
        'MeanVC2 is not installed. Install the MeanVC2 pack from the Models tab.',
      );
    } else {
      final selected = model == '40ms' ? '40ms' : '120ms';
      final missing = <String>[
        for (final relative in [..._commonAssets, ..._modelAssets[selected]!])
          if (!File(_join(repo, relative)).existsSync()) relative,
      ];
      if (missing.isEmpty) {
        details.add('MeanVC2 checkout and $selected model files found.');
      } else {
        ready = false;
        details.add('Missing files: ${missing.join(', ')}.');
        details.add(
          'Run `python initialization.py --task train_$selected` in the '
          'MeanVC2 checkout.',
        );
      }
    }

    // Resolve the interpreter the worker will actually use: an explicit path
    // wins, otherwise the checkout's own .venv (MeanVC2 ships torch there),
    // falling back to the configured command.
    final python = _resolveInterpreter(pythonExecutable, repo);
    if (python.trim().isEmpty) {
      ready = false;
      details.add('No Python interpreter configured for MeanVC2.');
      return const MeanVc2EnvironmentResult(ready: false, summary: '');
    }
    // find_spec is cheap: it locates modules without importing Torch or
    // downloading anything.
    const code = '''
import importlib.util, json, sys
mods = ["torch","torchaudio","numpy","einops","x_transformers","safetensors","s3prl","soundfile","soxr","sounddevice","librosa"]
print(json.dumps({
  "python": sys.version.split()[0],
  "modules": {m: importlib.util.find_spec(m) is not None for m in mods},
}))
''';
    try {
      final result = await Process.run(
        python,
        ['-c', code],
        runInShell: false,
      ).timeout(const Duration(seconds: 30));
      if (result.exitCode != 0) {
        ready = false;
        final stderrText = (result.stderr as String).trim().split('\n');
        details.add(
          'Interpreter "$python" exited ${result.exitCode}: '
          '${stderrText.take(3).join(' ')}',
        );
      } else {
        final decoded = jsonDecode((result.stdout as String).trim());
        if (decoded is Map) {
          final version = decoded['python']?.toString() ?? '?';
          final modules =
              (decoded['modules'] as Map?)?.cast<String, dynamic>() ?? {};
          final missing = [
            for (final entry in modules.entries)
              if (entry.value != true) entry.key,
          ];
          if (missing.isEmpty) {
            details.add('Python $version has every module MeanVC2 needs.');
          } else {
            ready = false;
            details.add(
              'Python $version is missing: ${missing.join(', ')}.',
            );
          }
        }
      }
    } on ProcessException {
      ready = false;
      details.add(
        'Could not run "$python". Set the interpreter path for the MeanVC2 '
        'environment.',
      );
    } on TimeoutException {
      ready = false;
      details.add('The environment check timed out after 30 seconds.');
    } catch (error) {
      ready = false;
      details.add('Environment check failed: $error');
    }

    return MeanVc2EnvironmentResult(
      ready: ready,
      summary: ready
          ? 'MeanVC2 environment looks usable (CPU).'
          : 'MeanVC2 is not ready on this machine.',
      details: details,
    );
  }

  static String _join(String root, String relative) =>
      '$root${Platform.pathSeparator}'
      '${relative.replaceAll('/', Platform.pathSeparator)}';

  /// Resolve the interpreter the MeanVC2 worker will actually use.
  ///
  /// An explicit path wins. Otherwise prefer the checkout's own
  /// `.venv/Scripts/python.exe` so torch imports succeed, then fall back to
  /// the configured command or system python.
  static String _resolveInterpreter(String configured, String repoPath) {
    final trimmed = configured.trim();
    final isWindows = Platform.isWindows;
    final looksLikePath = trimmed.isNotEmpty &&
        (trimmed.contains('/') ||
            trimmed.contains('\\') ||
            (isWindows && trimmed.toLowerCase().endsWith('.exe')) ||
            File(trimmed).isAbsolute);
    if (looksLikePath) return trimmed;

    final repo = repoPath.trim();
    if (repo.isNotEmpty) {
      final venv = isWindows
          ? File('$repo${Platform.pathSeparator}.venv'
              '${Platform.pathSeparator}Scripts'
              '${Platform.pathSeparator}python.exe')
          : File('$repo${Platform.pathSeparator}.venv'
              '${Platform.pathSeparator}bin'
              '${Platform.pathSeparator}python');
      if (venv.existsSync()) return venv.path;
    }
    final managed = managedPythonForCommand(trimmed);
    if (managed != null) return managed;
    if (trimmed.isNotEmpty) return trimmed;
    return isWindows ? 'python' : 'python3';
  }
}
