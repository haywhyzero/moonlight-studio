import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/crash/crash_reporter.dart';
import '../../features/models/models_screen.dart';
import '../../features/settings/settings_screen.dart';
import '../../features/studio/studio_screen.dart';
import '../../features/updates/update_providers.dart';
import '../../features/voice/voice_library_screen.dart';
import '../branding.dart';
import '../settings/settings_providers.dart';
import '../theme/moonlight_theme.dart';
import '../widgets/studio_ui.dart';
import 'global_hotkeys.dart';
import 'tray_service.dart';

enum AppSection { studio, voice, models, settings }

final appSectionProvider =
    StateProvider<AppSection>((ref) => AppSection.studio);

/// Desktop shell: a persistent navigation rail plus the active page.
///
/// The rail collapses to icons below 1100 px so the preview keeps its room;
/// each page is responsible for its own dense layout to avoid nested scroll
/// traps.
class AppShell extends ConsumerWidget {
  const AppShell({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final section = ref.watch(appSectionProvider);

    // Keep the Windows tray in sync with the setting as it changes.
    ref.listen<bool>(
      appSettingsProvider.select((settings) => settings.general.minimizeToTray),
      (previous, next) =>
          TrayService.instance.setMinimizeEnabled(next),
    );

    // Update manager: one startup check (if enabled) and a popup notice
    // whenever the controller reports a newer version.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(updateControllerProvider.notifier).autoCheckOnce();
      ref.read(globalHotkeysProvider).register();
      _offerCrashReport(context, ref);
    });
    ref.listen<UpdateState>(updateControllerProvider, (previous, next) {
      final version = next.latest?.version;
      if (next.phase != UpdatePhase.available ||
          version == null ||
          ref.read(appSettingsProvider).update.dismissedVersion == version) {
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 14),
              content: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Moonlight Studio $version is available — you are '
                      'on ${AppVersion.current}.',
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => ref
                        .read(updateControllerProvider.notifier)
                        .downloadAndInstall(),
                    child: const Text('Update'),
                  ),
                  TextButton(
                    onPressed: () => ref
                        .read(updateControllerProvider.notifier)
                        .dismiss(version),
                    child: const Text('Later'),
                  ),
                ],
              ),
            ),
          );
      });
    });

    return Scaffold(
      backgroundColor: MoonlightPalette.background,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 1100;
          return Row(
            children: [
              _Sidebar(compact: compact, section: section),
              const VerticalDivider(width: 1),
              Expanded(
                child: switch (section) {
                  AppSection.studio => const StudioScreen(),
                  AppSection.voice => const VoiceLibraryScreen(),
                  AppSection.models => const ModelsScreen(),
                  AppSection.settings => const SettingsScreen(),
                },
              ),
            ],
          );
        },
      ),
    );
  }
  /// Crash auto-recovery: when a previous run left a crash dump behind,
  /// offer to email it to support or discard it.
  static Future<void> _offerCrashReport(
  BuildContext context,
  WidgetRef ref,
  ) async {
  final reporter = CrashReporter.instance;
  final pending = await reporter.scanForPendingReports();
  if (pending.isEmpty || !context.mounted) return;
  final latest = pending.first;
  final send = await showDialog<bool>(
  context: context,
  builder: (dialogContext) => AlertDialog(
  title: const Text('Moonlight Studio crashed last time'),
  content: const Text(
  'The app recovered, but the last session ended unexpectedly. '
  'Send the crash report to support so it can be fixed?',
  ),
  actions: [
  TextButton(
  onPressed: () => Navigator.of(dialogContext).pop(false),
  child: const Text('Discard'),
  ),
  FilledButton(
  onPressed: () => Navigator.of(dialogContext).pop(true),
  child: const Text('Send report'),
  ),
  ],
  ),
  );
  if (send == true) {
  final ok = await reporter.sendReportByEmail(latest);
  if (context.mounted) {
  ScaffoldMessenger.of(context).showSnackBar(
  SnackBar(
  content: Text(
  ok
  ? 'Crash report handed to your mail client.'
  : 'Could not open the mail client; the report stays in the '
  'app data folder.',
  ),
  duration: const Duration(seconds: 8),
  ),
  );
  }
  } else {
  await reporter.dismissAll();
  }
  }

}

class _Sidebar extends ConsumerWidget {
  final bool compact;
  final AppSection section;

  const _Sidebar({required this.compact, required this.section});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appSettingsProvider);
    final cloud = settings.cloud;

    return Container(
      width: compact ? 68 : 214,
      color: MoonlightPalette.surfaceSunken,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                compact ? 12 : 16,
                18,
                compact ? 12 : 16,
                18,
              ),
              child: Row(
                mainAxisAlignment: compact
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  Image.asset(
                    BrandingAssets.mark,
                    width: 30,
                    height: 30,
                    fit: BoxFit.contain,
                    filterQuality: FilterQuality.high,
                    semanticLabel: 'Moonlight Studio logo',
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Moonlight',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                            ),
                          ),
                          Text(
                            'STUDIO',
                            style: TextStyle(
                              fontSize: 9,
                              letterSpacing: 1.6,
                              color: MoonlightPalette.textTertiary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12),
              child: Column(
                children: [
                  NavItem(
                    icon: Icons.videocam_outlined,
                    label: 'Studio',
                    compact: compact,
                    selected: section == AppSection.studio,
                    onTap: () => ref.read(appSectionProvider.notifier).state =
                        AppSection.studio,
                  ),
                  const SizedBox(height: 4),
                  NavItem(
                    icon: Icons.graphic_eq,
                    label: 'Voice Library',
                    compact: compact,
                    selected: section == AppSection.voice,
                    onTap: () => ref.read(appSectionProvider.notifier).state =
                        AppSection.voice,
                  ),
                  const SizedBox(height: 4),
                  NavItem(
                    icon: Icons.inventory_2_outlined,
                    label: 'Models',
                    compact: compact,
                    selected: section == AppSection.models,
                    onTap: () => ref.read(appSectionProvider.notifier).state =
                        AppSection.models,
                  ),
                  const SizedBox(height: 4),
                  NavItem(
                    icon: Icons.settings_outlined,
                    label: 'Settings',
                    compact: compact,
                    selected: section == AppSection.settings,
                    onTap: () => ref.read(appSectionProvider.notifier).state =
                        AppSection.settings,
                  ),
                ],
              ),
            ),
            const Spacer(),
            Padding(
              padding: EdgeInsets.all(compact ? 12 : 16),
              child: compact
                  ? Tooltip(
                      message: cloud.isConfigured
                          ? 'Cloud configured'
                          : 'Cloud not configured',
                      child: StatusDot(
                        color: cloud.isConfigured
                            ? (cloud.mockMode
                                ? MoonlightPalette.warning
                                : MoonlightPalette.success)
                            : MoonlightPalette.textTertiary,
                        size: 8,
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            StatusDot(
                              color: cloud.isConfigured
                                  ? (cloud.mockMode
                                      ? MoonlightPalette.warning
                                      : MoonlightPalette.success)
                                  : MoonlightPalette.textTertiary,
                              size: 8,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                !cloud.isConfigured
                                    ? 'Cloud not configured'
                                    : cloud.mockMode
                                        ? 'Cloud mock mode'
                                        : 'Cloud configured',
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: MoonlightPalette.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          AppVersion.label,
                          style: TextStyle(
                            fontSize: 10,
                            color: MoonlightPalette.textTertiary,
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
