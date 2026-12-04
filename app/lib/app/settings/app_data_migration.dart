import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Moves the profile written by the placeholder `com.example` identity into
/// the Aerovyx app-support folder.
///
/// Windows derives the settings directory from the executable's CompanyName
/// and ProductName. Changing the product metadata therefore relocates
/// `settings.json` and `license.json`; without this one-time copy an existing
/// user would silently start over and lose their device activation.
Future<void> migrateLegacyAppData() async {
  if (!Platform.isWindows) return;
  try {
    final roaming = Platform.environment['APPDATA']?.trim();
    if (roaming == null || roaming.isEmpty) return;
    final separator = Platform.pathSeparator;
    final legacyDir = Directory(
      '$roaming${separator}com.example${separator}moonlight_studio',
    );
    if (!legacyDir.existsSync()) return;

    final targetDir = await getApplicationSupportDirectory();
    if (targetDir.path.toLowerCase() == legacyDir.path.toLowerCase()) return;
    await targetDir.create(recursive: true);

    for (final name in const ['settings.json', 'license.json']) {
      final source = File('${legacyDir.path}$separator$name');
      if (!source.existsSync()) continue;
      final target = File('${targetDir.path}$separator$name');
      if (target.existsSync()) continue;
      await source.copy(target.path);
    }
  } catch (error) {
    // Migration is best effort. A fresh profile is still usable; only the
    // previous activation would need to be entered again.
    // ignore: avoid_print
    print('[settings] legacy profile migration skipped: $error');
  }
}
