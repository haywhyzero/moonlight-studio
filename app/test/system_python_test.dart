import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/runtime/system_python.dart';

void main() {
  test('standard engines accept Python 3.10 through 3.12', () {
    final requirement = pythonRequirementForStem('motion');

    expect(requirement.minMinor, 10);
    expect(requirement.maxMinor, 12);
    expect(
      requirement.accepts(
        const SystemPython(executable: 'python.exe', major: 3, minor: 12),
      ),
      isTrue,
    );
    expect(
      requirement.accepts(
        const SystemPython(executable: 'python.exe', major: 3, minor: 13),
      ),
      isFalse,
    );
    expect(
      requirement.accepts(
        const SystemPython(executable: 'python.exe', major: 2, minor: 11),
      ),
      isFalse,
    );
  });

  test('legacy lip-sync engines stop at Python 3.11', () {
    for (final stem in const ['wav2lip', 'musetalk']) {
      final requirement = pythonRequirementForStem(stem);
      expect(requirement.maxMinor, 11, reason: stem);
      expect(
        requirement.accepts(
          const SystemPython(executable: 'python.exe', major: 3, minor: 12),
        ),
        isFalse,
        reason: stem,
      );
    }
  });

  group('SystemPythonFinder', () {
    late Directory temp;
    late Directory pathDirectory;
    late Map<String, String> environment;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('moonlight-system-python');
      pathDirectory = Directory(_join(temp.path, 'path'))
        ..createSync(recursive: true);
      environment = {
        'PATH': pathDirectory.path,
        'LOCALAPPDATA': _join(temp.path, 'local'),
        'PROGRAMFILES': _join(temp.path, 'program-files'),
        'PROGRAMFILES(X86)': _join(temp.path, 'program-files-x86'),
        'SystemDrive': _join(temp.path, 'drive'),
      };
    });

    tearDown(() {
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } catch (_) {
        // The OS temp cleaner will get it.
      }
    });

    String addPathPython(String name) =>
        _touch(_join(pathDirectory.path, name));

    test('discovers interpreters and sorts newest first', () async {
      addPathPython('python.exe');
      addPathPython('python3.exe');
      final finder = SystemPythonFinder(
        windows: true,
        environment: environment,
        run: (executable, arguments) async {
          final name = executable.toLowerCase();
          if (name.endsWith('python3.exe')) {
            return _result(3, 10, r'C:\Python310\python.exe');
          }
          if (name.endsWith('python.exe')) {
            return _result(3, 11, r'C:\Python311\python.exe');
          }
          if (executable == 'py' && arguments.first == '-3') {
            return _result(3, 12, r'C:\Python312\python.exe');
          }
          return ProcessResult(0, 1, '', 'not found');
        },
      );

      final found = await finder.discover();

      expect(found.map((python) => python.version), ['3.12', '3.11', '3.10']);
    });

    test('deduplicates the same interpreter found twice', () async {
      addPathPython('python.exe');
      addPathPython('python3.exe');
      final finder = SystemPythonFinder(
        windows: true,
        environment: environment,
        run: (executable, arguments) async {
          if (executable.toLowerCase().endsWith('python.exe') ||
              executable.toLowerCase().endsWith('python3.exe')) {
            return _result(3, 11, r'C:\Python311\python.exe');
          }
          return ProcessResult(0, 1, '', 'not found');
        },
      );

      final found = await finder.discover();

      expect(found, hasLength(1));
      expect(found.single.executable, r'C:\Python311\python.exe');
    });

    test('skips the Microsoft Store WindowsApps alias', () async {
      final store = Directory(
        _joinAll([
          temp.path,
          'AppData',
          'Local',
          'Microsoft',
          'WindowsApps',
        ]),
      )..createSync(recursive: true);
      _touch(_join(store.path, 'python.exe'));
      environment['PATH'] = store.path;
      final finder = SystemPythonFinder(
        windows: true,
        environment: environment,
        run: (executable, arguments) async =>
            ProcessResult(0, 1, '', 'not found'),
      );

      expect(await finder.discover(), isEmpty);
    });

    test('findCompatible picks the newest accepted interpreter', () async {
      addPathPython('python.exe');
      final finder = SystemPythonFinder(
        windows: true,
        environment: environment,
        run: (executable, arguments) async {
          if (executable.toLowerCase().endsWith('python.exe')) {
            return _result(3, 13, r'C:\Python313\python.exe');
          }
          if (executable == 'py' && arguments.first == '-3') {
            return _result(3, 11, r'C:\Python311\python.exe');
          }
          return ProcessResult(0, 1, '', 'not found');
        },
      );

      final standard = await finder.findCompatible(PythonRequirement.standard);
      final legacy = await finder.findCompatible(PythonRequirement.legacy);

      expect(standard?.version, '3.11');
      expect(legacy?.version, '3.11');
    });

    test('findAny reports a Python outside every engine range', () async {
      addPathPython('python.exe');
      final finder = SystemPythonFinder(
        windows: true,
        environment: environment,
        run: (executable, arguments) async =>
            _result(3, 13, r'C:\Python313\python.exe'),
      );

      final python = await finder.findAny();

      expect(python?.version, '3.13');
    });
  });

  group('findSystemPythonExecutableSync', () {
    late Directory temp;

    setUp(() {
      temp =
          Directory.systemTemp.createTempSync('moonlight-system-python-sync');
    });

    tearDown(() {
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } catch (_) {
        // The OS temp cleaner will get it.
      }
    });

    test('finds python.exe on PATH', () {
      final directory = Directory(_join(temp.path, 'Python312'))
        ..createSync(recursive: true);
      File(_join(directory.path, 'python.exe')).writeAsStringSync('');

      final found = findSystemPythonExecutableSync(
        windows: true,
        environment: {'PATH': directory.path},
      );

      expect(found, _join(directory.path, 'python.exe'));
    });

    test('ignores the Microsoft Store alias', () {
      final directory = Directory(
        _joinAll([
          temp.path,
          'AppData',
          'Local',
          'Microsoft',
          'WindowsApps',
        ]),
      )..createSync(recursive: true);
      File(_join(directory.path, 'python.exe')).writeAsStringSync('');

      final found = findSystemPythonExecutableSync(
        windows: true,
        environment: {'PATH': directory.path},
      );

      expect(found, isNull);
    });

    test('finds a versioned install when PATH is empty', () {
      final python = Directory(_joinAll([temp.path, 'Python', 'Python311']))
        ..createSync(recursive: true);
      File(_join(python.path, 'python.exe')).writeAsStringSync('');

      final found = findSystemPythonExecutableSync(
        windows: true,
        environment: {
          'PATH': '',
          'PROGRAMFILES': temp.path,
        },
      );

      expect(found, _join(python.path, 'python.exe'));
    });
  });
}

ProcessResult _result(int major, int minor, String executable) => ProcessResult(
      0,
      0,
      '$major\n$minor\n$executable\n',
      '',
    );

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
