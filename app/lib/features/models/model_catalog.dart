import 'dart:convert';

import 'package:flutter/services.dart';

/// A settings field a model installation can populate.
///
/// The string id matches the bundled catalog (`voice.meanvc2RepoPath`) so a
/// catalog can be edited without changing Dart code.
enum ModelSettingField {
  seedvcRepoPath('voice.seedvcRepoPath', 'Seed-VC checkout'),
  meanvc2RepoPath('voice.meanvc2RepoPath', 'MeanVC2 checkout'),
  beatriceVstPath('voice.beatriceVstPath', 'Beatrice VST3 bundle'),
  beatriceModelPath('voice.beatriceModelPath', 'Beatrice model pack');

  final String id;
  final String label;

  const ModelSettingField(this.id, this.label);

  static ModelSettingField? fromId(String id) {
    for (final field in values) {
      if (field.id == id) return field;
    }
    return null;
  }
}

/// How a model bundle is delivered.
enum ModelArchiveFormat {
  zip('zip'),
  tarGz('tar.gz'),
  file('file');

  final String id;

  const ModelArchiveFormat(this.id);

  static ModelArchiveFormat fromId(String id) {
    for (final format in values) {
      if (format.id == id) return format;
    }
    throw FormatException('Unknown model archive format "$id".');
  }
}

/// Where one settings key points after extraction.
///
/// [relativePath] is resolved against the model's install directory. `"."`
/// means the install directory itself; `"Contents/x86_64-win"` selects a
/// subfolder. Absolute paths are rejected when the catalog is loaded.
class ModelSettingBinding {
  final ModelSettingField field;
  final String relativePath;

  const ModelSettingBinding({
    required this.field,
    required this.relativePath,
  });

  factory ModelSettingBinding.fromJson(Map<String, dynamic> json) {
    final rawField = json['field'];
    final field =
        rawField is String ? ModelSettingField.fromId(rawField) : null;
    if (field == null) {
      throw FormatException('Unknown model settings field "$rawField".');
    }
    final relativePath = _string(json['path']) ?? '.';
    if (!_isSafeRelative(relativePath, allowDot: true)) {
      throw FormatException(
        'Model settings path "$relativePath" must stay inside the install '
        'directory.',
      );
    }
    return ModelSettingBinding(field: field, relativePath: relativePath);
  }
}

/// One downloadable piece of a catalog entry.
///
/// An entry can combine several pieces: upstream code is usually a GitHub
/// archive, while weights live as individual files on Hugging Face. [into]
/// places each piece below the entry's install directory so extraction
/// matches the layout the engine expects.
///
/// A piece can also come from the app bundle instead of the network. [asset]
/// names a path below `assets/`; this is how a small file that upstream only
/// publishes alongside a multi-gigabyte checkpoint (for example MeanVC2's
/// WavLM config) is installed without asking the user to extract it by hand.
class ModelSource {
  final String url;
  final String sha256;
  final ModelArchiveFormat format;
  final bool stripRoot;

  /// Destination file name when [format] is [ModelArchiveFormat.file].
  final String fileName;

  /// Directory below the install root. `"."` means the install root itself.
  final String into;

  /// Bundled asset key, such as `assets/models/meanvc2/cfg.pt`.
  final String asset;

  /// Optional `Referer` header for hosts that gate direct downloads.
  ///
  /// Cloudflare-protected vendor storage (Beatrice) rejects requests without
  /// a request coming from the vendor page.
  final String referer;

  const ModelSource({
    this.url = '',
    this.sha256 = '',
    this.format = ModelArchiveFormat.zip,
    this.stripRoot = true,
    this.fileName = '',
    this.into = '.',
    this.asset = '',
    this.referer = '',
  });

  bool get isAsset => asset.trim().isNotEmpty;
  bool get canDownload => url.trim().isNotEmpty || isAsset;
  bool get checksumExpected => sha256.trim().isNotEmpty;

  factory ModelSource.fromJson(Map<String, dynamic> json) {
    final format = ModelArchiveFormat.fromId(
      _string(json['format']) ?? ModelArchiveFormat.zip.id,
    );
    final fileName = _string(json['fileName']) ?? '';
    if (format == ModelArchiveFormat.file &&
        !_isSafeRelative(fileName, allowDot: false)) {
      throw FormatException(
        'A single-file model needs a plain "fileName", got "$fileName".',
      );
    }
    final into = _string(json['into']) ?? '.';
    if (!_isSafeRelative(into, allowDot: true)) {
      throw FormatException(
        'Model source "into" must stay inside the install directory, got '
        '"$into".',
      );
    }
    final asset = _string(json['asset']) ?? '';
    if (asset.isNotEmpty) {
      if (!_isSafeRelative(asset, allowDot: false)) {
        throw FormatException(
          'Model asset "$asset" must be a path below assets/.',
        );
      }
      if (format != ModelArchiveFormat.file) {
        throw const FormatException(
          'A bundled model asset must use the "file" format.',
        );
      }
    }
    return ModelSource(
      url: _string(json['url']) ?? '',
      sha256: _string(json['sha256']) ?? '',
      format: format,
      stripRoot: _bool(json['stripRoot'], true),
      fileName: fileName,
      into: into,
      asset: asset,
      referer: _string(json['referer']) ?? '',
    );
  }
}

/// A system-level program that must be run instead of copying files.
///
/// The only current example is the VB-CABLE audio driver. Its vendor package
/// cannot be installed silently: the signed setup registers a kernel device,
/// needs UAC, and usually needs a reboot, so the manager downloads and runs
/// the vendor executable and then detects the device.
class ModelVendorInstaller {
  /// Executable to run, relative to the extracted package root.
  final String executable;

  /// Start the vendor setup through UAC.
  final bool elevated;

  /// Tell the user a reboot may be required after the setup exits.
  final bool reboot;

  const ModelVendorInstaller({
    required this.executable,
    this.elevated = true,
    this.reboot = false,
  });

  factory ModelVendorInstaller.fromJson(Map<String, dynamic> json) {
    final executable = _string(json['executable']) ?? '';
    if (!_isSafeRelative(executable, allowDot: false)) {
      throw FormatException(
        'A vendor installer needs a plain executable path, got '
        '"$executable".',
      );
    }
    return ModelVendorInstaller(
      executable: executable,
      elevated: _bool(json['elevated'], true),
      reboot: _bool(json['reboot'], false),
    );
  }
}

/// How the manager recognises an already-installed system component.
enum ModelDetectionKind {
  soundDevice('soundDevice');

  final String id;

  const ModelDetectionKind(this.id);

  static ModelDetectionKind fromId(String id) {
    for (final kind in values) {
      if (kind.id == id) return kind;
    }
    throw FormatException('Unknown model detection kind "$id".');
  }
}

class ModelDetection {
  final ModelDetectionKind kind;

  /// Case-insensitive substring of the device name, such as `CABLE`.
  final String match;

  const ModelDetection({
    required this.kind,
    required this.match,
  });

  factory ModelDetection.fromJson(Map<String, dynamic> json) {
    final kind = ModelDetectionKind.fromId(
      _string(json['kind']) ?? ModelDetectionKind.soundDevice.id,
    );
    final match = _string(json['match']) ?? '';
    if (match.isEmpty) {
      throw const FormatException(
        'A model detection entry needs a non-empty "match" value.',
      );
    }
    return ModelDetection(kind: kind, match: match);
  }
}

/// One model the manager can install, remove, and bind to app settings.
class ModelEntry {
  final String id;
  final String name;
  final String group;
  final String engine;
  final String version;
  final String summary;
  final String notes;

  /// Folder name below the engines root. Never an absolute path.
  final String installDir;

  /// Human-readable prerequisites such as `python` or `cuda`.
  final List<String> requires;

  /// Requirements file stem under `python/requirements` that the model manager
  /// installs into a per-engine environment, or null for file-only entries.
  final String? pythonRequirements;

  /// Approximate download size of those packages, for the button label.
  final int? pythonSizeMb;

  final List<ModelSource> sources;
  final List<ModelSettingBinding> settings;

  /// Files or folders (relative to the install directory) that must exist
  /// before the entry counts as installed.
  final List<String> verify;

  /// Where to obtain files the app may not redistribute. Shown when the entry
  /// has no downloadable source (licensed or user-supplied engines).
  final String homepage;

  /// When set, the downloaded package is a vendor program to run rather than
  /// files to keep. The install folder is only a temporary staging area.
  final ModelVendorInstaller? installer;

  /// When set, an already-installed system component satisfies this entry.
  final ModelDetection? detection;

  const ModelEntry({
    required this.id,
    required this.name,
    required this.group,
    required this.engine,
    required this.version,
    required this.summary,
    required this.notes,
    required this.installDir,
    required this.requires,
    required this.sources,
    required this.settings,
    required this.verify,
    this.homepage = '',
    this.installer,
    this.detection,
    this.pythonRequirements,
    this.pythonSizeMb,
  });

  /// The first source, kept for callers that only need format hints.
  ModelSource get source =>
      sources.isEmpty ? const ModelSource() : sources.first;

  /// True when every declared source has a URL. A partially published entry
  /// is not downloadable so the manager never installs a subset.
  bool get canDownload =>
      sources.isNotEmpty && sources.every((source) => source.canDownload);

  /// Single-source entries can still be installed from one local archive.
  bool get singleSource => sources.length == 1;

  bool get bindsSettings => settings.isNotEmpty;

  bool get usesPython => pythonRequirements != null;

  /// True for entries whose package is a program to run (a driver or helper),
  /// not files that stay in the engines folder.
  bool get isVendorInstaller => installer != null;

  bool get needsReboot => installer?.reboot ?? false;

  String get settingsLabel => settings.isEmpty
      ? 'Files only'
      : settings.map((binding) => binding.field.label).join(', ');

  factory ModelEntry.fromJson(Map<String, dynamic> json) {
    final id = _string(json['id']);
    if (id == null || id.isEmpty) {
      throw const FormatException('A model entry is missing its id.');
    }
    final installDir = _string(json['installDir']) ?? id;
    if (!_isSafeRelative(installDir, allowDot: false)) {
      throw FormatException(
        'Model "$id" has an unsafe installDir "$installDir".',
      );
    }
    final rawSettings = json['settings'];
    final rawVerify = json['verify'];
    final rawRequires = json['requires'];
    final rawSource = json['download'];
    final sources = <ModelSource>[];
    if (rawSource is Map) {
      sources.add(ModelSource.fromJson(rawSource.cast<String, dynamic>()));
    } else if (rawSource is List) {
      for (final raw in rawSource) {
        if (raw is Map) {
          sources.add(ModelSource.fromJson(raw.cast<String, dynamic>()));
        }
      }
    }
    final rawInstaller = json['installer'];
    final rawDetection = json['detect'];
    final installer = rawInstaller is Map
        ? ModelVendorInstaller.fromJson(
            rawInstaller.cast<String, dynamic>(),
          )
        : null;
    if (installer != null && sources.isEmpty) {
      throw FormatException(
        'Model "$id" declares a vendor installer but no download source.',
      );
    }
    return ModelEntry(
      id: id,
      name: _string(json['name']) ?? id,
      group: _string(json['group']) ?? 'Other',
      engine: _string(json['engine']) ?? id,
      version: _string(json['version']) ?? '',
      summary: _string(json['summary']) ?? '',
      notes: _string(json['notes']) ?? '',
      installDir: installDir,
      requires: rawRequires is List
          ? rawRequires.whereType<String>().toList(growable: false)
          : const [],
      homepage: _string(json['homepage']) ?? '',
      installer: installer,
      detection: rawDetection is Map
          ? ModelDetection.fromJson(rawDetection.cast<String, dynamic>())
          : null,
      pythonRequirements: _string(json['pythonRequirements']),
      pythonSizeMb: _optionalInt(json['pythonSizeMb']),
      sources: List.unmodifiable(sources),
      settings: rawSettings is List
          ? [
              for (final raw in rawSettings)
                if (raw is Map)
                  ModelSettingBinding.fromJson(
                    raw.cast<String, dynamic>(),
                  ),
            ]
          : const [],
      verify: rawVerify is List
          ? [
              for (final raw in rawVerify)
                if (raw is String && _isSafeRelative(raw, allowDot: false)) raw,
            ]
          : const [],
    );
  }
}

/// The bundled list of installable models.
class ModelCatalog {
  static const assetPath = 'assets/models/catalog.json';

  final int schemaVersion;
  final List<ModelEntry> entries;

  const ModelCatalog({
    required this.schemaVersion,
    required this.entries,
  });

  static Future<ModelCatalog> load({AssetBundle? bundle}) async {
    final raw = await (bundle ?? rootBundle).loadString(assetPath);
    return ModelCatalog.fromJsonString(raw);
  }

  factory ModelCatalog.fromJsonString(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('The model catalog root must be an object.');
    }
    return ModelCatalog.fromJson(decoded.cast<String, dynamic>());
  }

  factory ModelCatalog.fromJson(Map<String, dynamic> json) {
    final rawEntries = json['entries'];
    if (rawEntries is! List) {
      throw const FormatException('The model catalog needs an entries list.');
    }
    final entries = <ModelEntry>[];
    final seen = <String>{};
    for (final raw in rawEntries) {
      if (raw is! Map) continue;
      final entry = ModelEntry.fromJson(raw.cast<String, dynamic>());
      if (!seen.add(entry.id)) {
        throw FormatException('Duplicate model id "${entry.id}".');
      }
      entries.add(entry);
    }
    return ModelCatalog(
      schemaVersion: _int(json['schemaVersion'], 1),
      entries: List.unmodifiable(entries),
    );
  }

  List<String> get groups {
    final seen = <String>{};
    return [
      for (final entry in entries)
        if (seen.add(entry.group)) entry.group,
    ];
  }

  List<ModelEntry> inGroup(String group) =>
      entries.where((entry) => entry.group == group).toList(growable: false);
}

String? _string(Object? value) => value is String ? value.trim() : null;

bool _bool(Object? value, bool fallback) => value is bool ? value : fallback;

int _int(Object? value, int fallback) =>
    value is num ? value.toInt() : fallback;

int? _optionalInt(Object? value) => value is num ? value.toInt() : null;

/// Rejects absolute paths, drive letters, and `..` segments. This keeps a
/// tampered catalog from extracting over the rest of the disk.
bool _isSafeRelative(String raw, {required bool allowDot}) {
  final value = raw.trim().replaceAll('\\', '/');
  if (value.isEmpty) return false;
  if (allowDot && value == '.') return true;
  if (value.startsWith('/')) return false;
  if (RegExp(r'^[a-zA-Z]:').hasMatch(value)) return false;
  final segments = value.split('/');
  if (segments.any((segment) => segment == '..' || segment.isEmpty)) {
    return false;
  }
  return true;
}
