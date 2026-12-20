import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/settings/app_settings.dart';
import '../../app/settings/settings_providers.dart';
import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import '../../infrastructure/runtime/runtime_paths.dart';
import '../../infrastructure/voice/beatrice_environment_probe.dart';
import '../../infrastructure/voice/meanvc2_environment_probe.dart';
import '../../infrastructure/voice/seedvc_environment_probe.dart';
import 'voice_effect_labels.dart';
import 'voice_studio_dialog.dart';

/// Voice Library page: the current voice path, saved profiles, and a real
/// environment check for the selected local engine.
class VoiceLibraryScreen extends ConsumerStatefulWidget {
  const VoiceLibraryScreen({super.key});

  @override
  ConsumerState<VoiceLibraryScreen> createState() => _VoiceLibraryScreenState();
}

class _VoiceLibraryScreenState extends ConsumerState<VoiceLibraryScreen> {
  bool _checking = false;
  SeedVcEnvironmentResult? _environment;
  bool _meanChecking = false;
  MeanVc2EnvironmentResult? _meanEnvironment;
  bool _beatriceChecking = false;
  BeatriceEnvironmentResult? _beatriceEnvironment;

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appSettingsProvider);
    final voice = settings.voice;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Voice Library',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.3,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Local voice paths, reference recordings and profiles',
                    style: TextStyle(
                      fontSize: 12,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ],
              ),
              const Spacer(),
              ElevatedButton.icon(
                onPressed: () => showVoiceStudioDialog(context),
                icon: const Icon(Icons.tune, size: 16),
                label: const Text('Open Voice Studio'),
              ),
            ],
          ),
          const SizedBox(height: MoonlightSpacing.md),
          LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 900;
              final current = StudioPanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SectionHeader(
                      'Current path',
                      trailing: StatusPill(
                        label: _modeBadge(voice.mode),
                        color: voice.mode == VoiceMode.seedVc ||
                                voice.mode == VoiceMode.meanVc2 ||
                                voice.mode == VoiceMode.beatrice
                            ? MoonlightPalette.accentSecondary
                            : MoonlightPalette.textSecondary,
                      ),
                    ),
                    const SizedBox(height: MoonlightSpacing.sm),
                    Text(
                      _modeDescription(voice),
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: MoonlightPalette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: MoonlightSpacing.sm),
                    if (voice.mode == VoiceMode.seedVc ||
                        voice.mode == VoiceMode.meanVc2)
                      KeyValueRow(
                        'Reference',
                        voice.referenceAudioPath ?? 'None',
                      ),
                    if (voice.mode == VoiceMode.effects)
                      KeyValueRow('Effect', voiceEffectLabel(voice.effect)),
                    if (voice.mode == VoiceMode.seedVc) ...[
                      KeyValueRow('Diffusion steps', '${voice.diffusionSteps}'),
                      KeyValueRow('Block time', '${voice.blockTimeMs} ms'),
                    ],
                    if (voice.mode == VoiceMode.meanVc2) ...[
                      KeyValueRow('Model', voice.meanvc2Model),
                      KeyValueRow(
                        'Checkout',
                        voice.meanvc2RepoPath.isEmpty
                            ? 'Not set'
                            : voice.meanvc2RepoPath,
                      ),
                    ],
                    if (voice.mode == VoiceMode.beatrice) ...[
                      KeyValueRow('Voice', 'ID ${voice.beatriceVoice}'),
                      KeyValueRow(
                        'VST3',
                        voice.beatriceVstPath.isEmpty
                            ? 'Not set'
                            : voice.beatriceVstPath,
                      ),
                      KeyValueRow(
                        'Model pack',
                        voice.beatriceModelPath.isEmpty
                            ? 'Not set'
                            : voice.beatriceModelPath,
                      ),
                    ],
                    const SizedBox(height: MoonlightSpacing.sm),
                    const InlineNotice(
                      message:
                          'Voice changes are applied the next time you start '
                          'the Studio. Converted audio is routed to the '
                          'virtual microphone.',
                      color: MoonlightPalette.accentPrimary,
                      icon: Icons.info_outline,
                    ),
                  ],
                ),
              );
              final meanvc2 = voice.mode == VoiceMode.meanVc2;
              final beatrice = voice.mode == VoiceMode.beatrice;
              final checking = beatrice
                  ? _beatriceChecking
                  : meanvc2
                      ? _meanChecking
                      : _checking;
              final sourcePath = beatrice
                  ? voice.beatriceVstPath
                  : meanvc2
                      ? voice.meanvc2RepoPath
                      : voice.seedvcRepoPath;
              final interpreter = beatrice
                  ? voice.beatricePythonExecutable
                  : meanvc2
                      ? voice.meanvc2PythonExecutable
                      : voice.pythonExecutable;
              String? environmentSummary;
              var environmentDetails = const <String>[];
              var environmentReady = false;
              if (beatrice && _beatriceEnvironment != null) {
                environmentSummary = _beatriceEnvironment!.summary;
                environmentDetails = _beatriceEnvironment!.details;
                environmentReady = _beatriceEnvironment!.ready;
              } else if (meanvc2 && _meanEnvironment != null) {
                environmentSummary = _meanEnvironment!.summary;
                environmentDetails = _meanEnvironment!.details;
                environmentReady = _meanEnvironment!.ready;
              } else if (!beatrice && !meanvc2 && _environment != null) {
                environmentSummary = _environment!.summary;
                environmentDetails = _environment!.details;
                environmentReady = _environment!.ready;
              }
              final environment = StudioPanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SectionHeader(
                      beatrice
                          ? 'Beatrice environment'
                          : meanvc2
                              ? 'MeanVC2 environment'
                              : 'Seed-VC environment',
                      subtitle: 'Verified against the configured interpreter.',
                      trailing: StatusPill(
                        label: beatrice
                            ? 'LOCAL VST3'
                            : meanvc2
                                ? 'CPU only'
                                : 'GPL-3.0',
                        color: beatrice || meanvc2
                            ? MoonlightPalette.accentSecondary
                            : MoonlightPalette.warning,
                      ),
                    ),
                    const SizedBox(height: MoonlightSpacing.sm),
                    KeyValueRow(
                      beatrice ? 'VST3' : 'Checkout',
                      sourcePath.isEmpty ? 'Not set' : sourcePath,
                    ),
                    if (beatrice)
                      KeyValueRow(
                        'Model pack',
                        voice.beatriceModelPath.isEmpty
                            ? 'Not set'
                            : voice.beatriceModelPath,
                      ),
                    KeyValueRow('Interpreter', interpreter),
                    if (meanvc2) KeyValueRow('Model', voice.meanvc2Model),
                    if (beatrice)
                      KeyValueRow('Voice', 'ID ${voice.beatriceVoice}'),
                    if (environmentSummary != null) ...[
                      const SizedBox(height: 8),
                      InlineNotice(
                        message: [
                          environmentSummary,
                          ...environmentDetails,
                        ].join('\n'),
                        color: environmentReady
                            ? MoonlightPalette.success
                            : MoonlightPalette.warning,
                        icon: environmentReady
                            ? Icons.check_circle_outline
                            : Icons.warning_amber_outlined,
                      ),
                    ],
                    const SizedBox(height: MoonlightSpacing.sm),
                    OutlinedButton.icon(
                      onPressed: checking ? null : _check,
                      icon: checking
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.fact_check_outlined, size: 16),
                      label: Text(
                        checking ? 'Checking…' : 'Check environment',
                      ),
                    ),
                    HintText(
                      beatrice
                          ? 'Beatrice is not bundled with the app. Point it at '
                              'the official VST3 and a model pack; the worker '
                              'hosts the VST locally.'
                          : meanvc2
                              ? 'MeanVC2 is not bundled with the app. Point it '
                                  'at your own checkout; conversion runs on the '
                                  'CPU.'
                              : 'Seed-VC is GPL-3.0. Distributing a build that '
                                  'bundles it has copyleft obligations; keeping '
                                  'it as a separately installed local engine is '
                                  'the safer default.',
                    ),
                  ],
                ),
              );
              if (!wide) {
                return Column(
                  children: [
                    current,
                    const SizedBox(height: MoonlightSpacing.sm),
                    environment,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: current),
                  const SizedBox(width: MoonlightSpacing.sm),
                  Expanded(child: environment),
                ],
              );
            },
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          StudioPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SectionHeader(
                  'Saved profiles',
                  subtitle: 'Pointers to local files. Deleting a profile never '
                      'deletes the recording.',
                ),
                const SizedBox(height: MoonlightSpacing.sm),
                if (settings.voiceProfiles.isEmpty)
                  const EmptyState(
                    icon: Icons.record_voice_over_outlined,
                    title: 'No voice profiles yet',
                    message:
                        'Open Voice Studio, choose a reference recording, and '
                        'save it as a profile to reuse it later.',
                  )
                else
                  for (final profile in settings.voiceProfiles)
                    _ProfileRow(
                      profile: profile,
                      active: profile.id == voice.profileId,
                      onUse: () => _useProfile(profile),
                      onDelete: () => _deleteProfile(profile),
                    ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _check() async {
    final voice = ref.read(appSettingsProvider).voice;
    if (voice.mode == VoiceMode.beatrice) {
      setState(() {
        _beatriceChecking = true;
        _beatriceEnvironment = null;
      });
      final result = await BeatriceEnvironmentProbe().check(
        pythonExecutable: resolveEngineProbePython(
          voice.beatricePythonExecutable,
          'beatrice-vst3',
        ),
        vstPath: BeatriceEnvironmentProbe.resolveVstPath(
          voice.beatriceVstPath,
        ),
        modelPath: BeatriceEnvironmentProbe.resolveModelPath(
          voice.beatriceModelPath,
        ),
      );
      if (!mounted) return;
      setState(() {
        _beatriceChecking = false;
        _beatriceEnvironment = result;
      });
      return;
    }
    if (voice.mode == VoiceMode.meanVc2) {
      setState(() {
        _meanChecking = true;
        _meanEnvironment = null;
      });
      final result = await MeanVc2EnvironmentProbe().check(
        pythonExecutable: resolveEngineProbePython(
          voice.meanvc2PythonExecutable,
          'meanvc2',
        ),
        repoPath: voice.meanvc2RepoPath,
        model: voice.meanvc2Model,
      );
      if (!mounted) return;
      setState(() {
        _meanChecking = false;
        _meanEnvironment = result;
      });
      return;
    }
    setState(() {
      _checking = true;
      _environment = null;
    });
    final result = await SeedVcEnvironmentProbe().check(
      pythonExecutable: resolveEngineProbePython(
        voice.pythonExecutable,
        'seed-vc',
      ),
      repoPath: voice.seedvcRepoPath,
    );
    if (!mounted) return;
    setState(() {
      _checking = false;
      _environment = result;
    });
  }

  void _useProfile(VoiceProfileRecord profile) {
    if (!File(profile.referencePath).existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content:
              Text('That profile points at a file that is no longer on disk.'),
        ),
      );
      return;
    }
    if (ref.read(appSettingsProvider).voice.mode == VoiceMode.beatrice) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Beatrice uses a voice from its model pack, not reference '
            'profiles. Switch to Seed-VC or MeanVC2 to use this profile.',
          ),
        ),
      );
      return;
    }
    ref.read(appSettingsProvider.notifier).update(
          (s) => s.copyWith(
            voice: s.voice.copyWith(
              mode: s.voice.mode == VoiceMode.meanVc2
                  ? VoiceMode.meanVc2
                  : VoiceMode.seedVc,
              referenceAudioPath: profile.referencePath,
              profileId: profile.id,
            ),
          ),
        );
  }

  void _deleteProfile(VoiceProfileRecord profile) {
    ref.read(appSettingsProvider.notifier).update(
          (s) => s.copyWith(
            voiceProfiles: [
              for (final item in s.voiceProfiles)
                if (item.id != profile.id) item,
            ],
            voice: s.voice.profileId == profile.id
                ? s.voice.copyWith(clearProfile: true)
                : s.voice,
          ),
        );
  }

  static String _modeBadge(VoiceMode mode) => switch (mode) {
        VoiceMode.original => 'ORIGINAL',
        VoiceMode.seedVc => 'SEED-VC',
        VoiceMode.meanVc2 => 'MEANVC2',
        VoiceMode.beatrice => 'BEATRICE',
        VoiceMode.effects => 'EFFECTS',
      };

  static String _modeDescription(VoiceSettings voice) => switch (voice.mode) {
        VoiceMode.original =>
          'Raw microphone audio is forwarded to the virtual microphone. '
              'No model, no processing.',
        VoiceMode.seedVc =>
          'Seed-VC converts your live microphone toward the reference voice. '
              'It is zero-shot conversion and needs the local Seed-VC '
              'environment; on a CPU-only machine it is not real time.',
        VoiceMode.meanVc2 =>
          'MeanVC2 converts your live microphone toward the reference voice on '
              'the CPU, using your own separately installed MeanVC2 checkout. '
              'It is zero-shot conversion and is not bundled with the app.',
        VoiceMode.beatrice =>
          'Beatrice 2 converts your live microphone through the official local '
              'VST3 and a prepared model pack. No reference recording is used, '
              'and nothing is uploaded.',
        VoiceMode.effects =>
          'A lightweight DSP effect changes your voice. This is explicitly '
              'not AI cloning and no model is loaded.',
      };
}

class _ProfileRow extends StatelessWidget {
  final VoiceProfileRecord profile;
  final bool active;
  final VoidCallback onUse;
  final VoidCallback onDelete;

  const _ProfileRow({
    required this.profile,
    required this.active,
    required this.onUse,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final exists = File(profile.referencePath).existsSync();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Icon(
            active
                ? Icons.check_circle_outline
                : Icons.record_voice_over_outlined,
            size: 16,
            color: active
                ? MoonlightPalette.success
                : MoonlightPalette.textTertiary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(profile.name, style: const TextStyle(fontSize: 13)),
                Text(
                  exists
                      ? profile.referencePath
                      : '${profile.referencePath} (missing)',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: exists
                        ? MoonlightPalette.textTertiary
                        : MoonlightPalette.danger,
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: exists ? onUse : null,
            child: const Text('Use'),
          ),
          IconButton(
            tooltip: 'Delete profile',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.delete_outline, size: 16),
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}
