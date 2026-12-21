import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../runtime/runtime_paths.dart';

/// One selectable voice inside a Beatrice model pack.
class BeatriceVoiceInfo {
  final int index;
  final String name;
  final double averagePitch;

  const BeatriceVoiceInfo({
    required this.index,
    required this.name,
    required this.averagePitch,
  });
}

/// Result of checking whether the selected interpreter can host Beatrice.
///
/// This is a real check: the VST binary, the model pack, its official `.bin`
/// siblings, and the modules the worker imports. It never loads the VST or a
/// model, so it is cheap enough for the Settings screen.
class BeatriceEnvironmentResult {
  final bool ready;
  final String summary;
  final List<String> details;
  final List<BeatriceVoiceInfo> voices;

  const BeatriceEnvironmentResult({
    required this.ready,
    required this.summary,
    this.details = const [],
    this.voices = const [],
  });
}

/// One installed model pack the user can switch between.
class BeatricePackOption {
  /// Absolute path to the pack's .toml.
  final String path;

  /// Human label: the pack's [model] name when readable, else the folder.
  final String label;

  const BeatricePackOption({required this.path, required this.label});
}

class BeatriceEnvironmentProbe {
  static const List<String> requiredPackFiles = [
    'phone_extractor.bin',
    'pitch_estimator.bin',
    'speaker_embeddings.bin',
    'waveform_generator.bin',
    'embedding_setter.bin',
  ];

  /// The model pack the Models tab installs, when no explicit path is set.
  ///
  /// The catalog binds `voice.beatriceModelPath` on install, but a pack placed
  /// manually (or an install from before the binding existed) leaves the field
  /// empty; the managed `engines/beatrice-model-pack` folder is the fallback,
  /// and the default pack inside the VST3 bundle comes last.
  static String resolveModelPath(String configured, {Directory? enginesRoot}) {
    final trimmed = configured.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return managedModelDirectory(
      'beatrice-model-pack',
      enginesRoot: enginesRoot,
    ) ??
        managedModelDirectory('beatrice-vst3', enginesRoot: enginesRoot) ??
        '';
  }

  /// The VST3 the Models tab installs, when no explicit path is set.
  static String resolveVstPath(String configured, {Directory? enginesRoot}) {
    final trimmed = configured.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return managedModelDirectory('beatrice-vst3', enginesRoot: enginesRoot) ??
        '';
  }


  /// Every model pack TOML the app can see, for the pack switcher: the
  /// managed `beatrice-model-pack` and `beatrice-vst3` folders (the
  /// paraphernalia pack sits one level down inside the VST3 bundle), plus
  /// whatever path is currently configured. Sorted by label.
  static List<BeatricePackOption> discoverPacks(
    String configured, {
    Directory? enginesRoot,
  }) {
    final found = <String, BeatricePackOption>{};
    void scan(Directory dir, int depth) {
      if (!dir.existsSync() || depth > 2) return;
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync();
      } catch (_) {
        return;
      }
      for (final entry in entries) {
        if (entry is File && entry.path.toLowerCase().endsWith('.toml')) {
          final path = _normalize(entry.path);
          found.putIfAbsent(path, () => _packOption(path));
        } else if (entry is Directory) {
          scan(entry, depth + 1);
        }
      }
    }

    for (final installDir in const ['beatrice-model-pack', 'beatrice-vst3']) {
      final managed = managedModelDirectory(installDir, enginesRoot: enginesRoot);
      if (managed != null) scan(Directory(managed), 0);
    }
    final trimmed = configured.trim();
    if (trimmed.isNotEmpty) {
      final type = FileSystemEntity.typeSync(_normalize(trimmed));
      if (type == FileSystemEntityType.file) {
        final path = _normalize(trimmed);
        found.putIfAbsent(path, () => _packOption(path));
      } else if (type == FileSystemEntityType.directory) {
        scan(Directory(_normalize(trimmed)), 0);
      }
    }
    final options = found.values.toList()
      ..sort((a, b) => a.label.compareTo(b.label));
    return options;
  }

  /// Label a pack by its `[model]` name when the header is readable, else by
  /// its file/folder name.
  static BeatricePackOption _packOption(String tomlPath) {
    var label = tomlPath
        .split(RegExp(r'[/\\/]+'))
        .where((part) => part.isNotEmpty)
        .last;
    try {
      final raf = File(tomlPath).openSync();
      try {
        final length = raf.lengthSync();
        final head = utf8.decode(
          raf.readSync(length < 4096 ? length : 4096),
          allowMalformed: true,
        );
        final match = RegExp(
          r'^name\s*=\s*"([^"]+)"',
          multiLine: true,
        ).firstMatch(head);
        if (match != null && match.group(1)!.trim().isNotEmpty) {
          label = match.group(1)!.trim();
        }
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      // Keep the file-name fallback.
    }
    return BeatricePackOption(path: tomlPath, label: label);
  }

  Future<BeatriceEnvironmentResult> check({
    required String pythonExecutable,
    required String vstPath,
    required String modelPath,
  }) async {
    final details = <String>[];
    var ready = true;
    var voices = const <BeatriceVoiceInfo>[];

    final vst = _resolveVstBinary(vstPath.trim());
    if (vst.error != null) {
      ready = false;
      details.add(vst.error!);
    } else {
      details.add('VST3 binary: ${vst.path}');
    }

    final model = _resolveModelToml(modelPath.trim());
    if (model.error != null) {
      ready = false;
      details.add(model.error!);
    } else {
      final missing = <String>[
        for (final name in requiredPackFiles)
          if (!File(_join(model.folder!, name)).existsSync()) name,
      ];
      if (missing.isEmpty) {
        details.add('Model pack: ${model.path}');
      } else {
        ready = false;
        details.add('The model pack is missing: ${missing.join(', ')}.');
        details.add(
          'Download the official model pack again and keep every .bin file '
          'next to the .toml file.',
        );
      }
      voices = _readVoices(model.path!);
      if (voices.isEmpty) {
        ready = false;
        details.add(
          'No [voice.N] sections with an average_pitch were found in the '
          'model TOML.',
        );
      } else {
        details.add(
          '${voices.length} voice${voices.length == 1 ? '' : 's'} in the pack.',
        );
      }
    }

    final configured = pythonExecutable.trim();
    final python = managedPythonForCommand(configured) ??
        (configured.isEmpty ? 'python' : configured);
    const code = '''
import importlib.util, json, sys
mods = ["pedalboard","numpy","websockets"]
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
            details.add('Python $version has every module Beatrice needs.');
          } else {
            ready = false;
            details.add(
              'Python $version is missing: ${missing.join(', ')}. '
              'Install them with `python -m pip install pedalboard numpy '
              'websockets`.',
            );
          }
        }
      }
    } on ProcessException {
      ready = false;
      details.add(
        'Could not run "$python". Set the interpreter path for the Beatrice '
        'environment.',
      );
    } on TimeoutException {
      ready = false;
      details.add('The environment check timed out after 30 seconds.');
    } catch (error) {
      ready = false;
      details.add('Environment check failed: $error');
    }

    return BeatriceEnvironmentResult(
      ready: ready,
      summary: ready
          ? 'Beatrice environment looks usable.'
          : 'Beatrice is not ready on this machine.',
      details: details,
      voices: voices,
    );
  }

  static _ResolvedPath _resolveVstBinary(String raw) {
    if (raw.isEmpty) {
      return const _ResolvedPath(
        error: 'Beatrice VST3 path is not set. Select the official '
            'Beatrice.vst3 bundle or its Contents/x86_64-win binary.',
      );
    }
    final path = _normalize(raw);
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.directory) {
      // The configured path may be the raw bundle or the outer install
      // folder that wraps it, so search a few levels down for the binary.
      final candidates = <File>[];
      void search(Directory dir, int depth) {
        if (depth > 3) return;
        final contents = Directory(_join(dir.path, 'Contents/x86_64-win'));
        if (contents.existsSync()) {
          candidates.addAll(
            contents
                .listSync()
                .whereType<File>()
                .where((file) => file.path.toLowerCase().endsWith('.vst3')),
          );
        }
        for (final entry in dir.listSync().whereType<Directory>()) {
          final leaf = entry.path.split(RegExp(r'[\\\\/]+')).last;
          if (leaf.toLowerCase() == 'contents') continue;
          search(entry, depth + 1);
        }
      }

      search(Directory(path), 0);
      candidates.sort((a, b) => a.path.compareTo(b.path));
      if (candidates.isEmpty) {
        return _ResolvedPath(
          error: 'No loadable Contents/x86_64-win/*.vst3 binary was found '
              'under: $path',
          folder: path,
        );
      }
      return _ResolvedPath(path: candidates.first.path, folder: path);
    }
    if (type == FileSystemEntityType.file) {
      return _ResolvedPath(
        path: path,
        folder: File(path).parent.path,
      );
    }
    return _ResolvedPath(
      error: 'Beatrice VST3 was not found at "$path".',
      folder: path,
    );
  }

  static _ResolvedPath _resolveModelToml(String raw) {
    if (raw.isEmpty) {
      return const _ResolvedPath(
        error: 'Beatrice model pack path is not set. Select the '
            'beatrice_paraphernalia_*.toml file from the official pack.',
      );
    }
    final path = _normalize(raw);
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.directory) {
    // The VST3 bundle installs its default pack one level down
    // (beatrice_paraphernalia_*.toml), so search a couple of subfolders and
    // prefer a paraphernalia pack over stray TOMLs.
    final candidates = <File>[];
    void search(Directory dir, int depth) {
      for (final file in dir.listSync().whereType<File>()) {
        if (file.path.toLowerCase().endsWith('.toml')) candidates.add(file);
      }
      if (depth >= 2) return;
      for (final entry in dir.listSync().whereType<Directory>()) {
        search(entry, depth + 1);
      }
    }

    search(Directory(path), 0);
    candidates.sort((a, b) {
      final aNamed = a.path.toLowerCase().contains('paraphernalia') ? 0 : 1;
      final bNamed = b.path.toLowerCase().contains('paraphernalia') ? 0 : 1;
      if (aNamed != bNamed) return aNamed - bNamed;
      return a.path.compareTo(b.path);
    });
      if (candidates.isEmpty) {
        return _ResolvedPath(
          error: 'The model pack folder has no .toml file: $path',
          folder: path,
        );
      }
      return _ResolvedPath(
        path: candidates.first.path,
        folder: path,
      );
    }
    if (type == FileSystemEntityType.file) {
      return _ResolvedPath(
        path: path,
        folder: File(path).parent.path,
      );
    }
    return _ResolvedPath(
      error: 'Beatrice model TOML was not found at "$path".',
      folder: path,
    );
  }

  /// Reads the `[voice.N]` sections without a TOML dependency.
  ///
  /// The VST reads the full document itself; the UI only needs the names and
  /// average pitches for its selector.
  static List<BeatriceVoiceInfo> _readVoices(String path) {
    String text;
    try {
      text = File(path).readAsStringSync();
    } catch (_) {
      return const [];
    }
    final voices = <BeatriceVoiceInfo>[];
    final header = RegExp(r'^\[voice\.(\d+)\]\s*(?:#.*)?$');
    final assignment = RegExp(r'^([A-Za-z0-9_]+)\s*=\s*(.+?)\s*(?:#.*)?$');
    int? current;
    var name = '';
    double? pitch;
    void flush() {
      if (current != null && pitch != null) {
        voices.add(BeatriceVoiceInfo(
          index: current,
          name: name.isEmpty ? 'ID $current' : name,
          averagePitch: pitch,
        ));
      }
    }

    for (final rawLine in text.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final section = header.firstMatch(line);
      if (section != null) {
        flush();
        current = int.parse(section.group(1)!);
        name = '';
        pitch = null;
        continue;
      }
      if (line.startsWith('[')) {
        flush();
        current = null;
        continue;
      }
      if (current == null) continue;
      final match = assignment.firstMatch(line);
      if (match == null) continue;
      final key = match.group(1);
      final value = match.group(2)!.trim();
      if (key == 'name' && value.length >= 2) {
        final quote = value[0];
        if ((quote == '"' || quote == "'") && value.endsWith(quote)) {
          name = value.substring(1, value.length - 1);
        }
      } else if (key == 'average_pitch') {
        pitch = double.tryParse(value);
      }
    }
    flush();
    voices.sort((a, b) => a.index.compareTo(b.index));
    return voices;
  }

  static String _normalize(String path) {
    final expanded =
        path.startsWith('~') && Platform.environment['USERPROFILE'] != null
            ? path.replaceFirst('~', Platform.environment['USERPROFILE']!)
            : path;
    return expanded.replaceAll('/', Platform.pathSeparator);
  }

  static String _join(String root, String relative) =>
      '$root${Platform.pathSeparator}'
      '${relative.replaceAll('/', Platform.pathSeparator)}';
}

class _ResolvedPath {
  final String? path;
  final String? folder;
  final String? error;

  const _ResolvedPath({this.path, this.folder, this.error});
}
