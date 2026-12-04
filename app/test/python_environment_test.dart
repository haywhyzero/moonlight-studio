import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/runtime/python_environment.dart';
import 'package:moonlight_studio/infrastructure/runtime/system_python.dart';

void main() {
  late Directory temp;
  late Directory engines;
  late Directory app;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('moonlight-python-test');
    engines = Directory(_join(temp.path, 'engines'))
      ..createSync(recursive: true);
    app = Directory(_join(temp.path, 'app'))..createSync(recursive: true);
    final requirements = File(
      _joinAll([app.path, 'python', 'requirements', 'motion.txt']),
    );
    requirements.parent.createSync(recursive: true);
    requirements.writeAsStringSync('numpy\n');
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {
      // Windows may keep a handle briefly; the OS temp cleaner will get it.
    }
  });

  String basePython() =>
      _touch(_join(_join(engines.path, 'python-runtime'), 'python.exe'));

  test('creates a per-engine environment and installs its packages', () async {
    basePython();
    final calls = <String>[];
    final phases = <PythonSetupPhase>[];
    final manager = _manager(
      app: app,
      engines: engines,
      onCall: (executable, arguments, onLine) {
        calls.add('$executable ${arguments.join(' ')}');
        if (arguments.length >= 3 &&
            arguments[0] == '-m' &&
            arguments[1] == 'venv') {
          _touch(_joinAll([arguments[2], 'Scripts', 'python.exe']));
        }
        onLine?.call('pip output');
        return 0;
      },
    );

    expect(manager.isReady('meanvc2'), isFalse);

    await manager.setup(
      installDir: 'meanvc2',
      requirementsStem: 'motion',
      onProgress: (progress) => phases.add(progress.phase),
    );

    expect(manager.isReady('meanvc2'), isTrue);
    expect(
      calls.any((call) => call.contains('-m venv')),
      isTrue,
    );
    expect(
      calls.any(
        (call) => call.contains('pip install') && call.contains('motion.txt'),
      ),
      isTrue,
    );
    expect(phases, contains(PythonSetupPhase.creatingEnvironment));
    expect(phases, contains(PythonSetupPhase.installing));
    expect(phases, contains(PythonSetupPhase.done));
    expect(manager.venvDirectory('meanvc2').existsSync(), isTrue);
  });

  test('reports when no compatible Python is available', () async {
    final manager = _manager(
      app: app,
      engines: engines,
      onCall: (_, __, ___) => 0,
    );

    await expectLater(
      manager.setup(installDir: 'meanvc2', requirementsStem: 'motion'),
      throwsA(
        isA<PythonSetupException>().having(
          (error) => error.message,
          'message',
          contains('No compatible Python'),
        ),
      ),
    );
  });

  test('prefers a compatible system Python over the portable runtime',
      () async {
    basePython();
    final calls = <String>[];
    final requested = <PythonRequirement>[];
    final manager = _manager(
      app: app,
      engines: engines,
      systemPythonResolver: (requirement) async {
        requested.add(requirement);
        return r'C:\Python312\python.exe';
      },
      onCall: (executable, arguments, onLine) {
        calls.add('$executable ${arguments.join(' ')}');
        if (arguments.length >= 3 &&
            arguments[0] == '-m' &&
            arguments[1] == 'venv') {
          _touch(_joinAll([arguments[2], 'Scripts', 'python.exe']));
        }
        return 0;
      },
    );

    await manager.setup(installDir: 'meanvc2', requirementsStem: 'motion');

    expect(requested, hasLength(1));
    expect(requested.single.maxMinor, 12);
    expect(calls.first, contains(r'C:\Python312\python.exe -m venv'));
  });

  test('asks for the legacy Python range for Wav2Lip', () async {
    final requirements = File(
      _joinAll([app.path, 'python', 'requirements', 'wav2lip.txt']),
    )..writeAsStringSync('numpy\n');
    expect(requirements.existsSync(), isTrue);
    final requested = <PythonRequirement>[];
    final manager = _manager(
      app: app,
      engines: engines,
      systemPythonResolver: (requirement) async {
        requested.add(requirement);
        return null;
      },
      onCall: (_, __, ___) => 0,
    );

    await expectLater(
      manager.setup(installDir: 'wav2lip', requirementsStem: 'wav2lip'),
      throwsA(isA<PythonSetupException>()),
    );
    expect(requested.single.maxMinor, 11);
  });

  test('reports a missing requirements file instead of running pip', () async {
    basePython();
    var called = false;
    final manager = _manager(
      app: app,
      engines: engines,
      onCall: (_, __, ___) {
        called = true;
        return 0;
      },
    );

    await expectLater(
      manager.setup(installDir: 'meanvc2', requirementsStem: 'does-not-exist'),
      throwsA(
        isA<PythonSetupException>().having(
          (error) => error.message,
          'message',
          contains('requirements/does-not-exist.txt is missing'),
        ),
      ),
    );
    expect(called, isFalse);
  });

  test('surfaces the last pip lines when installation fails', () async {
    basePython();
    final manager = _manager(
      app: app,
      engines: engines,
      onCall: (executable, arguments, onLine) {
        if (arguments.contains('-r')) {
          onLine?.call('ERROR: could not find a version that satisfies numpy');
          return 1;
        }
        if (arguments.length >= 3 &&
            arguments[0] == '-m' &&
            arguments[1] == 'venv') {
          _touch(_joinAll([arguments[2], 'Scripts', 'python.exe']));
        }
        return 0;
      },
    );

    await expectLater(
      manager.setup(installDir: 'meanvc2', requirementsStem: 'motion'),
      throwsA(
        isA<PythonSetupException>()
            .having(
              (error) => error.message,
              'message',
              contains('Installing the Python packages failed'),
            )
            .having(
              (error) => error.message,
              'message',
              contains('could not find a version'),
            ),
      ),
    );
  });

  test('cancellation stops the setup even after a process exits', () async {
    basePython();
    final manager = _manager(
      app: app,
      engines: engines,
      onCall: (executable, arguments, onLine) {
        if (arguments.length >= 3 &&
            arguments[0] == '-m' &&
            arguments[1] == 'venv') {
          _touch(_joinAll([arguments[2], 'Scripts', 'python.exe']));
        }
        return 0;
      },
    );
    final token = PythonCancelToken()..cancel();

    await expectLater(
      manager.setup(
        installDir: 'meanvc2',
        requirementsStem: 'motion',
        cancel: token,
      ),
      throwsA(isA<PythonSetupCancelled>()),
    );
  });

  test('remove deletes only the engine environment', () async {
    basePython();
    final manager = _manager(
      app: app,
      engines: engines,
      onCall: (executable, arguments, onLine) {
        if (arguments.length >= 3 &&
            arguments[0] == '-m' &&
            arguments[1] == 'venv') {
          _touch(_joinAll([arguments[2], 'Scripts', 'python.exe']));
        }
        return 0;
      },
    );
    final modelFile = _touch(_joinAll([engines.path, 'meanvc2', 'model.bin']));

    await manager.setup(installDir: 'meanvc2', requirementsStem: 'motion');
    await manager.remove('meanvc2');

    expect(manager.isReady('meanvc2'), isFalse);
    expect(File(modelFile).existsSync(), isTrue);
  });
}

PythonEnvironmentManager _manager({
  required Directory app,
  required Directory engines,
  required int Function(
    String executable,
    List<String> arguments,
    PythonLineHandler? onLine,
  ) onCall,
  SystemPythonResolver? systemPythonResolver,
}) {
  return PythonEnvironmentManager(
    enginesRoot: engines,
    appDirectory: app,
    systemPythonResolver: systemPythonResolver ?? (_) async => null,
    runner: (executable, arguments, {onLine, isCancelled}) async {
      return onCall(executable, arguments, onLine);
    },
  );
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
