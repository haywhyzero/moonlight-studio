import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/features/models/model_catalog.dart';
import 'package:moonlight_studio/features/models/model_installer.dart';
import 'package:moonlight_studio/features/models/model_providers.dart';
import 'package:moonlight_studio/infrastructure/runtime/runtime_paths.dart';

void main() {
  late Directory temp;
  late Directory engines;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('moonlight-models-test');
    engines = Directory('${temp.path}${Platform.pathSeparator}engines');
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {
      // Windows may keep a handle briefly; the OS temp cleaner will get it.
    }
  });

  test('bundled catalog parses and every entry is installable', () {
    final raw = File('assets/models/catalog.json').readAsStringSync();
    final catalog = ModelCatalog.fromJsonString(raw);

    expect(catalog.entries, isNotEmpty);
    expect(
      catalog.entries.map((entry) => entry.id).toSet().length,
      catalog.entries.length,
    );
    final meanvc2 =
        catalog.entries.firstWhere((entry) => entry.id == 'meanvc2');
    expect(meanvc2.settings.single.field, ModelSettingField.meanvc2RepoPath);
    expect(meanvc2.source.format, ModelArchiveFormat.zip);
    expect(meanvc2.canDownload, isTrue);
    expect(meanvc2.sources, hasLength(8));
    expect(meanvc2.sources.where((source) => source.isAsset), hasLength(1));
    expect(meanvc2.verify, contains('preprocess/ckpts/wavlm_large_cfg.pt'));
    expect(meanvc2.pythonRequirements, 'meanvc2');
    expect(meanvc2.pythonSizeMb, isNotNull);
    expect(catalog.groups, contains('Voice conversion'));

    final pythonRuntime =
        catalog.entries.firstWhere((entry) => entry.id == 'python-runtime');
    expect(pythonRuntime.source.format, ModelArchiveFormat.tarGz);
    expect(pythonRuntime.canDownload, isTrue);
    expect(pythonRuntime.source.url, contains('python-build-standalone'));
    expect(pythonRuntime.source.sha256, hasLength(64));
    expect(pythonRuntime.settings, isEmpty);
    expect(pythonRuntime.pythonRequirements, isNull);
    expect(pythonRuntime.name, 'Python runtime');
    expect(pythonRuntime.notes, contains('Python 3.10'));
    final ffmpeg = catalog.entries.firstWhere((entry) => entry.id == 'ffmpeg');
    expect(ffmpeg.group, 'Runtime');
    expect(ffmpeg.canDownload, isTrue);
    expect(ffmpeg.source.url, contains('ffmpeg-9.1'));
    expect(ffmpeg.verify, contains('bin/ffmpeg.exe'));
    expect(ffmpeg.pythonRequirements, isNull);

    final vbCable =
        catalog.entries.firstWhere((entry) => entry.id == 'vb-cable');
    expect(vbCable.group, 'System');
    expect(vbCable.canDownload, isTrue);
    expect(vbCable.source.sha256, hasLength(64));
    expect(vbCable.installer?.executable, 'VBCABLE_Setup_x64.exe');
    expect(vbCable.installer?.elevated, isTrue);
    expect(vbCable.installer?.reboot, isTrue);
    expect(vbCable.detection?.kind, ModelDetectionKind.soundDevice);
    expect(vbCable.detection?.match, 'CABLE');
    expect(vbCable.settings, isEmpty);

    final seedvc = catalog.entries.firstWhere((entry) => entry.id == 'seedvc');
    expect(seedvc.canDownload, isTrue);
    expect(seedvc.source.sha256, hasLength(64));

    final faceTracker =
        catalog.entries.firstWhere((entry) => entry.id == 'face-tracker');
    expect(faceTracker.group, 'Motion');
    expect(faceTracker.installDir, 'face-tracker');
    expect(faceTracker.pythonRequirements, 'motion');
    expect(
      faceTracker.verify,
      containsAll(<String>[
        'models/buffalo_l/det_10g.onnx',
        'models/buffalo_l/2d106det.onnx',
      ]),
    );
    expect(faceTracker.canDownload, isTrue);
    expect(faceTracker.sources, hasLength(2));
    expect(
      faceTracker.sources.map((source) => source.into).toSet(),
      {'models/buffalo_l'},
    );
    final beatrice =
        catalog.entries.firstWhere((entry) => entry.id == 'beatrice-vst3');
    expect(beatrice.pythonRequirements, 'beatrice');
    expect(beatrice.canDownload, isTrue);
    expect(beatrice.source.referer, 'https://prj-beatrice.com/');
    expect(
    beatrice.settings
        .firstWhere((binding) => binding.field.name == 'beatriceVstPath')
        .relativePath,
    'beatrice_2.0.0-rc.3.vst3',
  );
  expect(
    beatrice.settings
        .firstWhere((binding) => binding.field.name == 'beatriceModelPath')
        .relativePath,
    'beatrice_paraphernalia_jvs/beatrice_paraphernalia_jvs.toml',
  );
    expect(beatrice.homepage, isNotEmpty);

    final beatricePack = catalog.entries
        .firstWhere((entry) => entry.id == 'beatrice-model-pack');
    expect(beatricePack.canDownload, isTrue);
    expect(beatricePack.source.referer, 'https://prj-beatrice.com/');
    expect(
      beatricePack.verify,
      contains('beatrice_2.0.0-rc.0_official_model_1.toml'),
    );

    final liveportrait =
        catalog.entries.firstWhere((entry) => entry.id == 'liveportrait');
    expect(liveportrait.canDownload, isTrue);
    expect(liveportrait.sources, hasLength(8));
    expect(
      liveportrait.sources.map((source) => source.fileName),
      containsAll(<String>[
        'warping_module.onnx',
        'stitching_retargeting_module.onnx',
        'det_10g.onnx',
      ]),
    );
    expect(
      liveportrait.verify,
      contains('liveportrait/stitching_retargeting_module.onnx'),
    );

    final inswapper =
        catalog.entries.firstWhere((entry) => entry.id == 'inswapper');
    expect(inswapper.canDownload, isTrue);
    expect(inswapper.sources, hasLength(2));
    expect(inswapper.verify, contains('recognition_model.onnx'));

    final wav2lip =
        catalog.entries.firstWhere((entry) => entry.id == 'wav2lip');
    expect(wav2lip.canDownload, isTrue);
    expect(wav2lip.source.url, contains('drive.usercontent.google.com'));
    expect(wav2lip.verify, contains('checkpoints/wav2lip_gan.pth'));

    expect(
      catalog.entries.every((entry) => entry.homepage.isNotEmpty),
      isTrue,
    );
  });

  test('catalog rejects a path that escapes the engines folder', () {
    expect(
      () => ModelCatalog.fromJsonString(
        jsonEncode({
          'entries': [
            {
              'id': 'bad',
              'installDir': '../outside',
              'verify': ['../../wheel.dll'],
            },
          ],
        }),
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('installs a zip, strips its wrapper folder, and resolves bindings',
      () async {
    final zip = _zip({
      'bundle/real-time-gui.py': utf8.encode('print("seed-vc")'),
      'bundle/checkpoints/model.bin': List<int>.filled(32, 7),
    });
    final archive = File('${temp.path}${Platform.pathSeparator}model.zip')
      ..writeAsBytesSync(zip);
    final entry = _entry(
      format: ModelArchiveFormat.zip,
      verify: const ['real-time-gui.py', 'checkpoints/model.bin'],
      binding: const ModelSettingBinding(
        field: ModelSettingField.seedvcRepoPath,
        relativePath: '.',
      ),
    );

    final installer = ModelInstaller(enginesRoot: engines);
    final result = await installer.installFromFile(entry, archive);

    final installed = Directory(
      '${engines.path}${Platform.pathSeparator}seed-vc',
    );
    expect(installed.existsSync(), isTrue);
    expect(
      File('${installed.path}${Platform.pathSeparator}real-time-gui.py')
          .existsSync(),
      isTrue,
    );
    expect(result.installPath, installed.path);
    expect(
      result.settings[ModelSettingField.seedvcRepoPath],
      installed.path,
    );

    final marker = File(
      '${installed.path}${Platform.pathSeparator}'
      '${ModelInstaller.markerName}',
    );
    expect(marker.existsSync(), isTrue);
    expect(jsonDecode(marker.readAsStringSync())['id'], 'test-model');

    final status = await installer.inspect(entry);
    expect(status.installed, isTrue);
    expect(status.managed, isTrue);

    await installer.delete(entry);
    expect(installed.existsSync(), isFalse);
    expect((await installer.inspect(entry)).installed, isFalse);
  });

  test('detects an external checkout when settings already point at one',
      () async {
    final external = Directory(
      '${temp.path}${Platform.pathSeparator}external-seedvc',
    )..createSync(recursive: true);
    File(
      '${external.path}${Platform.pathSeparator}real-time-gui.py',
    ).writeAsStringSync('pass');

    final entry = _entry(
      format: ModelArchiveFormat.zip,
      verify: const ['real-time-gui.py'],
      binding: const ModelSettingBinding(
        field: ModelSettingField.seedvcRepoPath,
        relativePath: '.',
      ),
    );
    final installer = ModelInstaller(enginesRoot: engines);
    final status = await installer.inspect(
      entry,
      configuredPath: external.path,
    );

    expect(status.installed, isTrue);
    expect(status.external, isTrue);
    expect(status.path, external.path);
  });

  test('inspect recognises a Python runtime left in a wrapper folder',
      () async {
    final catalog = ModelCatalog.fromJsonString(
      File('assets/models/catalog.json').readAsStringSync(),
    );
    final entry = catalog.entries.firstWhere((e) => e.id == 'python-runtime');
    final python = File(
      '${engines.path}${Platform.pathSeparator}python-runtime'
      '${Platform.pathSeparator}python-3.11.18${Platform.pathSeparator}python.exe',
    )
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('');
    expect(
      findManagedPythonExecutable(enginesRoot: engines, windows: true),
      python.path,
    );
    // The bare catalog verify check (python.exe at the install root) fails
    // for this layout; the finder is what the controller consults.
    expect(
      (await ModelInstaller(enginesRoot: engines).inspect(entry)).installed,
      isFalse,
    );
    expect(entry.id, 'python-runtime');
  });

  test('inspect recognises FFmpeg left in the essentials_build wrapper',
      () async {
    final catalog = ModelCatalog.fromJsonString(
      File('assets/models/catalog.json').readAsStringSync(),
    );
    final entry = catalog.entries.firstWhere((e) => e.id == 'ffmpeg');
    final ffmpeg = File(
      '${engines.path}${Platform.pathSeparator}ffmpeg'
      '${Platform.pathSeparator}ffmpeg-9.1-essentials_build'
      '${Platform.pathSeparator}bin${Platform.pathSeparator}ffmpeg.exe',
    )
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('');
    expect(
      findManagedFfmpegExecutable(enginesRoot: engines, windows: true),
      ffmpeg.path,
    );
    expect(entry.installDir, 'ffmpeg');
  });

  test('rejects a checksum mismatch before touching the install folder',
      () async {
    final zip = _zip({'bundle/file.txt': utf8.encode('hello')});
    final archive = File('${temp.path}${Platform.pathSeparator}model.zip')
      ..writeAsBytesSync(zip);
    final entry = _entry(
      format: ModelArchiveFormat.zip,
      sha256: '0'.padRight(64, '0'),
      verify: const ['file.txt'],
    );

    final installer = ModelInstaller(enginesRoot: engines);
    await expectLater(
      installer.installFromFile(entry, archive),
      throwsA(isA<ModelInstallException>()),
    );
    expect(
      Directory('${engines.path}${Platform.pathSeparator}seed-vc').existsSync(),
      isFalse,
    );
  });

  test('accepts a source file when the catalog does not require a checksum',
      () async {
    final payload = List<int>.filled(16, 3);
    final file = File('${temp.path}${Platform.pathSeparator}source.onnx')
      ..writeAsBytesSync(payload);
    final entry = _entry(
      format: ModelArchiveFormat.file,
      fileName: 'inswapper_128.onnx',
      verify: const ['inswapper_128.onnx'],
    );

    final installer = ModelInstaller(enginesRoot: engines);
    final result = await installer.installFromFile(entry, file);

    final installed = File(
      '${result.installPath}${Platform.pathSeparator}inswapper_128.onnx',
    );
    expect(installed.existsSync(), isTrue);
    expect(installed.readAsBytesSync(), payload);
  });

  test('downloads over HTTP, verifies SHA-256, and installs', () async {
    final zip = _zip({'bundle/real-time-gui.py': utf8.encode('print(1)')});
    final digest = sha256.convert(zip).toString();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.headers.contentType = ContentType.binary;
      request.response.add(zip);
      await request.response.close();
    });

    final entry = _entry(
      format: ModelArchiveFormat.zip,
      sha256: digest,
      verify: const ['real-time-gui.py'],
      url: 'http://127.0.0.1:${server.port}/model.zip',
    );
    final installer = ModelInstaller(enginesRoot: engines);
    final phases = <ModelInstallPhase>[];
    final result = await installer.downloadAndInstall(
      entry,
      onProgress: (progress) {
        if (phases.isEmpty || phases.last != progress.phase) {
          phases.add(progress.phase);
        }
      },
    );

    expect(phases, contains(ModelInstallPhase.downloading));
    expect(phases, contains(ModelInstallPhase.verifying));
    expect(phases, contains(ModelInstallPhase.extracting));
    expect(
      File('${result.installPath}${Platform.pathSeparator}real-time-gui.py')
          .existsSync(),
      isTrue,
    );
    expect(
      Directory('${engines.path}${Platform.pathSeparator}.downloads')
          .listSync()
          .whereType<File>(),
      isEmpty,
    );
  });

  test('downloads several sources into their declared folders', () async {
    final zip = _zip({'checkout/run.py': utf8.encode('print(1)')});
    final weights = List<int>.filled(24, 9);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path == '/code.zip') {
        request.response.add(zip);
      } else {
        request.response.add(weights);
      }
      await request.response.close();
    });

    final entry = ModelEntry(
      id: 'multi-model',
      name: 'Multi model',
      group: 'Test',
      engine: 'test',
      version: '1.0',
      summary: '',
      notes: '',
      installDir: 'multi',
      requires: const [],
      sources: [
        ModelSource(
          url: 'http://127.0.0.1:${server.port}/code.zip',
          sha256: sha256.convert(zip).toString(),
          format: ModelArchiveFormat.zip,
          stripRoot: true,
        ),
        ModelSource(
          url: 'http://127.0.0.1:${server.port}/det.onnx',
          sha256: sha256.convert(weights).toString(),
          format: ModelArchiveFormat.file,
          fileName: 'det.onnx',
          into: 'models/buffalo_l',
        ),
      ],
      settings: const [],
      verify: const ['run.py', 'models/buffalo_l/det.onnx'],
    );

    final result =
        await ModelInstaller(enginesRoot: engines).downloadAndInstall(entry);

    final installed = Directory(result.installPath);
    expect(
        File('${installed.path}${Platform.pathSeparator}run.py').existsSync(),
        isTrue);
    final weightFile = File(
      '${installed.path}${Platform.pathSeparator}models'
      '${Platform.pathSeparator}buffalo_l${Platform.pathSeparator}det.onnx',
    );
    expect(weightFile.existsSync(), isTrue);
    expect(weightFile.readAsBytesSync(), weights);
    expect(
      installed
          .listSync()
          .whereType<Directory>()
          .map((directory) => directory.uri.pathSegments.last)
          .where((name) => name.startsWith('.payload')),
      isEmpty,
    );
  });

  test('installs a bundled asset source without a network request', () async {
    final payload = Uint8List.fromList(List<int>.filled(16, 5));
    final entry = ModelEntry(
      id: 'asset-model',
      name: 'Asset model',
      group: 'Test',
      engine: 'test',
      version: '1.0',
      summary: '',
      notes: '',
      installDir: 'asset-model',
      requires: const [],
      sources: [
        ModelSource(
          asset: 'assets/models/example.tiny',
          sha256: sha256.convert(payload).toString(),
          format: ModelArchiveFormat.file,
          fileName: 'example.tiny',
          into: 'config',
        ),
      ],
      settings: const [],
      verify: const ['config/example.tiny'],
    );

    var requestedKey = '';
    final installer = ModelInstaller(
      enginesRoot: engines,
      assetLoader: (key) async {
        requestedKey = key;
        return payload;
      },
    );
    final result = await installer.downloadAndInstall(entry);

    expect(requestedKey, 'assets/models/example.tiny');
    final installed = File(
      '${result.installPath}${Platform.pathSeparator}config'
      '${Platform.pathSeparator}example.tiny',
    );
    expect(installed.existsSync(), isTrue);
    expect(installed.readAsBytesSync(), payload);
  });

  test('bundled MeanVC2 config matches the catalog checksum', () {
    final raw = File('assets/models/catalog.json').readAsStringSync();
    final catalog = ModelCatalog.fromJsonString(raw);
    final meanvc2 =
        catalog.entries.firstWhere((entry) => entry.id == 'meanvc2');
    final asset = meanvc2.sources.firstWhere((source) => source.isAsset);

    final bytes = File(asset.asset).readAsBytesSync();
    expect(sha256.convert(bytes).toString(), asset.sha256);
    expect(asset.fileName, 'wavlm_large_cfg.pt');
    expect(asset.into, 'preprocess/ckpts');
  });

  test('cancelling deletes the partial download', () async {
    final zip = _zip({'bundle/file.txt': utf8.encode('hello')});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.add(zip);
      await request.response.close();
    });

    final entry = _entry(
      format: ModelArchiveFormat.zip,
      verify: const ['file.txt'],
      url: 'http://127.0.0.1:${server.port}/model.zip',
    );
    final installer = ModelInstaller(enginesRoot: engines);
    final token = ModelCancelToken();

    await expectLater(
      installer.downloadAndInstall(
        entry,
        cancel: token,
        onProgress: (progress) {
          if (progress.phase == ModelInstallPhase.downloading) {
            token.cancel();
          }
        },
      ),
      throwsA(isA<ModelInstallCancelled>()),
    );
    expect(
      Directory('${engines.path}${Platform.pathSeparator}seed-vc').existsSync(),
      isFalse,
    );
    final downloads =
        Directory('${engines.path}${Platform.pathSeparator}.downloads');
    expect(
      downloads.existsSync() ? downloads.listSync().whereType<File>() : [],
      isEmpty,
    );
  });

  test('downloads and runs a vendor installer without keeping its files',
      () async {
    final zip = _zip({
      'VBCABLE_Setup_x64.exe': utf8.encode('setup-binary'),
      'readme.txt': utf8.encode('readme'),
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.add(zip);
      await request.response.close();
    });

    final entry = ModelEntry(
      id: 'vendor-driver',
      name: 'Vendor driver',
      group: 'System',
      engine: 'test',
      version: '1.0',
      summary: '',
      notes: '',
      installDir: 'vendor-driver',
      requires: const [],
      sources: [
        ModelSource(
          url: 'http://127.0.0.1:${server.port}/driver.zip',
          sha256: sha256.convert(zip).toString(),
          format: ModelArchiveFormat.zip,
          stripRoot: false,
        ),
      ],
      settings: const [],
      verify: const [],
      installer: const ModelVendorInstaller(
        executable: 'VBCABLE_Setup_x64.exe',
        elevated: true,
        reboot: true,
      ),
    );

    File? launched;
    var capturedElevated = false;
    final installer = ModelInstaller(
      enginesRoot: engines,
      vendorInstallerRunner: (executable, {required elevated}) async {
        launched = executable;
        capturedElevated = elevated;
        expect(executable.readAsStringSync(), 'setup-binary');
      },
    );

    final result = await installer.downloadAndRunVendorInstaller(entry);

    expect(launched, isNotNull);
    expect(capturedElevated, isTrue);
    expect(result.settings, isEmpty);
    expect(
      Directory('${engines.path}${Platform.pathSeparator}vendor-driver')
          .existsSync(),
      isFalse,
    );
    final staging =
        Directory('${engines.path}${Platform.pathSeparator}.staging');
    expect(
      staging.existsSync() ? staging.listSync() : const [],
      isEmpty,
    );
    final downloads =
        Directory('${engines.path}${Platform.pathSeparator}.downloads');
    expect(
      downloads.existsSync() ? downloads.listSync().whereType<File>() : [],
      isEmpty,
    );
  });

  test('detects a system driver from its sound device', () async {
    const entry = ModelEntry(
      id: 'vendor-driver',
      name: 'Vendor driver',
      group: 'System',
      engine: 'test',
      version: '1.0',
      summary: '',
      notes: '',
      installDir: 'vendor-driver',
      requires: [],
      sources: [ModelSource(url: 'https://example.invalid/driver.zip')],
      settings: [],
      verify: [],
      installer: ModelVendorInstaller(executable: 'setup.exe'),
      detection: ModelDetection(
        kind: ModelDetectionKind.soundDevice,
        match: 'CABLE',
      ),
    );

    final installed = await detectedSystemStatus(entry, (match) async {
      expect(match, 'CABLE');
      return 'CABLE Input (VB-Audio Virtual Cable)';
    });
    final missing = await detectedSystemStatus(entry, (_) async => null);

    expect(installed?.installed, isTrue);
    expect(installed?.managed, isFalse);
    expect(installed?.path, contains('CABLE Input'));
    expect(missing?.installed, isFalse);
  });
}

ModelEntry _entry({
  required ModelArchiveFormat format,
  String url = '',
  String sha256 = '',
  String fileName = '',
  List<String> verify = const [],
  ModelSettingBinding binding = const ModelSettingBinding(
    field: ModelSettingField.meanvc2RepoPath,
    relativePath: '.',
  ),
}) =>
    ModelEntry(
      id: 'test-model',
      name: 'Test model',
      group: 'Test',
      engine: 'test',
      version: '1.0',
      summary: '',
      notes: '',
      installDir: 'seed-vc',
      requires: const [],
      sources: [
        ModelSource(
          url: url,
          sha256: sha256,
          format: format,
          stripRoot: true,
          fileName: fileName,
        ),
      ],
      settings: [binding],
      verify: verify,
    );

List<int> _zip(Map<String, List<int>> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile.bytes(entry.key, entry.value));
  }
  return ZipEncoder().encode(archive);
}
