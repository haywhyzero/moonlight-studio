import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/theme/moonlight_theme.dart';
import 'requirements_service.dart';

/// Shows the one-time prerequisite check. Returns true when the user continues
/// after the check, false when they choose to skip it for this run.
Future<bool> showRequirementsDialog(
  BuildContext context, {
  bool dismissible = false,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: dismissible,
    builder: (_) => RequirementsDialog(dismissible: dismissible),
  );
  return result ?? false;
}

class RequirementsDialog extends StatefulWidget {
  final bool dismissible;

  const RequirementsDialog({super.key, this.dismissible = false});

  @override
  State<RequirementsDialog> createState() => _RequirementsDialogState();
}

class _RequirementsDialogState extends State<RequirementsDialog> {
  static const _service = RequirementsService();

  List<RequirementItem>? _items;
  Timer? _poll;
  final Set<String> _installing = {};
  String? _message;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _check();
    _poll = Timer.periodic(const Duration(seconds: 8), (_) {
      if (!_checking) _check();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final items = await _service.checkAll();
      if (!mounted) return;
      setState(() {
        _items = items;
        _checking = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _message = 'The requirement check failed: $error';
      });
    }
  }

  Future<void> _install(RequirementItem item, RequirementAction action) async {
    final vbCable = action.type == RequirementActionType.installVbCable;
    setState(() {
      _installing.add(item.id);
      _message = vbCable
          ? 'Downloading VB-CABLE, then opening its installer. Approve the UAC '
              'prompt, finish setup, and reboot Windows. Press Re-check after '
              'the reboot.'
          : 'Installer opened in a separate window. Finish it there, then press '
              'Re-check.';
    });
    final started = await _service.runAction(action);
    if (!mounted) return;
    if (!started) {
      setState(() {
        _installing.remove(item.id);
        _message = vbCable
            ? 'Could not start the VB-CABLE download. Open the vendor page '
                'instead.'
            : 'Could not start the installer. Open the download page instead.';
      });
      return;
    }
    // VB-CABLE downloads, prompts for UAC, and needs a reboot, so it should
    // not look "installed" six seconds later. Re-enable the button after the
    // download window closes; the periodic check still updates the status.
    if (vbCable) {
      Future<void>.delayed(const Duration(seconds: 30), () {
        if (mounted) setState(() => _installing.remove(item.id));
      });
      return;
    }
    Future<void>.delayed(const Duration(seconds: 6), () {
      if (mounted) {
        setState(() => _installing.remove(item.id));
        _check();
      }
    });
  }

  static const _hardwareIds = {'os', 'cpu', 'ram', 'disk'};

  bool get _requiredMissing =>
      _items?.any((item) => item.required && !item.isReady) ?? true;

  bool get _hardwareBelowMinimum =>
      _items?.any(
        (item) =>
            _hardwareIds.contains(item.id) && item.required && !item.isReady,
      ) ??
      false;

  String get _summaryMessage {
    if (_hardwareBelowMinimum) {
      return 'This PC is below the minimum for some local engines. Cloud '
          '(JoyAI) still works with a stable internet connection.';
    }
    return 'FFmpeg is required for camera and microphone capture. You can '
        'continue, but Start Studio will explain what is missing.';
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return Dialog(
      backgroundColor: MoonlightPalette.surface,
      insetPadding: const EdgeInsets.all(24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.large),
        side: const BorderSide(color: MoonlightPalette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 720),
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
                      Icons.checklist_rounded,
                      color: MoonlightPalette.accentPrimary,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'One-time setup',
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.3,
                          ),
                        ),
                        Text(
                          'Install the pieces Moonlight Studio does not bundle.',
                          style: TextStyle(
                            fontSize: 12,
                            color: MoonlightPalette.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: MoonlightSpacing.md),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text(
                        'The setup includes the app, its Python worker scripts, '
                        'and the Moonlight Studio Camera. Large model weights, '
                        'FFmpeg, the portable Python runtime, and VB-CABLE are '
                        'installed on demand: use the buttons here for system '
                        'tools, and the Models tab for engines and their Python '
                        'environments. Optional items only limit the matching '
                        'engines. This screen also checks your Windows version, '
                        'processor, memory, disk, and GPU.',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: MoonlightPalette.textSecondary,
                        ),
                      ),
                      const SizedBox(height: MoonlightSpacing.md),
                      if (items == null)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 28),
                          child: Center(
                            child: SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        )
                      else ...[
                        for (final item in items) ...[
                          _RequirementRow(
                            item: item,
                            installing: _installing.contains(item.id),
                            onAction: (action) => _install(item, action),
                          ),
                          const SizedBox(height: 10),
                        ],
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: () => _service.runAction(
                              const RequirementAction.openPage(
                                'Open',
                                RequirementsService.requirementsPage,
                              ),
                            ),
                            icon: const Icon(Icons.open_in_new, size: 14),
                            label: const Text('View full system requirements'),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              minimumSize: Size.zero,
                              textStyle: const TextStyle(fontSize: 11.5),
                            ),
                          ),
                        ),
                      ],
                      if (_message != null) ...[
                        const SizedBox(height: MoonlightSpacing.xs),
                        _InlineMessage(message: _message!),
                      ],
                      if (items != null) ...[
                        const SizedBox(height: MoonlightSpacing.xs),
                        if (_requiredMissing || _hardwareBelowMinimum)
                          _InlineMessage(
                            message: _summaryMessage,
                            warning: true,
                          )
                        else
                          const _InlineMessage(
                            message: 'Your PC meets the minimum requirements. '
                                'Optional engines can be installed later.',
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: MoonlightSpacing.md),
              Row(
                children: [
                  if (widget.dismissible)
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Skip for now'),
                    )
                  else
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Install later'),
                    ),
                  const Spacer(),
                  OutlinedButton.icon(
                    onPressed: _checking ? null : _check,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: Text(_checking ? 'Checking…' : 'Re-check'),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    onPressed: _checking || items == null
                        ? null
                        : () => Navigator.of(context).pop(true),
                    child: const Text('Continue'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Installers open in a separate PowerShell window. Windows may '
                'ask for administrator approval.',
                style: TextStyle(
                  fontSize: 11,
                  color: MoonlightPalette.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RequirementRow extends StatelessWidget {
  final RequirementItem item;
  final bool installing;
  final ValueChanged<RequirementAction> onAction;

  const _RequirementRow({
    required this.item,
    required this.installing,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final color = switch (item.status) {
      RequirementStatus.ready => MoonlightPalette.success,
      RequirementStatus.missing => MoonlightPalette.warning,
      RequirementStatus.failed => MoonlightPalette.danger,
      RequirementStatus.checking => MoonlightPalette.textTertiary,
    };
    final icon = switch (item.status) {
      RequirementStatus.ready => Icons.check_circle_outline,
      RequirementStatus.missing => Icons.radio_button_unchecked,
      RequirementStatus.failed => Icons.error_outline,
      RequirementStatus.checking => Icons.hourglass_empty,
    };
    final action = item.action;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: MoonlightPalette.surfaceSunken,
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        border: Border.all(
          color: item.isReady
              ? MoonlightPalette.border
              : MoonlightPalette.borderStrong,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 18, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        item.title,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      item.required ? 'REQUIRED' : 'OPTIONAL',
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.7,
                        color: item.required
                            ? MoonlightPalette.textSecondary
                            : MoonlightPalette.textTertiary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  item.description,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: MoonlightPalette.textSecondary,
                  ),
                ),
                if (item.detail.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    item.detail,
                    style: const TextStyle(
                      fontSize: 11,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ],
                if (!item.isReady && action != null) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      OutlinedButton(
                        onPressed: installing ? null : () => onAction(action),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          minimumSize: Size.zero,
                          textStyle: const TextStyle(fontSize: 11.5),
                        ),
                        child: Text(installing ? 'Waiting…' : action.label),
                      ),
                      if (item.alternateAction case final alternate?) ...[
                        const SizedBox(width: 6),
                        TextButton(
                          onPressed:
                              installing ? null : () => onAction(alternate),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            minimumSize: Size.zero,
                            textStyle: const TextStyle(fontSize: 11.5),
                          ),
                          child: Text(alternate.label),
                        ),
                      ],
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InlineMessage extends StatelessWidget {
  final String message;
  final bool warning;

  const _InlineMessage({required this.message, this.warning = false});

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
