import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/runtime/runtime_paths.dart';

void main() {
  late Directory temp;
  late Directory engines;
  late Directory app;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('moonlight-runtime-test');
    engines = Directory(_join(temp.path, 'engines'))
      ..createSync(recursive: true);
    app = Directory(_join(temp.path, 'app'))..createSync(recursive: true);
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {
      // Windows may keep a handle briefly; the OS temp cleaner will get it.
    }
  });

  test('finds a portable Python installed by the model manager', () {
    final python =
        _touch(_join(_join(engines.path, 'python-runtime'), 'python.exe'));

    expect(
      findManagedPythonExecutable(enginesRoot: engines, windows: true),
      python,
    );
  });

  test('accepts a python/ wrapper folder inside the runtime install', () {
    final python = _touch(
      _join(
          _join(_join(engines.path, 'python-runtime'), 'python'), 'python.exe'),
    );

    expect(
      findManagedPythonExecutable(enginesRoot: engines, windows: true),
      python,
    );
  });

  test('prefers a Python runtime bundled beside the app', () {
    final bundled = _touch(
      _join(_join(_join(app.path, 'runtime'), 'python'), 'python.exe'),
    );
    _touch(_join(_join(engines.path, 'python-runtime'), 'python.exe'));

    expect(
      findBundledPythonExecutable(
        appDirectory: app,
        windows: true,
      ),
      bundled,
    );
  });

  test('resolves bare ffmpeg to the model-manager install', () {
    final ffmpeg = _touch(
      _join(_join(_join(engines.path, 'ffmpeg'), 'bin'), 'ffmpeg.exe'),
    );

    expect(
      resolveFfmpegExecutable(
        'ffmpeg',
        appDirectory: app,
        enginesRoot: engines,
        windows: true,
      ),
      ffmpeg,
    );
  });

  test('resolves bare ffmpeg to an app-bundled copy first', () {
    final bundled = _touch(
      _join(_join(_join(app.path, 'runtime'), 'ffmpeg'), 'ffmpeg.exe'),
    );
    _touch(_join(_join(_join(engines.path, 'ffmpeg'), 'bin'), 'ffmpeg.exe'));

    expect(
      resolveFfmpegExecutable(
        'ffmpeg',
        appDirectory: app,
        enginesRoot: engines,
        windows: true,
      ),
      bundled,
    );
  });

  test('an explicit ffmpeg path always wins', () {
    _touch(_join(_join(_join(engines.path, 'ffmpeg'), 'bin'), 'ffmpeg.exe'));

    expect(
      resolveFfmpegExecutable(
        r'C:\tools\ffmpeg.exe',
        appDirectory: app,
        enginesRoot: engines,
        windows: true,
      ),
      r'C:\tools\ffmpeg.exe',
    );
  });

  test('falls back to the PATH command when nothing is installed', () {
    expect(
      resolveFfmpegExecutable(
        'ffmpeg',
        appDirectory: app,
        enginesRoot: engines,
        windows: true,
      ),
      'ffmpeg',
    );
  });

  test('finds a portable Python inside a versioned wrapper folder', () {
    final python = _touch(
      _join(
        _join(
          _join(engines.path, 'python-runtime'),
          'python-3.11.18+20261201',
        ),
        'python.exe',
      ),
    );
    expect(
      findManagedPythonExecutable(enginesRoot: engines, windows: true),
      python,
    );
  });

  test('finds FFmpeg inside the essentials_build wrapper folder', () {
    final ffmpeg = _touch(
      _join(
        _join(
          _join(
            engines.path,
            'ffmpeg',
          ),
          'ffmpeg-9.1-essentials_build',
        ),
        'bin${Platform.pathSeparator}ffmpeg.exe',
      ),
    );
    expect(
      findManagedFfmpegExecutable(enginesRoot: engines, windows: true),
      ffmpeg,
    );
    expect(
      resolveFfmpegExecutable(
        'ffmpeg',
        appDirectory: app,
        enginesRoot: engines,
        windows: true,
      ),
      ffmpeg,
    );
  });

  test('managedModelDirectory only reports folders that exist', () {
    expect(managedModelDirectory('liveportrait', enginesRoot: engines), isNull);

    final weights = Directory(_join(engines.path, 'liveportrait'))
      ..createSync(recursive: true);
    expect(
      managedModelDirectory('liveportrait', enginesRoot: engines),
      weights.path,
    );
  });

  test('managedPythonForCommand only replaces default-style commands', () {
    final python = _touch(
      _join(_join(engines.path, 'python-runtime'), 'python.exe'),
    );

    expect(
      managedPythonForCommand('', enginesRoot: engines, windows: true),
      python,
    );
    expect(
      managedPythonForCommand('python', enginesRoot: engines, windows: true),
      python,
    );
    expect(
      managedPythonForCommand(r'C:\tools\python.exe',
          enginesRoot: engines, windows: true),
      isNull,
    );
    expect(
      managedPythonForCommand('py', enginesRoot: engines, windows: true),
      isNull,
    );
  });

  test('managedFaceTrackerDirectory needs both ONNX files', () {
    expect(managedFaceTrackerDirectory(enginesRoot: engines), isNull);

    final buffalo = _joinAll([
      engines.path,
      'face-tracker',
      'models',
      'buffalo_l',
    ]);
    _touch(_join(buffalo, 'det_10g.onnx'));
    // Only the detector so far: the tracker still needs the landmark model.
    expect(managedFaceTrackerDirectory(enginesRoot: engines), isNull);

    _touch(_join(buffalo, '2d106det.onnx'));
    expect(
      managedFaceTrackerDirectory(enginesRoot: engines),
      _join(engines.path, 'face-tracker'),
    );
  });

  test('managedFaceTrackerDirectory accepts the LivePortrait pack', () {
    final insightface = _joinAll([engines.path, 'liveportrait', 'insightface']);
    final buffalo = _joinAll([insightface, 'models', 'buffalo_l']);
    _touch(_join(buffalo, 'det_10g.onnx'));
    _touch(_join(buffalo, '2d106det.onnx'));

    expect(
      managedFaceTrackerDirectory(enginesRoot: engines),
      insightface,
    );
  });

  test('managedEnginePython finds the engine environment interpreter', () {
    expect(
      managedEnginePython('liveportrait', enginesRoot: engines, windows: true),
      isNull,
    );

    final python = _touch(
      _joinAll([
        engines.path,
        'liveportrait',
        '.venv',
        'Scripts',
        'python.exe',
      ]),
    );
    expect(
      managedEnginePython('liveportrait', enginesRoot: engines, windows: true),
      python,
    );
  });

  test('resolveEnginePython prefers the engine environment', () {
    final python = _touch(
      _joinAll([engines.path, 'seed-vc', '.venv', 'Scripts', 'python.exe']),
    );

    expect(
      resolveEnginePython('python', 'seed-vc',
          enginesRoot: engines, windows: true),
      python,
    );
    expect(
      resolveEnginePython('', 'seed-vc', enginesRoot: engines, windows: true),
      python,
    );
    // With no engine environment the configured command is unchanged, so
    // WorkerManager can still fall back to the shared runtime or PATH.
    expect(
      resolveEnginePython('python', 'meanvc2',
          enginesRoot: engines, windows: true),
      'python',
    );
    expect(
      resolveEnginePython('', 'meanvc2', enginesRoot: engines, windows: true),
      'python',
    );
  });

  test('resolveEnginePython keeps an explicit interpreter', () {
    _touch(
        _joinAll([engines.path, 'seed-vc', '.venv', 'Scripts', 'python.exe']));

    expect(
      resolveEnginePython(r'C:\tools\python.exe', 'seed-vc',
          enginesRoot: engines, windows: true),
      r'C:\tools\python.exe',
    );
    expect(
      resolveEnginePython('py', 'seed-vc', enginesRoot: engines, windows: true),
      'py',
    );
  });

  test('resolveEngineProbePython falls back to the managed runtime', () {
    final managed = _touch(
      _join(_join(engines.path, 'python-runtime'), 'python.exe'),
    );

    expect(
      resolveEngineProbePython('python', 'meanvc2',
          enginesRoot: engines, windows: true),
      managed,
    );
    expect(
      resolveEngineProbePython('', 'meanvc2',
          enginesRoot: engines, windows: true),
      managed,
    );
    expect(
      resolveEngineProbePython(r'C:\tools\python.exe', 'meanvc2',
          enginesRoot: engines, windows: true),
      r'C:\tools\python.exe',
    );
  });

  test('resolveEngineProbePython prefers the engine environment', () {
    final python = _touch(
      _joinAll([engines.path, 'meanvc2', '.venv', 'Scripts', 'python.exe']),
    );
    _touch(_join(_join(engines.path, 'python-runtime'), 'python.exe'));

    expect(
      resolveEngineProbePython('python', 'meanvc2',
          enginesRoot: engines, windows: true),
      python,
    );
  });
}

String _join(String root, String child) {
  if (root.endsWith(Platform.pathSeparator)) return '$root$child';
  return '$root${Platform.pathSeparator}$child';
}

String _joinAll(List<String> parts) => parts.reduce(_join);

String _touch(String path) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync('');
  return file.path;
}
