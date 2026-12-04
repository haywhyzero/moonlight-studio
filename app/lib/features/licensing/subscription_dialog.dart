import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import 'license_models.dart';
import 'license_providers.dart';
import 'requirements_service.dart';

/// Shows the activation dialog. Returns true when this device is active.
Future<bool> showSubscriptionDialog(
  BuildContext context, {
  bool dismissible = true,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: dismissible,
    builder: (_) => SubscriptionDialog(dismissible: dismissible),
  );
  return result ?? false;
}

class SubscriptionDialog extends ConsumerStatefulWidget {
  final bool dismissible;

  const SubscriptionDialog({super.key, this.dismissible = true});

  @override
  ConsumerState<SubscriptionDialog> createState() => _SubscriptionDialogState();
}

class _SubscriptionDialogState extends ConsumerState<SubscriptionDialog> {
  final _code = TextEditingController();
  final _focus = FocusNode();
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _code.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _activate() async {
    final value = _code.text.trim();
    if (value.isEmpty) {
      setState(() => _error = 'Enter the code from your checkout receipt.');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final controller = ref.read(licenseControllerProvider.notifier);
    final error = await controller.activate(value);
    if (!mounted) return;
    if (error == null) {
      setState(() => _submitting = false);
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _submitting = false;
      _error = error;
    });
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    _code.text = text;
    setState(() => _error = null);
  }

  Future<void> _openPricing() async {
    final url =
        '${ref.read(licenseControllerProvider.notifier).serverUrl}/pricing';
    await const RequirementsService().runAction(
      RequirementAction.openPage('Open pricing', url),
    );
  }

  Future<void> _refresh() async {
    setState(() => _submitting = true);
    final error = await ref.read(licenseControllerProvider.notifier).refresh();
    if (!mounted) return;
    setState(() {
      _submitting = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(licenseControllerProvider);
    final entitlement = state.entitlement;
    final active = state.isActive && entitlement != null;
    final usage = state.usage;

    return Dialog(
      backgroundColor: MoonlightPalette.surface,
      insetPadding: const EdgeInsets.all(24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.large),
        side: const BorderSide(color: MoonlightPalette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.all(MoonlightSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: MoonlightPalette.accentPrimarySoft,
                      borderRadius:
                          BorderRadius.circular(MoonlightRadius.medium),
                    ),
                    child: const Icon(
                      Icons.key_rounded,
                      color: MoonlightPalette.accentPrimary,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          active
                              ? (entitlement.isSingleUse
                                  ? 'Pass active'
                                  : 'Subscription active')
                              : 'Activate Moonlight Studio',
                          style: const TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.3,
                          ),
                        ),
                        Text(
                          active
                              ? '${entitlement.planName} · ${entitlement.termLabel}'
                              : 'Enter the one-time code from your receipt.',
                          style: const TextStyle(
                            fontSize: 12,
                            color: MoonlightPalette.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (active)
                    const StatusPill(
                      label: 'ACTIVE',
                      color: MoonlightPalette.success,
                    ),
                ],
              ),
              const SizedBox(height: MoonlightSpacing.md),
              if (active) ...[
                _SummaryRow(
                  label: 'Expires',
                  value: formatDate(entitlement.expiresAt),
                ),
                _SummaryRow(
                  label: entitlement.isSingleUse
                      ? 'Studio time'
                      : 'Daily studio time',
                  value: entitlement.isSingleUse
                      ? '${entitlement.dailyHours} '
                          '${entitlement.dailyHours == 1 ? 'hour' : 'hours'} total'
                      : entitlement.maxDevices > 1
                          ? '${entitlement.dailyHours} hours, shared'
                          : '${entitlement.dailyHours} hours',
                ),
                _SummaryRow(
                  label: 'Devices',
                  value: '${entitlement.devicesUsed} of '
                      '${entitlement.maxDevices} in use',
                ),
                if (usage != null) ...[
                  const SizedBox(height: MoonlightSpacing.sm),
                  Row(
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: usage.fraction,
                            minHeight: 6,
                            backgroundColor: MoonlightPalette.surfaceSunken,
                            color: usage.remainingSeconds < 1800
                                ? MoonlightPalette.warning
                                : MoonlightPalette.accentPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        entitlement.isSingleUse
                            ? '${formatRemaining(usage.remainingSeconds)} '
                                'left on this pass'
                            : '${formatRemaining(usage.remainingSeconds)} '
                                'left today',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: MoonlightPalette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ],
                if (state.message != null) ...[
                  const SizedBox(height: MoonlightSpacing.sm),
                  _Notice(
                    message: state.message!,
                    warning: state.offline,
                  ),
                ],
                const SizedBox(height: MoonlightSpacing.lg),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: _submitting ? null : _refresh,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('Refresh'),
                    ),
                    const Spacer(),
                    ElevatedButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      child: const Text('Continue'),
                    ),
                  ],
                ),
              ] else ...[
                TextField(
                  controller: _code,
                  focusNode: _focus,
                  textCapitalization: TextCapitalization.characters,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _submitting ? null : _activate(),
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(
                      RegExp(r'[A-Za-z0-9\- ]'),
                    ),
                    LengthLimitingTextInputFormatter(24),
                  ],
                  style: const TextStyle(
                    fontSize: 18,
                    letterSpacing: 1.6,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w600,
                  ),
                  decoration: InputDecoration(
                    hintText: 'ML-XXXX-XXXX-XXXX',
                    hintStyle: const TextStyle(
                      letterSpacing: 1.6,
                      color: MoonlightPalette.textTertiary,
                    ),
                    suffixIcon: IconButton(
                      tooltip: 'Paste from clipboard',
                      onPressed: _submitting ? null : _paste,
                      icon: const Icon(Icons.content_paste, size: 18),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Hyphens and spaces are ignored. The code binds to this '
                  'device and starts the term on first activation.',
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.4,
                    color: MoonlightPalette.textTertiary,
                  ),
                ),
                if (_error != null || state.message != null) ...[
                  const SizedBox(height: MoonlightSpacing.sm),
                  _Notice(message: _error ?? state.message!, warning: true),
                ],
                const SizedBox(height: MoonlightSpacing.lg),
                Row(
                  children: [
                    TextButton(
                      onPressed: _submitting ? null : _openPricing,
                      child: const Text('View plans'),
                    ),
                    const Spacer(),
                    if (widget.dismissible)
                      TextButton(
                        onPressed: _submitting
                            ? null
                            : () => Navigator.of(context).pop(false),
                        child: const Text('Activate later'),
                      ),
                    const SizedBox(width: 6),
                    ElevatedButton(
                      onPressed: _submitting ? null : _activate,
                      child: _submitting
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Activate'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SummaryRow extends StatelessWidget {
  final String label;
  final String value;

  const _SummaryRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              color: MoonlightPalette.textSecondary,
            ),
          ),
          const Spacer(),
          Text(
            value,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  final String message;
  final bool warning;

  const _Notice({required this.message, this.warning = false});

  @override
  Widget build(BuildContext context) {
    final color =
        warning ? MoonlightPalette.warning : MoonlightPalette.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(MoonlightRadius.small),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        message,
        style: TextStyle(fontSize: 11.5, height: 1.4, color: color),
      ),
    );
  }
}
