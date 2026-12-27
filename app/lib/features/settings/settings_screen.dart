import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/branding.dart';
import '../../app/settings/app_settings.dart';
import '../../app/settings/settings_providers.dart';
import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import '../../domain/models/joyai_config.dart';
import '../../domain/models/joyai_state.dart';
import '../../infrastructure/joyai/joyai_health_probe.dart';
import '../licensing/license_models.dart';
import '../licensing/license_providers.dart';
import '../licensing/requirements_dialog.dart';
import '../licensing/requirements_service.dart';
import '../licensing/subscription_dialog.dart';
import '../models/model_providers.dart';
import '../studio/studio_providers.dart';
import '../updates/update_providers.dart';
import '../voice/voice_effect_labels.dart';
import '../voice/voice_studio_dialog.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  int _index = 0;

  static const _sections = [
    ('General', Icons.tune),
    ('Video', Icons.videocam_outlined),
    ('Audio', Icons.mic_none),
    ('Account', Icons.key_outlined),
    ('Cloud', Icons.cloud_outlined),
    ('Updates', Icons.system_update_alt),
    ('About', Icons.info_outline),
  ];

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 860;
        final content = SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            compact ? 16 : 24,
            16,
            compact ? 16 : 24,
            24,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Settings',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: 2),
              const Text(
                'Changes are saved immediately to a local JSON file.',
                style: TextStyle(
                  fontSize: 12,
                  color: MoonlightPalette.textTertiary,
                ),
              ),
              const SizedBox(height: MoonlightSpacing.md),
              if (compact) ...[
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < _sections.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _SectionTab(
                            label: _sections[i].$1,
                            icon: _sections[i].$2,
                            selected: _index == i,
                            onTap: () => setState(() => _index = i),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: MoonlightSpacing.md),
              ],
              _body(_index),
            ],
          ),
        );

        if (compact) return content;

        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 190,
              margin: const EdgeInsets.fromLTRB(16, 16, 0, 16),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: MoonlightPalette.surfaceSunken,
                borderRadius: BorderRadius.circular(MoonlightRadius.large),
                border: Border.all(color: MoonlightPalette.border),
              ),
              child: Column(
                children: [
                  for (var i = 0; i < _sections.length; i++)
                    NavItem(
                      icon: _sections[i].$2,
                      label: _sections[i].$1,
                      selected: _index == i,
                      onTap: () => setState(() => _index = i),
                    ),
                ],
              ),
            ),
            Expanded(child: content),
          ],
        );
      },
    );
  }

  Widget _body(int index) => switch (index) {
        0 => const _GeneralSettings(),
        1 => const _VideoSettings(),
        2 => const _AudioSettings(),
        3 => const _AccountSettingsPanel(),
        4 => const _CloudSettingsPanel(),
  5 => const _UpdatesSettings(),
        _ => const _AboutSettings(),
      };
}

class _SectionTab extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _SectionTab({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? MoonlightPalette.surfaceRaised
          : MoonlightPalette.surfaceSunken,
      borderRadius: BorderRadius.circular(MoonlightRadius.medium),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(MoonlightRadius.medium),
            border: Border.all(
              color: selected
                  ? MoonlightPalette.borderStrong
                  : MoonlightPalette.border,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 15,
                color: selected
                    ? MoonlightPalette.accentPrimary
                    : MoonlightPalette.textSecondary,
              ),
              const SizedBox(width: 7),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? MoonlightPalette.textPrimary
                      : MoonlightPalette.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GeneralSettings extends ConsumerWidget {
  const _GeneralSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final general = ref.watch(appSettingsProvider).general;

    void update(GeneralSettings Function(GeneralSettings) change) {
      ref.read(appSettingsProvider.notifier).update(
            (s) => s.copyWith(general: change(s.general)),
          );
    }

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader('General'),
          const SizedBox(height: MoonlightSpacing.sm),
          SettingSwitchRow(
            title: 'Restore last devices',
            subtitle:
                'Preselect the camera and microphone used in the previous '
                'session.',
            value: general.restoreLastSession,
            onChanged: (value) =>
                update((g) => g.copyWith(restoreLastSession: value)),
          ),
          const Divider(height: 24),
          SettingSwitchRow(
            title: 'Confirm before cloud streaming',
            subtitle:
                'Ask every time before camera frames are sent to a remote '
                'JoyAI server. Recommended.',
            value: general.confirmCloudStart,
            onChanged: (value) =>
                update((g) => g.copyWith(confirmCloudStart: value)),
          ),
          const Divider(height: 24),
          SettingSwitchRow(
            title: 'Show performance statistics',
            subtitle: 'FPS, capture rate, latency, drops, CPU and RAM below '
                'the preview.',
            value: general.showPerformanceStats,
            onChanged: (value) =>
                update((g) => g.copyWith(showPerformanceStats: value)),
          ),
          SettingSwitchRow(
            title: 'Minimize to system tray',
            subtitle: 'Closing the window hides it to the tray instead of '
                'quitting, keeping the virtual camera and microphone alive. '
                'Right-click the tray icon to exit.',
            value: general.minimizeToTray,
            onChanged: (value) =>
                update((g) => g.copyWith(minimizeToTray: value)),
          ),
          const Divider(height: 24),
          const Divider(height: 24),
          SettingSwitchRow(
            title: 'Reduce motion',
            subtitle:
                'Replaces the animated startup progress bar with a static '
                'indicator.',
            value: general.reduceMotion,
            onChanged: (value) =>
                update((g) => g.copyWith(reduceMotion: value)),
          ),
        ],
      ),
    );
  }
}

class _VideoSettings extends ConsumerWidget {
  const _VideoSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appSettingsProvider);
    final video = settings.video;
    final registry = ref.watch(engineRegistryProvider);
    final cameras = ref.watch(cameraDevicesProvider);

    void update(VideoSettings Function(VideoSettings) change) {
      ref.read(appSettingsProvider.notifier).update(
            (s) => s.copyWith(video: change(s.video)),
          );
    }

    final engines = registry.avatarEngines
        .where((engine) =>
            engine.id == 'mock_avatar' || !engine.id.startsWith('mock_'))
        .toList();

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'Video',
            subtitle: 'Applies the next time you start the Studio.',
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          const FieldLabel('Camera'),
          cameras.when(
            data: (devices) => StudioDropdown<String>(
              value: video.cameraId,
              items: {for (final d in devices) d.id: d.label},
              hint: devices.isEmpty ? 'No cameras found' : 'First available',
              onChanged: (id) {
                if (id == null) return;
                update((v) => v.copyWith(cameraId: id));
              },
            ),
            loading: () => const LinearProgressIndicator(minHeight: 2),
            error: (error, _) => Text(
              'Camera enumeration failed: $error',
              style: const TextStyle(
                fontSize: 11,
                color: MoonlightPalette.danger,
              ),
            ),
          ),
          const SizedBox(height: MoonlightSpacing.md),
          const FieldLabel('Transformation engine'),
          StudioDropdown<String>(
            value: video.avatarEngineId ?? 'mock_avatar',
            items: {for (final engine in engines) engine.id: engine.name},
            onChanged: (id) {
              if (id == null) return;
              update((v) => v.copyWith(avatarEngineId: id));
            },
          ),
          const SizedBox(height: MoonlightSpacing.md),
          const FieldLabel('Reference image'),
          Row(
            children: [
              Expanded(
                child: Text(
                  video.referenceImagePath ?? 'No reference image selected.',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: MoonlightPalette.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: () async {
                  final result = await FilePicker.platform.pickFiles(
                    type: FileType.custom,
                    allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
                  );
                  final path = result?.files.single.path;
                  if (path == null) return;
                  update((v) => v.copyWith(referenceImagePath: path));
                },
                child: const Text('Choose'),
              ),
              if (video.referenceImagePath != null) ...[
                const SizedBox(width: 6),
                TextButton(
                  onPressed: () => update(
                    (v) => v.copyWith(clearReferenceImage: true),
                  ),
                  style: TextButton.styleFrom(
                    foregroundColor: MoonlightPalette.danger,
                  ),
                  child: const Text('Remove'),
                ),
              ],
            ],
          ),
          const SizedBox(height: MoonlightSpacing.md),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Capture resolution'),
                    StudioDropdown<String>(
                      value: '${video.targetWidth}x${video.targetHeight}',
                      items: const {
                        '640x360': '640 × 360',
                        '840x480': '840 × 480 (JoyAI)',
                        '960x540': '960 × 540',
                        '1280x720': '1280 × 720',
                        '1920x1080': '1920 × 1080',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        final parts = value.split('x');
                        update((v) => v.copyWith(
                              targetWidth: int.parse(parts[0]),
                              targetHeight: int.parse(parts[1]),
                            ));
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Capture frame rate'),
                    StudioDropdown<int>(
                      value: video.targetFps,
                      items: const {
                        15: '15 fps',
                        24: '24 fps',
                        30: '30 fps',
                        60: '60 fps',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        update((v) => v.copyWith(targetFps: value));
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          const HintText(
            'The camera is opened in the closest mode it advertises and scaled '
            'to this size. Higher resolution costs CPU before inference.',
          ),
          if (ref.watch(licenseEnforcementEnabledProvider))
            if (ref.watch(licenseControllerProvider).entitlement
                case final ent?)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Your ${ent.planName} plan captures at up to '
                  '${ent.maxWidth} × ${ent.maxHeight} · ${ent.maxFps} fps. '
                  'A higher setting here is saved, but the studio starts at '
                  'the plan cap.',
                  style: const TextStyle(
                    fontSize: 11,
                    color: MoonlightPalette.textSecondary,
                    height: 1.4,
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _AudioSettings extends ConsumerWidget {
  const _AudioSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appSettingsProvider);
    final audio = settings.audio;
    final microphones = ref.watch(audioDevicesProvider);
    final registry = ref.watch(engineRegistryProvider);
    final providers = registry.virtualMicrophones;

    void update(AudioSettings Function(AudioSettings) change) {
      ref.read(appSettingsProvider.notifier).update(
            (s) => s.copyWith(audio: change(s.audio)),
          );
    }

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'Audio',
            subtitle: 'The virtual microphone is the microphone other apps '
                'will select.',
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          const FieldLabel('Microphone'),
          microphones.when(
            data: (devices) => StudioDropdown<String>(
              value: audio.microphoneId,
              items: {for (final d in devices) d.id: d.label},
              hint:
                  devices.isEmpty ? 'No microphones found' : 'First available',
              onChanged: (id) {
                if (id == null) return;
                update((a) => a.copyWith(microphoneId: id));
              },
            ),
            loading: () => const LinearProgressIndicator(minHeight: 2),
            error: (error, _) => Text(
              'Microphone enumeration failed: $error',
              style: const TextStyle(
                fontSize: 11,
                color: MoonlightPalette.danger,
              ),
            ),
          ),
          const SizedBox(height: MoonlightSpacing.md),
          const FieldLabel('Virtual microphone output'),
          StudioDropdown<String>(
            value:
                providers.any((p) => p.id == audio.virtualMicrophoneProviderId)
                    ? audio.virtualMicrophoneProviderId
                    : null,
            items: {for (final p in providers) p.id: p.id},
            onChanged: (id) {
              if (id == null) return;
              update((a) => a.copyWith(virtualMicrophoneProviderId: id));
            },
          ),
          const HintText(
            'A missing virtual audio cable degrades audio only; video keeps '
            'running.',
          ),
          const Divider(height: 28),
          const SectionHeader(
            'Voice',
            subtitle:
                'Choose Original, Seed-VC, MeanVC2 or DSP effects in Voice '
                'Studio.',
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          Row(
            children: [
              Expanded(
                child: Text(
                  switch (settings.voice.mode) {
                    VoiceMode.original => 'Original voice (passthrough)',
                    VoiceMode.seedVc => 'Seed-VC AI voice conversion',
                    VoiceMode.meanVc2 => 'MeanVC2 zero-shot conversion (CPU)',
                    VoiceMode.beatrice => 'Beatrice 2 conversion (local VST3)',
                    VoiceMode.effects =>
                      'DSP effect (${voiceEffectLabel(settings.voice.effect)})',
                  },
                  style: const TextStyle(
                    fontSize: 13,
                    color: MoonlightPalette.textSecondary,
                  ),
                ),
              ),
              OutlinedButton.icon(
                onPressed: () => showVoiceStudioDialog(context),
                icon: const Icon(Icons.graphic_eq, size: 16),
                label: const Text('Open Voice Studio'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AccountSettingsPanel extends ConsumerStatefulWidget {
  const _AccountSettingsPanel();

  @override
  ConsumerState<_AccountSettingsPanel> createState() =>
      _AccountSettingsPanelState();
}

class _AccountSettingsPanelState extends ConsumerState<_AccountSettingsPanel> {
  late final TextEditingController _serverUrl;
  bool _refreshing = false;
  bool _removing = false;
  bool _checkingRequirements = false;
  List<RequirementItem>? _requirements;

  @override
  void initState() {
    super.initState();
    _serverUrl = TextEditingController(
      text: ref.read(appSettingsProvider).account.serverUrl,
    );
  }

  @override
  void dispose() {
    _serverUrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final license = ref.watch(licenseControllerProvider);
    final entitlement = license.entitlement;
    final usage = license.usage;
    final account = ref.watch(appSettingsProvider).account;
    final store = ref.watch(licenseStoreProvider);
    final controller = ref.read(licenseControllerProvider.notifier);
    final (statusLabel, statusColor) = _status(license.phase);

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            'Account',
            subtitle: 'A code activates this device. Plans differ in how many '
                'devices they allow and how studio time is shared.',
            trailing: StatusPill(label: statusLabel, color: statusColor),
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          if (entitlement == null) ...[
            const Text(
              'This device is not activated. Enter the code from your checkout '
              'receipt to unlock Studio sessions.',
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: MoonlightPalette.textSecondary,
              ),
            ),
            const SizedBox(height: MoonlightSpacing.sm),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ElevatedButton.icon(
                  onPressed: _openActivation,
                  icon: const Icon(Icons.key_rounded, size: 16),
                  label: const Text('Enter activation code'),
                ),
                OutlinedButton.icon(
                  onPressed: _openPricing,
                  icon: const Icon(Icons.shopping_bag_outlined, size: 16),
                  label: const Text('View plans'),
                ),
                if (store.initial.hasToken)
                  OutlinedButton.icon(
                    onPressed: _refreshing ? null : _refresh,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: Text(_refreshing ? 'Checking…' : 'Check again'),
                  ),
              ],
            ),
          ] else ...[
            KeyValueRow(
              'Plan',
              '${entitlement.planName} · ${entitlement.termLabel}',
            ),
            KeyValueRow('Expires', formatDateTime(entitlement.expiresAt)),
            KeyValueRow(
              'Devices',
              '${entitlement.devicesUsed} of ${entitlement.maxDevices} in use',
            ),
            KeyValueRow(
              entitlement.isSingleUse ? 'Studio time' : 'Daily studio time',
              entitlement.isSingleUse
                  ? '${entitlement.dailyHours} '
                      '${entitlement.dailyHours == 1 ? 'hour' : 'hours'} total'
                  : '${entitlement.dailyHours} hours, shared by every device on '
                      'this code',
            ),
            const SizedBox(height: MoonlightSpacing.sm),
            if (usage == null)
              HintText(
                entitlement.isSingleUse
                    ? 'Usage has not loaded yet. Press Refresh to fetch it.'
                    : 'Daily usage has not loaded yet. Press Refresh to fetch it.',
              )
            else ...[
              Row(
                children: [
                  Text(
                    '${formatRemaining(usage.usedSeconds)} used of '
                    '${entitlement.dailyHours}h',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: MoonlightPalette.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    usage.exhausted
                        ? 'Limit reached'
                        : entitlement.isSingleUse
                            ? '${formatRemaining(usage.remainingSeconds)} '
                                'left on this pass'
                            : '${formatRemaining(usage.remainingSeconds)} '
                                'left today',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: usage.exhausted
                          ? MoonlightPalette.danger
                          : usage.remainingSeconds < 1800
                              ? MoonlightPalette.warning
                              : MoonlightPalette.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: usage.fraction,
                  minHeight: 6,
                  backgroundColor: MoonlightPalette.surfaceSunken,
                  color: usage.exhausted
                      ? MoonlightPalette.danger
                      : usage.remainingSeconds < 1800
                          ? MoonlightPalette.warning
                          : MoonlightPalette.accentPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                entitlement.isSingleUse
                    ? 'This pass includes ${entitlement.dailyHours} '
                        '${entitlement.dailyHours == 1 ? 'hour' : 'hours'} in '
                        'total. The hours do not reset; when they are used up '
                        'the pass is exhausted.'
                    : 'The counter resets at 00:00 UTC. Each device reports '
                        'into the same pool, so a second machine cannot double '
                        'the allowance.',
                style: const TextStyle(
                  fontSize: 11,
                  height: 1.4,
                  color: MoonlightPalette.textTertiary,
                ),
              ),
            ],
            if (license.message != null) ...[
              const SizedBox(height: MoonlightSpacing.sm),
              InlineNotice(
                message: license.message!,
                color: license.offline
                    ? MoonlightPalette.warning
                    : MoonlightPalette.textSecondary,
                icon: license.offline
                    ? Icons.cloud_off_outlined
                    : Icons.info_outline,
              ),
            ],
            if (license.lastSyncedAt != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Last verified ${formatDateTime(license.lastSyncedAt!)}'
                  '${license.offline ? ' · offline, using the cached entitlement' : ''}',
                  style: const TextStyle(
                    fontSize: 11,
                    color: MoonlightPalette.textTertiary,
                  ),
                ),
              ),
            const SizedBox(height: MoonlightSpacing.md),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: _refreshing ? null : _refresh,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: Text(_refreshing ? 'Refreshing…' : 'Refresh'),
                ),
                OutlinedButton.icon(
                  onPressed: _openActivation,
                  icon: const Icon(Icons.key_rounded, size: 16),
                  label: const Text('Change code'),
                ),
                TextButton.icon(
                  onPressed: _removing ? null : _removeDevice,
                  style: TextButton.styleFrom(
                    foregroundColor: MoonlightPalette.danger,
                  ),
                  icon: const Icon(Icons.link_off, size: 16),
                  label: Text(
                    _removing ? 'Removing…' : 'Remove this device',
                  ),
                ),
              ],
            ),
          ],
          const Divider(height: 28),
          const SectionHeader(
            'Setup requirements',
            subtitle: 'FFmpeg, the portable Python runtime, and VB-CABLE are '
                'installed on demand. Engine models and their Python '
                'environments are managed in Models.',
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _openRequirements,
                icon: const Icon(Icons.checklist_rounded, size: 16),
                label: const Text('Install missing pieces'),
              ),
              OutlinedButton.icon(
                onPressed: _checkingRequirements ? null : _checkRequirements,
                icon: const Icon(Icons.refresh, size: 16),
                label: Text(
                  _checkingRequirements ? 'Checking…' : 'Re-check',
                ),
              ),
            ],
          ),
          if (_requirements != null) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            for (final item in _requirements!)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      switch (item.status) {
                        RequirementStatus.ready => Icons.check_circle_outline,
                        RequirementStatus.missing =>
                          Icons.radio_button_unchecked,
                        RequirementStatus.failed => Icons.error_outline,
                        RequirementStatus.checking => Icons.hourglass_empty,
                      },
                      size: 15,
                      color: switch (item.status) {
                        RequirementStatus.ready => MoonlightPalette.success,
                        RequirementStatus.missing => MoonlightPalette.warning,
                        RequirementStatus.failed => MoonlightPalette.danger,
                        RequirementStatus.checking =>
                          MoonlightPalette.textTertiary,
                      },
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: '${item.title} · ',
                              style: const TextStyle(
                                color: MoonlightPalette.textPrimary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            TextSpan(
                              text: item.isReady
                                  ? 'Ready'
                                  : item.required
                                      ? 'Required'
                                      : 'Optional, not found',
                            ),
                            if (item.detail.isNotEmpty)
                              TextSpan(text: ' — ${item.detail}'),
                          ],
                        ),
                        style: const TextStyle(
                          fontSize: 11,
                          height: 1.4,
                          color: MoonlightPalette.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
          const Divider(height: 28),
          const SectionHeader('Advanced'),
          const SizedBox(height: MoonlightSpacing.sm),
          KeyValueRow('Activation origin', account.resolvedServerUrl),
          if (!kProductBuild) ...[
            const FieldLabel(
              'Debug activation server override',
              hint: 'Leave empty for the built-in default',
            ),
            TextField(
              controller: _serverUrl,
              decoration: const InputDecoration(
                hintText: kDefaultLicenseServerUrl,
              ),
            ),
            const HintText(
              'Debug builds only. Release builds always use the built-in '
              'origin and ignore this value.',
            ),
            const SizedBox(height: MoonlightSpacing.sm),
            Row(
              children: [
                OutlinedButton(
                  onPressed: _saveServerUrl,
                  child: const Text('Save server'),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: _resetServerUrl,
                  child: const Text('Reset to default'),
                ),
              ],
            ),
            const Divider(height: 24),
          ],
          KeyValueRow('Device id', controller.deviceId),
          KeyValueRow(
            'Activation file',
            store.path ?? 'In-memory only (persistence unavailable)',
          ),
          KeyValueRow(
            'Check on start',
            account.enforceLicense
                ? 'Start Studio requires an active license'
                : 'License enforcement is disabled in settings',
          ),
        ],
      ),
    );
  }

  (String, Color) _status(LicensePhase phase) => switch (phase) {
        LicensePhase.loading => ('CHECKING', MoonlightPalette.textTertiary),
        LicensePhase.unlicensed => (
            'NOT ACTIVATED',
            MoonlightPalette.textTertiary
          ),
        LicensePhase.active => ('ACTIVE', MoonlightPalette.success),
        LicensePhase.expired => ('EXPIRED', MoonlightPalette.warning),
        LicensePhase.revoked => ('REVOKED', MoonlightPalette.danger),
        LicensePhase.error => ('CHECK FAILED', MoonlightPalette.danger),
      };

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _openActivation() async {
    await showSubscriptionDialog(context);
  }

  Future<void> _openPricing() async {
    final url =
        '${ref.read(licenseControllerProvider.notifier).serverUrl}/pricing';
    final opened = await const RequirementsService().runAction(
      RequirementAction.openPage('Open pricing', url),
    );
    if (!opened) _snack('Could not open the pricing page at $url');
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    final error = await ref.read(licenseControllerProvider.notifier).refresh();
    if (!mounted) return;
    setState(() => _refreshing = false);
    _snack(error ?? 'License refreshed.');
  }

  Future<void> _removeDevice() async {
    final isPass =
        ref.read(licenseControllerProvider).entitlement?.isSingleUse ?? false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: MoonlightPalette.surface,
        title: const Text('Remove this device?'),
        content: Text(
          isPass
              ? 'This pass is limited to one computer. Removing it frees that '
                  'slot so the pass can be activated on another computer; '
                  'your remaining hours are kept. Only remove it when you are '
                  'moving to a different computer.'
              : 'The subscription stays active on its other devices, but this '
                  'computer will stop working until you activate it again with '
                  'the same code. Only remove it when you are moving to a '
                  'different computer or handing it to someone else.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep this device'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: TextButton.styleFrom(
              foregroundColor: MoonlightPalette.danger,
            ),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _removing = true);
    final error =
        await ref.read(licenseControllerProvider.notifier).deactivate();
    if (!mounted) return;
    setState(() => _removing = false);
    _snack(
      error ??
          'This device was removed. Its slot is now free for another device.',
    );
  }

  Future<void> _openRequirements() async {
    await showRequirementsDialog(context, dismissible: true);
    if (!mounted) return;
    await _checkRequirements();
  }

  Future<void> _checkRequirements() async {
    setState(() => _checkingRequirements = true);
    final items = await const RequirementsService().checkAll();
    if (!mounted) return;
    setState(() {
      _requirements = items;
      _checkingRequirements = false;
    });
  }

  Future<void> _saveServerUrl() async {
    final value = _serverUrl.text.trim();
    ref.read(appSettingsProvider.notifier).update(
          (settings) => settings.copyWith(
              account: settings.account.copyWith(serverUrl: value)),
        );
    _snack('Activation server saved.');
    if (ref.read(licenseControllerProvider).entitlement != null) {
      await _refresh();
    }
  }

  void _resetServerUrl() {
    _serverUrl.text = '';
    _saveServerUrl();
  }
}

class _CloudSettingsPanel extends ConsumerStatefulWidget {
  const _CloudSettingsPanel();

  @override
  ConsumerState<_CloudSettingsPanel> createState() =>
      _CloudSettingsPanelState();
}

class _CloudSettingsPanelState extends ConsumerState<_CloudSettingsPanel> {
  late CloudSettings _draft;
  late TextEditingController _url;
  late TextEditingController _wsPath;
  late TextEditingController _prompt;
  late TextEditingController _timeout;
  late TextEditingController _maxAttempts;
  late TextEditingController _delay;
  bool _initialized = false;
  bool _testing = false;
  JoyAiHealthResult? _testResult;

  @override
  void dispose() {
    _url.dispose();
    _wsPath.dispose();
    _prompt.dispose();
    _timeout.dispose();
    _maxAttempts.dispose();
    _delay.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appSettingsProvider);
    if (!_initialized) {
      _draft = settings.cloud;
      _url = TextEditingController(text: _draft.serverUrl);
      _wsPath = TextEditingController(text: _draft.wsPath);
      _prompt = TextEditingController(text: _draft.prompt);
      _timeout = TextEditingController(
        text: '${_draft.connectTimeoutSeconds}',
      );
      _maxAttempts = TextEditingController(
        text: '${_draft.maxReconnectAttempts}',
      );
      _delay = TextEditingController(
        text: '${_draft.reconnectDelaySeconds}',
      );
      _initialized = true;
    }

    final config = JoyAiConfig.fromCloudSettings(_draft);
    final problems = config.validate();
    final status = ref.watch(joyaiStatusProvider).asData?.value ??
        ref.watch(joyaiEngineProvider)?.status ??
        JoyAiStatus.initial;

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            'Cloud · JoyAI-Video-Edit',
            subtitle:
                'The service origin is built into this build; you never type '
                'a server address.',
            trailing: StatusPill(
              label: _statusLabel(status, _draft),
              color: _draft.mockMode
                  ? MoonlightPalette.warning
                  : _draft.isConfigured
                      ? MoonlightPalette.success
                      : MoonlightPalette.textTertiary,
            ),
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          KeyValueRow('Service origin', _draft.resolvedServerUrl),
          const HintText(
            'Frames go directly to this origin over WebSocket; no server '
            'address is entered here.',
          ),
          if (!kProductBuild) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            const FieldLabel(
              'Debug server URL override',
              hint: 'Leave empty for the built-in default',
            ),
            TextField(
              controller: _url,
              decoration: const InputDecoration(
                hintText: kDefaultCloudServerUrl,
              ),
              onChanged: (value) => setState(
                () => _draft = _draft.copyWith(serverUrl: value.trim()),
              ),
            ),
            const HintText(
              'Debug builds only. Release builds always use the built-in '
              'origin and ignore this value.',
            ),
          ],
          const SizedBox(height: MoonlightSpacing.md),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('WebSocket path'),
                    TextField(
                      controller: _wsPath,
                      decoration: const InputDecoration(hintText: '/ws'),
                      onChanged: (value) => setState(
                        () => _draft = _draft.copyWith(wsPath: value),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Connect timeout (s)'),
                    TextField(
                      controller: _timeout,
                      keyboardType: TextInputType.number,
                      onChanged: (value) => setState(() {
                        final parsed = int.tryParse(value);
                        if (parsed != null && parsed > 0) {
                          _draft = _draft.copyWith(
                            connectTimeoutSeconds: parsed,
                          );
                        }
                      }),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: MoonlightSpacing.md),
          const FieldLabel('Cloud authorization'),
          const HintText(
            'JoyAI uses this device\'s Moonlight activation automatically. '
            'Activate or refresh your subscription in Account; there is no '
            'separate token to paste or manage.',
          ),
          const Divider(height: 28),
          const SectionHeader('Streaming'),
          const SizedBox(height: MoonlightSpacing.sm),
          const FieldLabel('Engine'),
          StudioDropdown<String>(
            value: _draft.useMirror ? 'mirror' : 'joyai',
            items: const {
              'joyai': 'JoyAI (quality)',
              'mirror': 'Instant Mirror (fast)',
            },
            onChanged: (value) {
              if (value == null) return;
              setState(() => _draft =
                  _draft.copyWith(useMirror: value == 'mirror'));
            },
          ),
          if (_draft.useMirror)
            const InlineNotice(
              message:
                  'Instant Mirror restyles your camera from the prompt text (StreamDiffusionV2). Output is ~15-18 fps at 832x480; the look is stylised, not identity-grade or photoreal - your avatar reference image is NOT used. It is still cloud (~0.5-0.65 s end-to-end), not a local mirror, and the server runs only one engine at a time: the pod must already run the mirror for this to connect. There is no face gate and no prompt enhancement - the prompt is the main control.',
              color: MoonlightPalette.warning,
              icon: Icons.speed_outlined,
            ),
          const SizedBox(height: MoonlightSpacing.sm),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Session resolution'),
                    StudioDropdown<String>(
                      value: '${_draft.width}x${_draft.height}',
                      items: const {
                        '840x480': '840 × 480 (RTX 5090 target)',
                        '640x360': '640 × 360',
                        '512x512': '512 × 512',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        final parts = value.split('x');
                        setState(() => _draft = _draft.copyWith(
                              width: int.parse(parts[0]),
                              height: int.parse(parts[1]),
                            ));
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Session frame rate'),
                    StudioDropdown<int>(
                      value: _draft.fps,
                      items: const {15: '15 fps', 24: '24 fps', 30: '30 fps'},
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _draft = _draft.copyWith(fps: value));
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: MoonlightSpacing.md),
          Row(
            children: [
              if (!_draft.useMirror) ...[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Face detection'),
                    StudioDropdown<String>(
                      value: _draft.detectionMode,
                      items: const {
                        'off': 'Off (fastest)',
                        'near': 'Near (recommended)',
                        'full': 'Full',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() =>
                            _draft = _draft.copyWith(detectionMode: value));
                      },
                    ),
                  ],
                ),
              ),
              ],
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('JPEG quality'),
                    StudioDropdown<int>(
                      value: _draft.outputQuality,
                      items: const {
                        50: '50 (low bandwidth)',
                        60: '60 (recommended)',
                        75: '75',
                        90: '90 (high)',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        setState(
                          () => _draft = _draft.copyWith(outputQuality: value),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: MoonlightSpacing.md),
          if (!_draft.useMirror)
          SettingSwitchRow(
            title: 'Prompt enhancement',
            subtitle:
                'Runs the server-side Qwen prompt enhancer. Disabled on the '
                'RTX 5090 profile because it costs VRAM.',
            value: _draft.promptEnhancement,
            onChanged: (value) => setState(
              () => _draft = _draft.copyWith(promptEnhancement: value),
            ),
          ),
          const Divider(height: 24),
          SettingSwitchRow(
            title: 'Auto reconnect',
            subtitle: 'Retry the WebSocket after a drop. Local video keeps '
                'running either way.',
            value: _draft.autoReconnect,
            onChanged: (value) => setState(
              () => _draft = _draft.copyWith(autoReconnect: value),
            ),
          ),
          if (_draft.autoReconnect)
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const FieldLabel('Max attempts'),
                      TextField(
                        controller: _maxAttempts,
                        keyboardType: TextInputType.number,
                        onChanged: (value) {
                          final parsed = int.tryParse(value);
                          if (parsed != null && parsed >= 0) {
                            setState(() => _draft = _draft.copyWith(
                                  maxReconnectAttempts: parsed,
                                ));
                          }
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const FieldLabel('Base delay (s)'),
                      TextField(
                        controller: _delay,
                        keyboardType: TextInputType.number,
                        onChanged: (value) {
                          final parsed = int.tryParse(value);
                          if (parsed != null && parsed >= 0) {
                            setState(() => _draft = _draft.copyWith(
                                  reconnectDelaySeconds: parsed,
                                ));
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          const Divider(height: 24),
          SettingSwitchRow(
            title: 'Mock mode',
            subtitle:
                'Exercises the connection state machine without sending any '
                'frames and without pretending to perform inference.',
            value: _draft.mockMode,
            onChanged: (value) => setState(
              () => _draft = _draft.copyWith(mockMode: value),
            ),
          ),
          if (_draft.mockMode)
            const InlineNotice(
              message:
                  'Mock mode is for UI testing only. The Studio will show the '
                  'local raw preview, not a transformed cloud frame.',
              color: MoonlightPalette.warning,
              icon: Icons.science_outlined,
            ),
          const SizedBox(height: MoonlightSpacing.md),
          const FieldLabel('Default prompt'),
          TextField(
            controller: _prompt,
            minLines: 2,
            maxLines: 4,
            decoration: const InputDecoration(
              hintText: 'Describe the transformation you want.',
            ),
            onChanged: (value) =>
                setState(() => _draft = _draft.copyWith(prompt: value)),
          ),
          if (problems.isNotEmpty) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            for (final problem in problems)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '• $problem',
                  style: const TextStyle(
                    fontSize: 11,
                    color: MoonlightPalette.warning,
                  ),
                ),
              ),
          ],
          const SizedBox(height: MoonlightSpacing.md),
          Row(
            children: [
              ElevatedButton(
                onPressed: _save,
                child: const Text('Save cloud settings'),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _testing ? null : _test,
                child: Text(_testing ? 'Testing…' : 'Test connection'),
              ),
              const Spacer(),
              Text(
                _draft.isConfigured ? 'Configured' : 'Not configured',
                style: TextStyle(
                  fontSize: 11,
                  color: _draft.isConfigured
                      ? MoonlightPalette.success
                      : MoonlightPalette.textTertiary,
                ),
              ),
            ],
          ),
          if (_testResult != null) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            InlineNotice(
              message: [
                _testResult!.summary,
                if (_testResult!.detail != null) _testResult!.detail!,
              ].join('\n'),
              color: _testResult!.ready
                  ? MoonlightPalette.success
                  : MoonlightPalette.danger,
              icon: _testResult!.ready
                  ? Icons.check_circle_outline
                  : Icons.error_outline,
            ),
          ],
        ],
      ),
    );
  }

  void _save() {
    final seconds = int.tryParse(_timeout.text);
    final attempts = int.tryParse(_maxAttempts.text);
    final delay = int.tryParse(_delay.text);
    final next = _draft.copyWith(
      serverUrl: kProductBuild ? _draft.serverUrl : _url.text.trim(),
      wsPath: _wsPath.text.trim(),
      clearToken: true,
      connectTimeoutSeconds: seconds != null && seconds > 0
          ? seconds
          : _draft.connectTimeoutSeconds,
      maxReconnectAttempts: attempts != null && attempts >= 0
          ? attempts
          : _draft.maxReconnectAttempts,
      reconnectDelaySeconds:
          delay != null && delay >= 0 ? delay : _draft.reconnectDelaySeconds,
    );
    ref
        .read(appSettingsProvider.notifier)
        .update((s) => s.copyWith(cloud: next));
    setState(() => _draft = next);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Cloud settings saved.'),
      ),
    );
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final token = ref.read(licenseControllerProvider.notifier).currentToken;
    final result = await JoyAiConnectionProbe().test(
      JoyAiConfig.fromCloudSettings(_draft, authToken: token),
    );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = result;
    });
  }

  static String _statusLabel(JoyAiStatus status, CloudSettings cloud) {
    if (cloud.mockMode) return 'MOCK';
    if (!cloud.isConfigured) return 'NOT CONFIGURED';
    return status.state.label.toUpperCase();
  }
}

class _UpdatesSettings extends ConsumerWidget {
  const _UpdatesSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appSettingsProvider);
    final update = ref.watch(updateControllerProvider);
    final controller = ref.read(updateControllerProvider.notifier);

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader('Updates'),
          const SizedBox(height: MoonlightSpacing.sm),
          const Text(
            'Moonlight Studio checks the release feed for a newer version. '
            'Updates download the signed installer, verify its SHA-256, '
            'and restart the app automatically.',
            style: TextStyle(
              fontSize: 12,
              height: 1.55,
              color: MoonlightPalette.textSecondary,
            ),
          ),
          const SizedBox(height: MoonlightSpacing.md),
          const KeyValueRow(
            'Installed',
            'Moonlight Studio ${AppVersion.current}',
          ),
          if (update.latest != null) ...[
            KeyValueRow('Latest', 'v${update.latest!.version}'),
            if (update.latest!.releasedAt.isNotEmpty)
              KeyValueRow('Released', update.latest!.releasedAt),
            if (update.latest!.sizeBytes > 0)
              KeyValueRow(
                'Download',
                '${(update.latest!.sizeBytes / 1048576).toStringAsFixed(1)} MB',
              ),
            if (update.latest!.notes.isNotEmpty)
              KeyValueRow('Notes', update.latest!.notes),
          ],
          const Divider(height: 28),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            value: settings.update.autoCheck,
            onChanged: (value) => ref
                .read(appSettingsProvider.notifier)
                .update((current) {
                  return current.copyWith(
                    update: current.update.copyWith(autoCheck: value),
                  );
                }),
            title: const Text('Check for updates on startup'),
            subtitle: const Text(
              'Shows a notice when a newer version is available.',
            ),
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          Row(
            children: [
              FilledButton.tonal(
                onPressed: update.busy
                    ? null
                    : () => controller.check(),
                child: Text(
                  update.phase == UpdatePhase.checking
                      ? 'Checking…'
                      : 'Check for updates',
                ),
              ),
              const SizedBox(width: 8),
              if (update.phase == UpdatePhase.available)
                FilledButton(
                  onPressed: update.busy
                      ? null
                      : () => controller.downloadAndInstall(),
                  child: update.phase == UpdatePhase.downloading
                      ? Text(
                          'Downloading ${(update.progress * 100).toStringAsFixed(0)}%…',
                        )
                      : const Text('Download & install'),
                ),
            ],
          ),
          if (update.phase == UpdatePhase.downloading) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            LinearProgressIndicator(value: update.progress.clamp(0.0, 1.0)),
          ],
          if (update.phase == UpdatePhase.upToDate) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            const Text(
              'You are running the latest version.',
              style: TextStyle(
                fontSize: 12,
                color: MoonlightPalette.success,
              ),
            ),
          ],
          if (update.phase == UpdatePhase.error) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            Text(
              update.message ?? 'Update failed.',
              style: const TextStyle(
                fontSize: 12,
                color: MoonlightPalette.warning,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AboutSettings extends ConsumerWidget {
  const _AboutSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = ref.watch(settingsStoreProvider);
    final settings = ref.watch(appSettingsProvider);

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader('About'),
          const SizedBox(height: MoonlightSpacing.sm),
          const KeyValueRow('Application', 'Moonlight Studio ${AppVersion.current}'),
          KeyValueRow('Platform', Platform.operatingSystem),
          KeyValueRow(
            'Settings file',
            store.path ?? 'In-memory only (persistence unavailable)',
          ),
          KeyValueRow(
            'Models folder',
            ref.watch(modelEnginesRootProvider).path,
          ),
          const KeyValueRow('Schema', 'v${AppSettings.schemaVersion}'),
          KeyValueRow(
            'Cloud token',
            settings.cloud.authToken.isEmpty
                ? 'Not set (never persisted)'
                : 'Set for this run only (not persisted)',
          ),
          const Divider(height: 28),
          const SectionHeader('Privacy'),
          const SizedBox(height: MoonlightSpacing.sm),
          const Text(
            'Camera and microphone capture start only when you press Start '
            'Studio. Local engines never send frames anywhere. JoyAI frames '
            'are transmitted directly to the server you configure, only while '
            'a session is running, and Stop Studio closes that socket '
            'immediately. Reference images and voice recordings stay on this '
            'machine; the app stores paths, not copies.',
            style: TextStyle(
              fontSize: 12,
              height: 1.55,
              color: MoonlightPalette.textSecondary,
            ),
          ),
          const Divider(height: 28),
          const SectionHeader('Components'),
          const SizedBox(height: MoonlightSpacing.sm),
          const KeyValueRow('Video', 'FFmpeg dshow capture, ONNX engines'),
          const KeyValueRow('Cloud', 'JoyAI-Video-Edit / Instant Mirror (WS)'),
          const KeyValueRow(
            'Voice',
            'Seed-VC realtime (GPL-3.0) or in-process DSP',
          ),
          const KeyValueRow(
              'Virtual devices', 'DirectShow camera, WASAPI cable'),
          const SizedBox(height: MoonlightSpacing.sm),
          const HintText(
            'Local model files live in the Models tab. Seed-VC, MeanVC2, '
            'LivePortrait, and the avatar engines each need their own '
            'checkout and Python packages; install what you use.',
          ),
        ],
      ),
    );
  }
}
