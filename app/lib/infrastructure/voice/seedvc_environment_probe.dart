import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../runtime/runtime_paths.dart';

/// Result of checking whether the *worker interpreter* can actually run
/// Seed-VC. This is deliberately a real check (import the modules, look for
/// the checkout) rather than a green "available" label based on a setting.
class SeedVcEnvironmentResult {
  final bool ready;
  final String summary;
  final List<String> details;

  const SeedVcEnvironmentResult({
    required this.ready,
    required this.summary,
    this.details = const [],
  });
}

class SeedVcEnvironmentProbe {
  Future<SeedVcEnvironmentResult> check({
    required String pythonExecutable,
    required String repoPath,
  }) async {
    final details = <String>[];
    var ready = true;

    final repo = repoPath.trim();
    if (repo.isEmpty) {
      ready = false;
      details.add('Seed-VC checkout path is not set.');
    } else {
      final script = File('$repo${Platform.pathSeparator}real-time-gui.py');
      if (!script.existsSync()) {
        ready = false;
        details.add('$repo does not contain real-time-gui.py.');
      } else {
        details.add('Seed-VC checkout found.');
      }
    }

    final configured = pythonExecutable.trim();
    final python = managedPythonForCommand(configured) ??
        (configured.isEmpty ? 'python' : configured);
    const code = '''
import importlib.util, json, sys
mods = ["torch","torchaudio","librosa","soundfile","yaml","dotenv","einops"]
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
            details.add(
              'Python $version has every required module for the worker.',
            );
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
      details.add('Could not run "$python". Set the interpreter path that has '
          'Seed-VC installed.');
    } on TimeoutException {
      ready = false;
      details.add('The environment check timed out after 30 seconds.');
    } catch (error) {
      ready = false;
      details.add('Environment check failed: $error');
    }

    return SeedVcEnvironmentResult(
      ready: ready,
      summary: ready
          ? 'Seed-VC environment looks usable.'
          : 'Seed-VC is not ready on this machine.',
      details: details,
    );
  }
}
