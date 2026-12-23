import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'model_catalog.dart';

export '../../infrastructure/runtime/runtime_paths.dart'
    show defaultEnginesRoot;

/// Reads a bundled asset by its key (`assets/models/...`).
typedef ModelAssetLoader = Future<Uint8List> Function(String key);

/// Runs a vendor program after its package has been downloaded and extracted.
///
/// Injected in tests so the driver setup is never launched from a test run.
typedef VendorInstallerRunner = Future<void> Function(
  File executable, {
  required bool elevated,
});

enum ModelInstallPhase {
  idle,
  downloading,
  verifying,
  extracting,
  finalizing,
}

class ModelInstallProgress {
  final ModelInstallPhase phase;
  final int receivedBytes;
  final int totalBytes;

  const ModelInstallProgress({
    required this.phase,
    this.receivedBytes = 0,
    this.totalBytes = 0,
  });

  double? get fraction =>
      totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;
}

/// Polled between chunks and before expensive steps. Not a `Future` because
/// cancellation must interrupt a download immediately.
class ModelCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }

  void throwIfCancelled() {
    if (_cancelled) throw const ModelInstallCancelled();
  }
}

class ModelInstallCancelled implements Exception {
  const ModelInstallCancelled();

  @override
  String toString() => 'Model installation was cancelled.';
}

class ModelInstallException implements Exception {
  final String message;

  const ModelInstallException(this.message);

  @override
  String toString() => message;
}

class ModelInstallResult {
  final ModelEntry entry;
  final String installPath;
  final Map<ModelSettingField, String> settings;

  const ModelInstallResult({
    required this.entry,
    required this.installPath,
    required this.settings,
  });
}

/// What is on disk for one catalog entry.
class ModelEntryStatus {
  final bool installed;

  /// True when this manager wrote the marker file. False means the files were
  /// placed by hand or the settings already point at an external checkout.
  final bool managed;

  final String path;
  final String? version;
  final DateTime? installedAt;
  final List<String> missing;

  const ModelEntryStatus({
    required this.installed,
    required this.managed,
    required this.path,
    this.version,
    this.installedAt,
    this.missing = const [],
  });

  bool get external => installed && !managed;

  static const empty = ModelEntryStatus(
    installed: false,
    managed: false,
    path: '',
  );
}

/// Downloads, verifies, extracts, and removes catalog entries.
///
/// Network and filesystem access are injectable so tests can drive a local
/// HTTP server instead of the internet.
class ModelInstaller {
  static const markerName = '.moonlight-model.json';

  final Directory enginesRoot;
  final HttpClient Function() _clientFactory;
  final ModelAssetLoader _assetLoader;
  final VendorInstallerRunner _vendorInstallerRunner;

  ModelInstaller({
    required this.enginesRoot,
    HttpClient Function()? clientFactory,
    ModelAssetLoader? assetLoader,
    VendorInstallerRunner? vendorInstallerRunner,
  })  : _clientFactory = clientFactory ?? HttpClient.new,
        _assetLoader = assetLoader ?? _loadBundledAsset,
        _vendorInstallerRunner =
            vendorInstallerRunner ?? _launchVendorInstaller;

  static Future<Uint8List> _loadBundledAsset(String key) async {
    final data = await rootBundle.load(key);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  Directory entryDirectory(ModelEntry entry) => Directory(
        _join(enginesRoot.path, entry.installDir),
      );

  /// Resolves a catalog binding to an absolute path below [installPath].
  String resolveBinding(
    ModelSettingBinding binding,
    String installPath,
  ) {
    if (binding.relativePath == '.') return installPath;
    final relative =
        binding.relativePath.replaceAll('/', Platform.pathSeparator);
    return _join(installPath, relative);
  }

  Map<ModelSettingField, String> settingsFor(
    ModelEntry entry,
    String installPath,
  ) =>
      {
        for (final binding in entry.settings)
          binding.field: resolveBinding(binding, installPath),
      };

  Future<ModelEntryStatus> inspect(
    ModelEntry entry, {
    String? configuredPath,
  }) async {
    final managedDir = entryDirectory(entry);
    final marker = _readMarker(managedDir);
    final missingHere = _missingIn(managedDir.path, entry);
    if (missingHere.isEmpty && (marker != null || managedDir.existsSync())) {
      return ModelEntryStatus(
        installed: true,
        managed: marker != null,
        path: managedDir.path,
        version: marker?.version ?? entry.version,
        installedAt: marker?.installedAt,
      );
    }

    final external = configuredPath?.trim() ?? '';
    if (external.isNotEmpty) {
      final type = FileSystemEntity.typeSync(external);
      final externalMissing = type == FileSystemEntityType.directory
          ? _missingIn(external, entry)
          : const <String>[];
      if (type == FileSystemEntityType.file || externalMissing.isEmpty) {
        return ModelEntryStatus(
          installed: true,
          managed: false,
          path: external,
          version: entry.version,
        );
      }
    }

    return ModelEntryStatus(
      installed: false,
      managed: false,
      path: managedDir.path,
      missing: missingHere,
    );
  }

  Future<ModelInstallResult> downloadAndInstall(
    ModelEntry entry, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    if (!entry.canDownload) {
      throw const ModelInstallException(
        'This model has no download URL yet. Use "Install from file" with '
        'the archive from the vendor.',
      );
    }
    final archives = await _downloadSources(
      entry,
      onProgress: onProgress,
      cancel: cancel,
    );
    try {
      return await _installSources(
        entry,
        archives,
        origin: 'download',
        onProgress: onProgress,
        cancel: cancel,
      );
    } finally {
      for (final archive in archives) {
        await _deleteFileQuietly(archive);
      }
    }
  }

  /// Downloads a vendor package, verifies it, extracts it to a temporary
  /// folder, and runs the declared program.
  ///
  /// Used for system components such as VB-CABLE that must be installed by
  /// their own signed setup rather than copied into the engines folder.
  Future<ModelInstallResult> downloadAndRunVendorInstaller(
    ModelEntry entry, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    final spec = entry.installer;
    if (spec == null) {
      throw ModelInstallException(
        '${entry.name} is not a vendor installer entry.',
      );
    }
    if (!entry.canDownload) {
      throw const ModelInstallException(
        'This installer has no download URL yet. Use "Install from file" '
        'with the package from the vendor.',
      );
    }
    final archives = await _downloadSources(
      entry,
      onProgress: onProgress,
      cancel: cancel,
    );
    try {
      return await _runVendorInstaller(
        entry,
        spec,
        archives,
        onProgress: onProgress,
        cancel: cancel,
      );
    } finally {
      for (final archive in archives) {
        await _deleteFileQuietly(archive);
      }
    }
  }

  Future<List<File>> _downloadSources(
    ModelEntry entry, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    final downloadDir = Directory(_join(enginesRoot.path, '.downloads'));
    await downloadDir.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final archives = <File>[];
    try {
      for (var index = 0; index < entry.sources.length; index++) {
        final source = entry.sources[index];
        final part = File(
          _join(
            downloadDir.path,
            '${entry.id}-$stamp-$index'
            '.part${_archiveSuffix(source.format)}',
          ),
        );
        archives.add(part);
        if (source.isAsset) {
          await _copyAsset(source, part, cancel: cancel);
        } else {
          await _download(
            source,
            part,
            onProgress: onProgress,
            cancel: cancel,
          );
        }
        if (source.checksumExpected) {
          onProgress?.call(
            const ModelInstallProgress(phase: ModelInstallPhase.verifying),
          );
          await verifySha256(part, source.sha256, cancel: cancel);
        }
      }
      return archives;
    } catch (error) {
      for (final archive in archives) {
        await _deleteFileQuietly(archive);
      }
      rethrow;
    }
  }

  Future<ModelInstallResult> installFromFile(
    ModelEntry entry,
    File file, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    if (entry.installer != null) {
      return _installVendorFromFile(
        entry,
        file,
        onProgress: onProgress,
        cancel: cancel,
      );
    }
    if (!entry.singleSource || entry.sources.any((source) => source.isAsset)) {
      throw const ModelInstallException(
        'This model needs several separate pieces, so it cannot be installed '
        'from one archive. Use the Download button instead.',
      );
    }
    if (!file.existsSync()) {
      throw const ModelInstallException('The selected file no longer exists.');
    }
    return _installSources(
      entry,
      [file],
      origin: 'file',
      onProgress: onProgress,
      cancel: cancel,
    );
  }

  Future<ModelInstallResult> _installVendorFromFile(
    ModelEntry entry,
    File file, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    final spec = entry.installer!;
    if (!entry.singleSource) {
      throw const ModelInstallException(
        'This installer needs one package file, but the catalog lists several.',
      );
    }
    if (!file.existsSync()) {
      throw const ModelInstallException('The selected file no longer exists.');
    }
    final expected = entry.sources.single.sha256;
    if (expected.trim().isNotEmpty) {
      onProgress?.call(
        const ModelInstallProgress(phase: ModelInstallPhase.verifying),
      );
      await verifySha256(file, expected, cancel: cancel);
    }
    return _runVendorInstaller(
      entry,
      spec,
      [file],
      onProgress: onProgress,
      cancel: cancel,
    );
  }

  Future<ModelInstallResult> _runVendorInstaller(
    ModelEntry entry,
    ModelVendorInstaller spec,
    List<File> archives, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    if (archives.length != entry.sources.length) {
      throw ModelInstallException(
        'The catalog entry for ${entry.name} lists '
        '${entry.sources.length} downloads but ${archives.length} were '
        'provided.',
      );
    }
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final staging = Directory(
      _join(
        _join(enginesRoot.path, '.staging'),
        '${entry.id}-$stamp',
      ),
    );
    await staging.create(recursive: true);
    try {
      onProgress?.call(
        const ModelInstallProgress(phase: ModelInstallPhase.extracting),
      );
      final contentRoot = entry.sources.length == 1
          ? await _stageSingleSource(
              entry,
              entry.sources.first,
              archives.first,
              staging,
            )
          : await _stageMultipleSources(entry, archives, staging, cancel);
      cancel?.throwIfCancelled();
      final executable = _findVendorExecutable(contentRoot, spec.executable);
      if (executable == null) {
        throw ModelInstallException(
          '${entry.name} did not contain ${spec.executable}. Check the '
          'package from the vendor.',
        );
      }
      onProgress?.call(
        const ModelInstallProgress(phase: ModelInstallPhase.finalizing),
      );
      await _vendorInstallerRunner(
        executable,
        elevated: spec.elevated,
      );
      return ModelInstallResult(
        entry: entry,
        installPath: executable.parent.path,
        settings: const {},
      );
    } finally {
      await _deleteDirectoryQuietly(staging);
    }
  }

  static File? _findVendorExecutable(
    Directory root,
    String relativePath,
  ) {
    final direct = File(
      _join(
        root.path,
        relativePath.replaceAll('/', Platform.pathSeparator),
      ),
    );
    if (direct.existsSync()) return direct;
    final wanted = relativePath.split('/').last.toLowerCase();
    for (final entity in root.listSync(recursive: true)) {
      if (entity is File &&
          entity.uri.pathSegments.last.toLowerCase() == wanted) {
        return entity;
      }
    }
    return null;
  }

  static Future<void> _launchVendorInstaller(
    File executable, {
    required bool elevated,
  }) async {
    if (!Platform.isWindows) {
      throw const ModelInstallException(
        'This vendor installer only runs on Windows.',
      );
    }
    final quoted = _powershellQuote(executable.path);
    // M16: a vendor installer runs arbitrary code, and the elevated variant
    // runs it as admin. Verify its Authenticode signature before launching.
    final verifyScript =
        "\$ErrorActionPreference = 'Stop'; "
        'if ((Get-AuthenticodeSignature -LiteralPath '
        '$quoted).Status '
        '-ne [System.Management.Automation.SignatureStatus]::Valid) '
        '{ [Console]::Error.WriteLine((Get-AuthenticodeSignature '
        '-LiteralPath '
        '$quoted).Status); exit 3 }; exit 0';
    final ProcessResult verified;
    try {
      verified = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-Command', verifyScript],
      );
    } catch (error) {
      throw ModelInstallException(
        'Could not verify the signature of ${executable.path}: $error',
      );
    }
    if (verified.exitCode != 0) {
      final status = verified.stderr.toString().trim();
      throw ModelInstallException(
        'Refusing to run ${executable.uri.pathSegments.last}: it is not '
        'signed by a trusted certificate (signature status: '
        '${status.isEmpty ? verified.exitCode : status}). Re-download the '
        'file from the official source, or contact support.',
      );
    }
    final script = elevated
        ? "\$ErrorActionPreference = 'Stop'; "
            '\$p = Start-Process -FilePath $quoted -Verb RunAs -Wait -PassThru; '
            'exit \$p.ExitCode'
        : "\$ErrorActionPreference = 'Stop'; "
            '\$p = Start-Process -FilePath $quoted -Wait -PassThru; '
            'exit \$p.ExitCode';
    final ProcessResult result;
    try {
      result = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-Command', script],
      );
    } catch (error) {
      throw ModelInstallException(
        'Could not start ${executable.path}: $error',
      );
    }
    if (result.exitCode == 0) return;
    final detail = result.stderr.toString().trim().isNotEmpty
        ? result.stderr.toString().trim()
        : result.stdout.toString().trim();
    throw ModelInstallException(
      detail.isEmpty
          ? 'The ${executable.uri.pathSegments.last} installer did not finish '
              'successfully (exit ${result.exitCode}).'
          : 'The installer did not finish successfully: $detail',
    );
  }

  Future<void> delete(ModelEntry entry) async {
    final directory = entryDirectory(entry);
    if (!directory.existsSync()) return;
    try {
      await directory.delete(recursive: true);
    } on FileSystemException catch (error) {
      throw ModelInstallException(
        'Could not delete ${directory.path}: ${error.message}. Close any app '
        'that is using these model files and try again.',
      );
    }
  }

  /// Deletes staging and partial download folders left by a crash.
  Future<void> cleanTemporaryFiles() async {
    for (final name in const ['.staging', '.downloads']) {
      final directory = Directory(_join(enginesRoot.path, name));
      if (directory.existsSync()) {
        await directory.delete(recursive: true);
      }
    }
  }

  /// Extracts each archive or copies each single file, then promotes the
  /// combined staging tree to the final install directory.
  ///
  /// [archives] must line up with `entry.sources`. A single-source entry keeps
  /// its archive wrapper stripping; multi-source entries merge each piece into
  /// the `into` folder declared by its source.
  Future<ModelInstallResult> _installSources(
    ModelEntry entry,
    List<File> archives, {
    required String origin,
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    if (archives.length != entry.sources.length) {
      throw ModelInstallException(
        'The catalog entry for ${entry.name} lists '
        '${entry.sources.length} downloads but ${archives.length} were '
        'provided.',
      );
    }
    // Downloads are verified as they finish; a user-selected file is checked
    // here so a wrong archive never reaches the install folder.
    if (origin != 'download') {
      for (var index = 0; index < archives.length; index++) {
        final expected = entry.sources[index].sha256;
        if (expected.trim().isEmpty) continue;
        onProgress?.call(
          const ModelInstallProgress(phase: ModelInstallPhase.verifying),
        );
        await verifySha256(archives[index], expected, cancel: cancel);
      }
    }

    final stamp = DateTime.now().microsecondsSinceEpoch;
    final staging = Directory(
      _join(
        _join(enginesRoot.path, '.staging'),
        '${entry.id}-$stamp',
      ),
    );
    await staging.create(recursive: true);
    final finalDir = entryDirectory(entry);
    try {
      onProgress?.call(
        const ModelInstallProgress(phase: ModelInstallPhase.extracting),
      );
      // A single archive is staged directly so its wrapper folder can be
      // stripped. A single piece with an explicit `into` folder (including a
      // bundled asset) still goes through the per-source merge.
      final contentRoot =
          entry.sources.length == 1 && entry.sources.first.into == '.'
              ? await _stageSingleSource(
                  entry,
                  entry.sources.first,
                  archives.first,
                  staging,
                )
              : await _stageMultipleSources(entry, archives, staging, cancel);
      cancel?.throwIfCancelled();

      final missing = _missingIn(contentRoot.path, entry);
      if (missing.isNotEmpty) {
        throw ModelInstallException(
          '${entry.name} is missing ${missing.join(', ')} after extraction. '
          'Check that you selected the correct archive.',
        );
      }

      onProgress?.call(
        const ModelInstallProgress(phase: ModelInstallPhase.finalizing),
      );
      if (finalDir.existsSync()) {
        try {
          await finalDir.delete(recursive: true);
        } on FileSystemException catch (error) {
          throw ModelInstallException(
            'Could not replace ${finalDir.path}: ${error.message}. Close any '
            'app using these files and try again.',
          );
        }
      }
      await finalDir.parent.create(recursive: true);
      if (contentRoot.path == staging.path) {
        await staging.rename(finalDir.path);
      } else {
        await contentRoot.rename(finalDir.path);
        await staging.delete(recursive: true);
      }
      await _writeMarker(finalDir, entry, origin);
      return ModelInstallResult(
        entry: entry,
        installPath: finalDir.path,
        settings: settingsFor(entry, finalDir.path),
      );
    } catch (error) {
      await _deleteDirectoryQuietly(staging);
      rethrow;
    }
  }

  /// Extracts or copies one source into [destination] and returns the folder
  /// that holds its content (the archive wrapper is removed when requested).
  Future<Directory> _stageSourceInto(
    ModelSource source,
    File archive,
    Directory destination, {
    required String label,
  }) async {
    await destination.create(recursive: true);
    if (source.format == ModelArchiveFormat.file) {
      final name = source.fileName;
      if (name.isEmpty) {
        throw ModelInstallException(
          'The catalog did not name a destination file for $label.',
        );
      }
      await archive.copy(_join(destination.path, name));
      return destination;
    }
    final destinationPath = destination.path;
    final archivePath = archive.path;
    await Isolate.run(
      () => extractFileToDisk(archivePath, destinationPath),
    );
    return _flattenSingleFolder(source, destination);
  }

  Future<Directory> _stageSingleSource(
    ModelEntry entry,
    ModelSource source,
    File archive,
    Directory staging,
  ) =>
      _stageSourceInto(
        source,
        archive,
        staging,
        label: entry.name,
      );

  /// Stages every source under `staging/<into>`, then returns [staging].
  Future<Directory> _stageMultipleSources(
    ModelEntry entry,
    List<File> archives,
    Directory staging,
    ModelCancelToken? cancel,
  ) async {
    for (var index = 0; index < entry.sources.length; index++) {
      cancel?.throwIfCancelled();
      final source = entry.sources[index];
      final payload = Directory(
        _join(staging.path, '.payload-$index'),
      );
      try {
        final content = await _stageSourceInto(
          source,
          archives[index],
          payload,
          label: entry.name,
        );
        final target = source.into == '.'
            ? staging
            : Directory(
                _join(
                  staging.path,
                  source.into.replaceAll('/', Platform.pathSeparator),
                ),
              );
        await target.create(recursive: true);
        await _moveContents(content, target);
      } finally {
        await _deleteDirectoryQuietly(payload);
      }
    }
    return staging;
  }

  /// Moves every entry of [from] into [to], replacing same-named items.
  static Future<void> _moveContents(
    Directory from,
    Directory to,
  ) async {
    if (from.path == to.path) return;
    for (final entity in from.listSync()) {
      final name = entity.uri.pathSegments.lastWhere(
        (segment) => segment.isNotEmpty,
      );
      final target = _join(to.path, name);
      if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
        final existing = FileSystemEntity.typeSync(target);
        if (existing == FileSystemEntityType.directory) {
          await Directory(target).delete(recursive: true);
        } else {
          await File(target).delete();
        }
      }
      await entity.rename(target);
    }
  }

  static const _downloadUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  Future<void> _download(
    ModelSource source,
    File target, {
    void Function(ModelInstallProgress progress)? onProgress,
    ModelCancelToken? cancel,
  }) async {
    final client = _clientFactory();
    client.connectionTimeout = const Duration(seconds: 30);
    IOSink? sink;
    try {
      final request = await client.getUrl(Uri.parse(source.url));
      // Some vendor storage (Beatrice) is behind Cloudflare and rejects
      // non-browser clients. A browser user agent and the vendor page as the
      // referer are the same headers a normal download uses.
      request.headers.set(HttpHeaders.userAgentHeader, _downloadUserAgent);
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      request.headers.set(
        HttpHeaders.acceptLanguageHeader,
        'en-US,en;q=0.9',
      );
      if (source.referer.trim().isNotEmpty) {
        request.headers.set(HttpHeaders.refererHeader, source.referer.trim());
      }
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw ModelInstallException(
          'Download failed with HTTP ${response.statusCode}.',
        );
      }
      final total = response.contentLength;
      final file = await target.create(recursive: true);
      sink = file.openWrite();
      var received = 0;
      var lastEmit = 0;
      onProgress?.call(
        ModelInstallProgress(
          phase: ModelInstallPhase.downloading,
          totalBytes: total > 0 ? total : 0,
        ),
      );
      await for (final chunk in response) {
        cancel?.throwIfCancelled();
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastEmit >= 120) {
          lastEmit = now;
          onProgress?.call(
            ModelInstallProgress(
              phase: ModelInstallPhase.downloading,
              receivedBytes: received,
              totalBytes: total > 0 ? total : 0,
            ),
          );
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      onProgress?.call(
        ModelInstallProgress(
          phase: ModelInstallPhase.downloading,
          receivedBytes: received,
          totalBytes: total > 0 ? total : received,
        ),
      );
    } on ModelInstallCancelled {
      await sink?.close();
      sink = null;
      await _deleteFileQuietly(target);
      rethrow;
    } catch (error) {
      await sink?.close();
      sink = null;
      await _deleteFileQuietly(target);
      if (error is ModelInstallException) rethrow;
      throw ModelInstallException(_describeDownloadError(error, source));
    } finally {
      client.close(force: true);
    }
  }

  /// Turns raw transport errors into guidance a non-technical user can act
  /// on. TLS handshake failures are the common one: they usually mean a
  /// proxy/antivirus intercepting HTTPS, a dead connection, or an exhausted
  /// file host — never something wrong with the package itself.
  static String _describeDownloadError(Object error, ModelSource source) {
    final host = Uri.tryParse(source.url)?.host ?? source.url;
    if (error is HandshakeException ||
        error.toString().contains('HandshakeException') ||
        error.toString().contains('CERTIFICATE_VERIFY_FAILED')) {
      return 'The secure connection to $host failed. This is usually a '
          'proxy, VPN or antivirus that inspects HTTPS traffic, or a '
          'clock/certificate problem on this machine. Try again on a '
          'different network, or disable TLS inspection in your security '
          'software, then retry.';
    }
    if (error is SocketException) {
      return 'Could not reach $host (${error.osError?.message ?? error.message}). '
          'Check the connection and retry.';
    }
    return 'Download failed: $error';
  }

  Future<void> _copyAsset(
    ModelSource source,
    File target, {
    ModelCancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    try {
      final bytes = await _assetLoader(source.asset);
      cancel?.throwIfCancelled();
      final file = await target.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    } catch (error) {
      throw ModelInstallException(
        'Could not read the bundled file ${source.asset}: $error',
      );
    }
  }

  static Future<String> sha256OfFile(
    File file, {
    ModelCancelToken? cancel,
  }) async {
    final digest = await sha256.bind(file.openRead()).first;
    cancel?.throwIfCancelled();
    return digest.toString();
  }

  static Future<void> verifySha256(
    File file,
    String expected, {
    ModelCancelToken? cancel,
  }) async {
    final wanted = expected.trim().toLowerCase();
    if (wanted.isEmpty) return;
    final actual = await sha256OfFile(file, cancel: cancel);
    if (actual != wanted) {
      final expectedPreview =
          wanted.length <= 12 ? wanted : wanted.substring(0, 12);
      final actualPreview =
          actual.length <= 12 ? actual : actual.substring(0, 12);
      throw ModelInstallException(
        'The archive checksum does not match the catalog. Expected '
        '$expectedPreview…, got $actualPreview…. Delete the file and '
        'download it again.',
      );
    }
  }

  List<String> _missingIn(String root, ModelEntry entry) => [
        for (final relative in entry.verify)
          if (FileSystemEntity.typeSync(
                _join(root, relative.replaceAll('/', Platform.pathSeparator)),
              ) ==
              FileSystemEntityType.notFound)
            relative,
      ];

  /// Many archives contain one top-level folder. Promote its contents so the
  /// engine path is the checkout root rather than the archive wrapper.
  Directory _flattenSingleFolder(ModelSource source, Directory staging) {
    if (!source.stripRoot) return staging;
    final items = staging.listSync();
    if (items.length == 1 && items.single is Directory) {
      return items.single as Directory;
    }
    return staging;
  }

  _Marker? _readMarker(Directory installDir) {
    final file = File(_join(installDir.path, markerName));
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      final map = decoded.cast<String, dynamic>();
      final installedAt = DateTime.tryParse(
        map['installedAt'] is String ? map['installedAt'] as String : '',
      );
      return _Marker(
        version: map['version'] is String ? map['version'] as String : null,
        installedAt: installedAt,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeMarker(
    Directory installDir,
    ModelEntry entry,
    String origin,
  ) async {
    final marker = File(_join(installDir.path, markerName));
    try {
      await marker.writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'id': entry.id,
          'name': entry.name,
          'version': entry.version,
          'engine': entry.engine,
          'source': origin,
          'installedAt': DateTime.now().toUtc().toIso8601String(),
        }),
        flush: true,
      );
    } catch (_) {
      // The files are installed even if the marker cannot be written; the
      // entry then shows as "detected" instead of managed.
    }
  }

  static Future<void> _deleteFileQuietly(File file) async {
    try {
      if (file.existsSync()) await file.delete();
    } catch (_) {
      // Best effort: a leftover .part file is removed on the next cleanup.
    }
  }

  static Future<void> _deleteDirectoryQuietly(Directory directory) async {
    try {
      if (directory.existsSync()) await directory.delete(recursive: true);
    } catch (_) {
      // Best effort.
    }
  }
}

class _Marker {
  final String? version;
  final DateTime? installedAt;

  const _Marker({this.version, this.installedAt});
}

String _join(String root, String child) {
  if (root.endsWith(Platform.pathSeparator)) return '$root$child';
  return '$root${Platform.pathSeparator}$child';
}

String _powershellQuote(String value) => "'${value.replaceAll("'", "''")}'";

String _archiveSuffix(ModelArchiveFormat format) => switch (format) {
      ModelArchiveFormat.zip => '.zip',
      ModelArchiveFormat.tarGz => '.tar.gz',
      ModelArchiveFormat.file => '.bin',
    };
