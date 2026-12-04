import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/branding.dart';
import '../../app/theme/moonlight_theme.dart';
import 'license_providers.dart';
import 'requirements_dialog.dart';
import 'subscription_dialog.dart';

/// Runs the first-run requirements check and activation prompt before the
/// shell is shown.
///
/// The app remains usable without a subscription (settings, requirements, voice
/// library), but Start Studio is blocked until an entitlement is active. This
/// keeps recovery and activation possible when the service is unreachable.
class StartupGate extends ConsumerStatefulWidget {
  final Widget child;
  final bool enabled;

  const StartupGate({
    super.key,
    required this.child,
    this.enabled = true,
  });

  @override
  ConsumerState<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends ConsumerState<StartupGate> {
  late bool _complete;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _complete = !widget.enabled;
    if (widget.enabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _run());
    }
  }

  Future<void> _run() async {
    if (!mounted || _running) return;
    _running = true;
    final controller = ref.read(licenseControllerProvider.notifier);
    try {
      if (!controller.onboardingComplete) {
        final completed = await showRequirementsDialog(context);
        if (!mounted) return;
        if (completed) {
          await controller.markOnboardingComplete();
        }
      }
      if (!mounted) return;
      if (!ref.read(licenseControllerProvider).isActive) {
        await showSubscriptionDialog(context, dismissible: true);
      }
    } finally {
      _running = false;
      if (mounted) setState(() => _complete = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_complete) return widget.child;
    return Scaffold(
      backgroundColor: MoonlightPalette.background,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset(BrandingAssets.mark, width: 64, height: 64),
            const SizedBox(height: MoonlightSpacing.md),
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: MoonlightSpacing.sm),
            const Text(
              'Checking your setup…',
              style: TextStyle(
                fontSize: 12,
                color: MoonlightPalette.textTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
