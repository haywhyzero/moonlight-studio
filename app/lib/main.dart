import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/app.dart';
import 'app/settings/app_data_migration.dart';
import 'app/settings/settings_providers.dart';
import 'app/settings/settings_store.dart';
import 'app/shell/tray_service.dart';
import 'core/crash/crash_reporter.dart';
import 'core/logging/session_log.dart';
import 'features/licensing/license_providers.dart';
import 'features/licensing/license_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SessionLog.start();

  final reporter = CrashReporter.instance;
  reporter.install();
  await reporter.runGuarded(() async {
    // Load settings and the activation record before the first frame so the
    // providers start from the persisted values instead of briefly rendering
    // defaults.
    await migrateLegacyAppData();
    final store = await SettingsStore.open();
    final licenseStore = await LicenseStore.open();

    // Windows system tray: close-to-tray when the user opted in.
    if (Platform.isWindows) {
      await TrayService.instance
          .init(minimizeEnabled: store.initial.general.minimizeToTray);
    }

    runApp(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          licenseStoreProvider.overrideWithValue(licenseStore),
        ],
        child: const MoonlightStudioApp(),
      ),
    );
  });
}
