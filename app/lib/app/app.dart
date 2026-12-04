import 'package:flutter/material.dart';

import '../app/shell/app_shell.dart';
import '../features/licensing/startup_gate.dart';
import '../splash_screen.dart';
import 'theme/moonlight_theme.dart';

class MoonlightStudioApp extends StatelessWidget {
  /// Skipping the splash keeps widget tests focused on the shell; pass
  /// `false` from a test harness.
  final bool showSplash;

  /// Runs the requirements check and activation prompt before the shell.
  /// Tests pass `false` so they never open a modal dialog.
  final bool showOnboarding;

  /// How long the splash stays on screen before the shell replaces it.
  final Duration splashDuration;

  const MoonlightStudioApp({
    super.key,
    this.showSplash = true,
    this.showOnboarding = true,
    this.splashDuration = const Duration(milliseconds: 4000),
  });

  @override
  Widget build(BuildContext context) {
    final destination = StartupGate(
      enabled: showOnboarding,
      child: const AppShell(),
    );
    return MaterialApp(
      title: 'Moonlight Studio',
      debugShowCheckedModeBanner: false,
      theme: buildMoonlightTheme(),
      home: showSplash
          ? SplashScreen(
              destination: destination,
              duration: splashDuration,
            )
          : destination,
    );
  }
}
