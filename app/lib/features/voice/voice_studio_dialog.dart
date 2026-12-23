import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/settings/app_settings.dart';
import '../../app/settings/settings_providers.dart';
import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import '../../infrastructure/runtime/runtime_paths.dart';
import '../../infrastructure/voice/beatrice_environment_probe.dart';
import '../../infrastructure/voice/beatrice_voice_catalog.dart';
import '../../infrastructure/voice/meanvc2_environment_probe.dart';
import '../../infrastructure/voice/seedvc_environment_probe.dart';
import 'voice_effect_labels.dart';

Future<void> showVoiceStudioDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (context) => const VoiceStudioDialog(),
  );
}

/// Voice Studio: choose the audio path, manage a local reference recording,
/// save voice profiles, and check the Seed-VC environment.
///
/// Nothing here uploads audio. Reference recordings are referenced by path and
/// stay on this machine.
class VoiceStudioDialog extends ConsumerStatefulWidget {
  const VoiceStudioDialog({super.key});

  @override
  ConsumerState<VoiceStudioDialog> createState() => _VoiceStudioDialogState();
}

class _VoiceStudioDialogState extends ConsumerState<VoiceStudioDialog> {
  static const _allowedExtensions = {
    'wav',
    'flac',
    'mp3',
    'm4a',
    'opus',
    'ogg',
  };
  final _profileName = TextEditingController();
  Process? _preview;
  bool _checking = false;
  SeedVcEnvironmentResult? _environment;
  bool _meanChecking = false;
  MeanVc2EnvironmentResult? _meanEnvironment;
  bool _beatriceChecking = false;
  BeatriceEnvironmentResult? _beatriceEnvironment;
  String? _referenceError;

  @override
  void dispose() {
    _preview?.kill();
    _profileName.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoFillBeatricePaths();
      // Load the voice list right away so reopening the dialog shows the
      // pack and the saved selection without a manual environment check.
      final voice = ref.read(appSettingsProvider).voice;
      if (voice.mode == VoiceMode.beatrice) _checkBeatriceEnvironment();
    });
  }

  /// Populates the Beatrice path fields from packs the Models tab installed.
  ///
  /// The catalog binds these settings on install, but a pack placed by hand
  /// (or installed before the binding existed) leaves the fields empty even
  /// though `engines/beatrice-model-pack` is on disk.
  void _autoFillBeatricePaths() {
    if (!mounted) return;
    final voice = ref.read(appSettingsProvider).voice;
    VoiceSettings? next;
    if (voice.beatriceModelPath.trim().isEmpty) {
      final managed = managedModelDirectory('beatrice-model-pack') ??
          managedModelDirectory('beatrice-vst3');
      if (managed != null) {
        next = (next ?? voice).copyWith(beatriceModelPath: managed);
      }
    }
    if (voice.beatriceVstPath.trim().isEmpty) {
      final managed = managedModelDirectory('beatrice-vst3');
      if (managed != null) {
        next = (next ?? voice).copyWith(beatriceVstPath: managed);
      }
    }
    if (next != null) {
      ref.read(appSettingsProvider.notifier).update(
        (settings) => settings.copyWith(voice: next),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appSettingsProvider);
    final voice = settings.voice;
    final size = MediaQuery.sizeOf(context);

    return Dialog(
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 880,
          maxHeight: size.height * 0.9,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _DialogHeader(onClose: () => Navigator.of(context).pop()),
            const Divider(height: 1),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _ModeCards(
                      mode: voice.mode,
                      hasReference: _hasUsableReference(voice),
                      onSelect: _selectMode,
                    ),
                    if (voice.mode == VoiceMode.seedVc ||
  voice.mode == VoiceMode.beatrice ||
                        voice.mode == VoiceMode.meanVc2) ...[
                      const SizedBox(height: 16),
                      _ReferenceSection(
                        voice: voice,
                        referenceError: _referenceError,
                        previewing: _preview != null,
                        onPick: _pickReference,
                        onRemove: _removeReference,
                        onPreview: _togglePreview,
                      ),
                    ],
                    const SizedBox(height: 16),
                    if (voice.mode == VoiceMode.seedVc)
                      _SeedVcSection(
                        voice: voice,
                        checking: _checking,
                        environment: _environment,
                        onChanged: _updateVoice,
                        onCheck: _checkEnvironment,
                      ),
                    if (voice.mode == VoiceMode.meanVc2)
                      _MeanVc2Section(
                        voice: voice,
                        checking: _meanChecking,
                        environment: _meanEnvironment,
                        onChanged: _updateVoice,
                        onCheck: _checkMeanEnvironment,
                      ),
                    if (voice.mode == VoiceMode.beatrice)
                      _BeatriceSection(
                        voice: voice,
                        checking: _beatriceChecking,
                        environment: _beatriceEnvironment,
                        onChanged: _updateVoice,
                        onCheck: _checkBeatriceEnvironment,
                      ),
                    if (voice.mode == VoiceMode.effects)
                      _EffectsSection(
                        effect: voice.effect,
                        onChanged: (value) =>
                            _updateVoice((v) => v.copyWith(effect: value)),
                      ),
                    if (voice.mode == VoiceMode.seedVc ||
                        voice.mode == VoiceMode.meanVc2) ...[
                      const SizedBox(height: 16),
                      _ProfileSection(
                        profiles: settings.voiceProfiles,
                        activeReference: voice.referenceAudioPath,
                        nameController: _profileName,
                        onSave: _saveProfile,
                        onUse: _useProfile,
                        onDelete: _deleteProfile,
                      ),
                    ],
                    const SizedBox(height: 16),
                    const InlineNotice(
                      message:
                          'Voice Studio changes apply the next time you press '
                          'Start Studio; you do not need to restart the app. '
                          'Converted (or passthrough) audio goes to the '
                          'configured virtual microphone so other apps can use '
                          'it as a normal mic.',
                      color: MoonlightPalette.accentPrimary,
                      icon: Icons.info_outline,
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
              child: Row(
                children: [
                  Text(
                    _modeLabel(voice.mode),
                    style: const TextStyle(
                      fontSize: 12,
                      color: MoonlightPalette.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  ElevatedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Done'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _updateVoice(VoiceSettings Function(VoiceSettings) change) {
    ref
        .read(appSettingsProvider.notifier)
        .update((s) => s.copyWith(voice: change(s.voice)));
  }

  bool _hasUsableReference(VoiceSettings voice) {
    final path = voice.referenceAudioPath;
    return path != null && File(path).existsSync();
  }

  void _selectMode(VoiceMode mode) {
    _updateVoice((v) => v.copyWith(mode: mode));
    if (mode == VoiceMode.seedVc || mode == VoiceMode.meanVc2) {
      final name = mode == VoiceMode.seedVc ? 'Seed-VC' : 'MeanVC2';
      final path = ref.read(appSettingsProvider).voice.referenceAudioPath;
      if (path == null || !File(path).existsSync()) {
        _snack(
          '$name needs a reference recording. Pick one below; until then '
          'the session falls back to raw microphone audio.',
        );
      }
    }
    if (mode == VoiceMode.meanVc2) {
      final voice = ref.read(appSettingsProvider).voice;
      if (voice.meanvc2RepoPath.trim().isEmpty) {
        _snack(
          'MeanVC2 is not bundled with the app. Point it at your own MeanVC2 '
          'checkout below, or the session will stay on raw passthrough.',
        );
      }
    }
    if (mode == VoiceMode.beatrice) {
      final voice = ref.read(appSettingsProvider).voice;
      if (voice.beatriceVstPath.trim().isEmpty ||
          voice.beatriceModelPath.trim().isEmpty) {
        _snack(
          'Beatrice is not bundled with the app. Point it at the official '
          'VST3 and a model pack below, or the session will stay on raw '
          'passthrough.',
        );
      }
    }
  }

  Future<void> _pickReference() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: _allowedExtensions.toList(),
    );
    final path = result?.files.single.path;
    if (path == null) return;
    final file = File(path);
    final extension = path.split('.').last.toLowerCase();
    if (!_allowedExtensions.contains(extension)) {
      setState(() => _referenceError =
          'Unsupported format ".$extension". Use WAV, FLAC, MP3, M4A, OPUS or OGG.');
      return;
    }
    if (!file.existsSync()) {
      setState(() => _referenceError = 'The selected file no longer exists.');
      return;
    }
    final bytes = await file.length();
    if (bytes < 1024) {
      setState(() => _referenceError =
          'That file is empty or unreadably short. Choose a 1–30 second '
              'recording.');
      return;
    }
    if (bytes > 50 * 1024 * 1024) {
      setState(() => _referenceError =
          'That recording is larger than 50 MB. Trim it to 1–30 seconds.');
      return;
    }
    setState(() => _referenceError = null);
    _updateVoice(
      (v) => v.copyWith(
        referenceAudioPath: path,
        clearProfile: true,
      ),
    );
  }

  void _removeReference() {
    _preview?.kill();
    _preview = null;
    _updateVoice(
      (v) => v.copyWith(clearReferenceAudio: true, clearProfile: true),
    );
    setState(() {
      _environment = null;
      _meanEnvironment = null;
      _beatriceEnvironment = null;
    });
  }

  Future<void> _togglePreview() async {
    final path = ref.read(appSettingsProvider).voice.referenceAudioPath;
    if (path == null || !File(path).existsSync()) {
      _snack('Pick a reference recording first.');
      return;
    }
    final running = _preview;
    if (running != null) {
      running.kill();
      setState(() => _preview = null);
      return;
    }
    try {
      final process = await Process.start(
        'ffplay',
        ['-nodisp', '-autoexit', '-loglevel', 'error', path],
      );
      setState(() => _preview = process);
      process.exitCode.then((_) {
        if (!mounted) return;
        setState(() => _preview = null);
      });
    } on ProcessException {
      _snack(
        'ffplay was not found. Install FFmpeg (the app already needs it for '
        'camera capture) to preview recordings.',
      );
    }
  }

  Future<void> _checkEnvironment() async {
    final voice = ref.read(appSettingsProvider).voice;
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

  Future<void> _checkMeanEnvironment() async {
    final voice = ref.read(appSettingsProvider).voice;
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
  }

  Future<void> _checkBeatriceEnvironment() async {
    final voice = ref.read(appSettingsProvider).voice;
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
  }

  void _saveProfile() {
 final voice = ref.read(appSettingsProvider).voice;
 final isBeatrice = voice.mode == VoiceMode.beatrice;
 if (!isBeatrice) {
 final path = voice.referenceAudioPath;
 if (path == null || !File(path).existsSync()) {
 _snack('Choose a reference recording before saving a profile.');
 return;
 }
 }
 final now = DateTime.now();
 final name = _profileName.text.trim().isEmpty
 ? (isBeatrice
 ? 'Beatrice voice ${voice.beatriceVoice}'
          : voice.referenceAudioPath!.split(RegExp(r'[\\/]')).last)
 : _profileName.text.trim();
 final record = isBeatrice
 ? VoiceProfileRecord(
 id: now.microsecondsSinceEpoch.toString(),
 name: name,
 referencePath: '',
 createdAt: now,
 engine: 'beatrice',
 beatriceModelPath: voice.beatriceModelPath,
 beatriceVoice: voice.beatriceVoice,
 beatriceFormantShift: voice.beatriceFormantShift,
 beatricePitchOffset: voice.beatricePitchOffset,
 beatriceOutputGainDb: voice.beatriceOutputGainDb,
 )
 : VoiceProfileRecord(
 id: now.microsecondsSinceEpoch.toString(),
 name: name,
 referencePath: voice.referenceAudioPath!,
 createdAt: now,
 );
 ref.read(appSettingsProvider.notifier).update(
 (s) => s.copyWith(
 voice: s.voice.copyWith(profileId: record.id),
 voiceProfiles: [...s.voiceProfiles, record],
 ),
 );
 _profileName.clear();
 _snack('Saved voice profile "$name".');
}

  void _useProfile(VoiceProfileRecord profile) {
    if (!File(profile.referencePath).existsSync()) {
      _snack('That profile points at a file that is no longer on disk.');
      return;
    }
    _updateVoice(
      (v) => v.copyWith(
        referenceAudioPath: profile.referencePath,
        profileId: profile.id,
        // A profile is just a recording. Keep MeanVC2 selected if that is the
        // engine the user chose; only fill in the default engine otherwise.
        mode:
            v.mode == VoiceMode.meanVc2 ? VoiceMode.meanVc2 : VoiceMode.seedVc,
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

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 8)),
    );
  }

  static String _modeLabel(VoiceMode mode) => switch (mode) {
        VoiceMode.original => 'Original voice · no processing',
        VoiceMode.seedVc => 'Seed-VC · AI voice conversion',
        VoiceMode.meanVc2 => 'MeanVC2 · zero-shot conversion, CPU only',
        VoiceMode.beatrice => 'Beatrice 2 · official VST3, prepared model pack',
        VoiceMode.effects => 'DSP voice effects · not AI cloning',
      };
}

class _DialogHeader extends StatelessWidget {
  final VoidCallback onClose;
  const _DialogHeader({required this.onClose});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 12, 16),
      child: Row(
        children: [
          const Icon(Icons.graphic_eq,
              size: 20, color: MoonlightPalette.accentSecondary),
          const SizedBox(width: 10),
          const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Voice Studio',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
              Text(
                'Local audio path · nothing is uploaded',
                style: TextStyle(
                  fontSize: 11,
                  color: MoonlightPalette.textTertiary,
                ),
              ),
            ],
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Close',
            onPressed: onClose,
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    );
  }
}

class _ModeCards extends StatelessWidget {
  final VoiceMode mode;
  final bool hasReference;
  final ValueChanged<VoiceMode> onSelect;

  const _ModeCards({
    required this.mode,
    required this.hasReference,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionHeader(
          'Audio path',
          subtitle: 'Only one voice path runs at a time.',
        ),
        const SizedBox(height: 10),
        LayoutBuilder(
          builder: (context, constraints) {
            final cards = [
              _ModeCard(
                icon: Icons.mic_none,
                title: 'Original voice',
                subtitle: 'Raw microphone passthrough.',
                selected: mode == VoiceMode.original,
                onTap: () => onSelect(VoiceMode.original),
              ),
              _ModeCard(
                icon: Icons.auto_awesome,
                title: 'Seed-VC',
                subtitle: hasReference
                    ? 'AI voice conversion from your reference.'
                    : 'AI voice conversion (reference required).',
                selected: mode == VoiceMode.seedVc,
                onTap: () => onSelect(VoiceMode.seedVc),
              ),
              _ModeCard(
                icon: Icons.multitrack_audio,
                title: 'MeanVC2',
                subtitle: hasReference
                    ? 'Zero-shot conversion on CPU from your reference.'
                    : 'Zero-shot conversion on CPU (reference required).',
                selected: mode == VoiceMode.meanVc2,
                onTap: () => onSelect(VoiceMode.meanVc2),
              ),
              _ModeCard(
                icon: Icons.multitrack_audio,
                title: 'Beatrice 2',
                subtitle:
                    'Official VST3 + a prepared model pack. No reference.',
                selected: mode == VoiceMode.beatrice,
                onTap: () => onSelect(VoiceMode.beatrice),
              ),
              _ModeCard(
                icon: Icons.equalizer,
                title: 'DSP effects',
                subtitle: 'Pitch/robot/radio/echo. Not cloning.',
                selected: mode == VoiceMode.effects,
                onTap: () => onSelect(VoiceMode.effects),
              ),
            ];
            final columns = constraints.maxWidth >= 840
                ? 5
                : constraints.maxWidth >= 560
                    ? 2
                    : 1;
            final cardWidth =
                (constraints.maxWidth - (columns - 1) * 8) / columns;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final card in cards)
                  SizedBox(width: cardWidth, child: card),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _ModeCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  const _ModeCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? MoonlightPalette.accentPrimarySoft
          : MoonlightPalette.surfaceSunken,
      borderRadius: BorderRadius.circular(MoonlightRadius.medium),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(MoonlightRadius.medium),
            border: Border.all(
              color: selected
                  ? MoonlightPalette.accentPrimary
                  : MoonlightPalette.border,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    icon,
                    size: 17,
                    color: selected
                        ? MoonlightPalette.accentPrimary
                        : MoonlightPalette.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: selected
                            ? MoonlightPalette.textPrimary
                            : MoonlightPalette.textSecondary,
                      ),
                    ),
                  ),
                  if (selected)
                    const Icon(Icons.check_circle,
                        size: 15, color: MoonlightPalette.accentPrimary),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 11,
                  height: 1.4,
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

class _ReferenceSection extends StatelessWidget {
  final VoiceSettings voice;
  final String? referenceError;
  final bool previewing;
  final VoidCallback onPick;
  final VoidCallback onRemove;
  final VoidCallback onPreview;

  const _ReferenceSection({
    required this.voice,
    required this.referenceError,
    required this.previewing,
    required this.onPick,
    required this.onRemove,
    required this.onPreview,
  });

  @override
  Widget build(BuildContext context) {
    final path = voice.referenceAudioPath;
    final exists = path != null && File(path).existsSync();
    return StudioPanel(
      padding: const EdgeInsets.all(14),
      color: MoonlightPalette.surfaceSunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'Reference recording',
            subtitle: '5–20 seconds of clean speech. Stays on this machine.',
          ),
          const SizedBox(height: 10),
          if (path == null)
            Row(
              children: [
                Expanded(
                  child: Text(
                    'No recording selected.',
                    style: TextStyle(
                      fontSize: 12,
                      color: exists
                          ? MoonlightPalette.textSecondary
                          : MoonlightPalette.textTertiary,
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: onPick,
                  icon: const Icon(Icons.upload_file, size: 16),
                  label: const Text('Choose audio'),
                ),
              ],
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      exists ? Icons.audio_file_outlined : Icons.error_outline,
                      size: 17,
                      color: exists
                          ? MoonlightPalette.accentSecondary
                          : MoonlightPalette.danger,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        path.split(RegExp(r'[\\/]')).last,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: exists ? onPreview : null,
                      icon: Icon(
                        previewing
                            ? Icons.stop_circle_outlined
                            : Icons.play_circle_outline,
                        size: 16,
                      ),
                      label: Text(previewing ? 'Stop' : 'Preview'),
                    ),
                    TextButton(
                      onPressed: onPick,
                      child: const Text('Replace'),
                    ),
                    TextButton(
                      onPressed: onRemove,
                      style: TextButton.styleFrom(
                        foregroundColor: MoonlightPalette.danger,
                      ),
                      child: const Text('Remove'),
                    ),
                  ],
                ),
                if (!exists)
                  const HintText(
                    'This file moved or was deleted. Pick it again.',
                    color: MoonlightPalette.danger,
                  ),
                const HintText(
                  'WAV, FLAC, MP3, M4A, OPUS or OGG. Preview uses ffplay, so '
                  'FFmpeg must be installed.',
                ),
              ],
            ),
          if (referenceError != null)
            HintText(referenceError!, color: MoonlightPalette.danger),
        ],
      ),
    );
  }
}

class _SeedVcSection extends StatelessWidget {
  final VoiceSettings voice;
  final bool checking;
  final SeedVcEnvironmentResult? environment;
  final void Function(VoiceSettings Function(VoiceSettings)) onChanged;
  final VoidCallback onCheck;

  const _SeedVcSection({
    required this.voice,
    required this.checking,
    required this.environment,
    required this.onChanged,
    required this.onCheck,
  });

  @override
  Widget build(BuildContext context) {
    return StudioPanel(
      padding: const EdgeInsets.all(14),
      color: MoonlightPalette.surfaceSunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'Seed-VC runtime',
            subtitle: 'Separate local Python environment. GPU strongly '
                'recommended; CPU is not real time.',
            trailing: StatusPill(
              label: 'GPL-3.0',
              color: MoonlightPalette.warning,
            ),
          ),
          const SizedBox(height: 10),
          const FieldLabel('Seed-VC checkout'),
          TextFormField(
            initialValue: voice.seedvcRepoPath,
            decoration: const InputDecoration(
              hintText: r'C:\models\seed-vc',
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(seedvcRepoPath: value.trim()),
            ),
          ),
          const SizedBox(height: 10),
          const FieldLabel('Python interpreter'),
          TextFormField(
            initialValue: voice.pythonExecutable,
            decoration: const InputDecoration(
              hintText: 'python (or a venv python.exe with Seed-VC installed)',
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(pythonExecutable: value.trim()),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Diffusion steps'),
                    StudioDropdown<int>(
                      value: voice.diffusionSteps,
                      items: const {
                        4: '4 (fastest, lowest quality)',
                        6: '6',
                        8: '8',
                        10: '10 (recommended)',
                        12: '12 (best, slowest)',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        onChanged((v) => v.copyWith(diffusionSteps: value));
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
                    const FieldLabel('Block time'),
                    StudioDropdown<int>(
                      value: voice.blockTimeMs,
                      items: const {
                        200: '200 ms (lower latency)',
                        300: '300 ms',
                        500: '500 ms (stable)',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        onChanged((v) => v.copyWith(blockTimeMs: value));
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  environment == null
                      ? 'Check that the interpreter can import Seed-VC '
                          'dependencies before starting a session.'
                      : environment!.summary,
                  style: TextStyle(
                    fontSize: 11,
                    color: environment == null
                        ? MoonlightPalette.textTertiary
                        : environment!.ready
                            ? MoonlightPalette.success
                            : MoonlightPalette.warning,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton(
                onPressed: checking ? null : onCheck,
                child: Text(checking ? 'Checking…' : 'Check environment'),
              ),
            ],
          ),
          if (environment != null)
            for (final detail in environment!.details) HintText('• $detail'),
        ],
      ),
    );
  }
}

class _MeanVc2Section extends StatelessWidget {
  final VoiceSettings voice;
  final bool checking;
  final MeanVc2EnvironmentResult? environment;
  final void Function(VoiceSettings Function(VoiceSettings)) onChanged;
  final VoidCallback onCheck;

  const _MeanVc2Section({
    required this.voice,
    required this.checking,
    required this.environment,
    required this.onChanged,
    required this.onCheck,
  });

  @override
  Widget build(BuildContext context) {
    return StudioPanel(
      padding: const EdgeInsets.all(14),
      color: MoonlightPalette.surfaceSunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'MeanVC2 runtime',
            subtitle: 'Your own MeanVC2 checkout, running on CPU. Not bundled '
                'with the app.',
            trailing: StatusPill(
              label: 'CPU only',
              color: MoonlightPalette.accentSecondary,
            ),
          ),
          const SizedBox(height: 10),
          const FieldLabel('MeanVC2 checkout'),
          TextFormField(
            initialValue: voice.meanvc2RepoPath,
            decoration: const InputDecoration(
              hintText: r'C:\models\MeanVC2 (contains runtime\run_rt.py)',
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(meanvc2RepoPath: value.trim()),
            ),
          ),
          const SizedBox(height: 10),
          const FieldLabel('Python interpreter'),
          TextFormField(
            initialValue: voice.meanvc2PythonExecutable,
            decoration: const InputDecoration(
              hintText:
                  'python (or the venv python.exe with MeanVC2 installed)',
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(meanvc2PythonExecutable: value.trim()),
            ),
          ),
          const SizedBox(height: 10),
          const FieldLabel('Model'),
          StudioDropdown<String>(
            value: voice.meanvc2Model,
            items: const {
              '120ms': '120 ms frame (default; lighter on CPU)',
              '40ms': '40 ms frame (lower latency, more CPU)',
            },
            onChanged: (value) {
              if (value == null) return;
              onChanged((v) => v.copyWith(meanvc2Model: value));
            },
          ),
          const SizedBox(height: 10),
          const HintText(
            'MeanVC2 is a separate Torch environment from Seed-VC. Download its '
            'checkpoints with `python initialization.py` in that checkout '
            'before starting. The reference recording above is used as the '
            'target voice; nothing is uploaded.',
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  environment == null
                      ? 'Check the checkout, model files and interpreter before '
                          'starting a session.'
                      : environment!.summary,
                  style: TextStyle(
                    fontSize: 11,
                    color: environment == null
                        ? MoonlightPalette.textTertiary
                        : environment!.ready
                            ? MoonlightPalette.success
                            : MoonlightPalette.warning,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton(
                onPressed: checking ? null : onCheck,
                child: Text(checking ? 'Checking…' : 'Check environment'),
              ),
            ],
          ),
          if (environment != null)
            for (final detail in environment!.details) HintText('• $detail'),
        ],
      ),
    );
  }
}

class _BeatriceSection extends StatelessWidget {
  final VoiceSettings voice;
  final bool checking;
  final BeatriceEnvironmentResult? environment;
  final void Function(VoiceSettings Function(VoiceSettings)) onChanged;
  final VoidCallback onCheck;

  const _BeatriceSection({
    required this.voice,
    required this.checking,
    required this.environment,
    required this.onChanged,
    required this.onCheck,
  });

  /// Dropdown label: voice name, curated gender when known, and the target's
  /// average pitch (same unit as "Your average pitch", so the gap between the
  /// two roughly is the pitch shift Beatrice will apply).
  static String _voiceLabel(BeatriceVoiceInfo item) {
    final curation = BeatriceVoiceCatalog.forVoice(item.name);
    final parts = <String>[item.name];
    final gender = curation?.gender;
  if (gender != null && gender != 'unknown') parts.add(gender);
    parts.add('avg ${item.averagePitch.toStringAsFixed(1)}');
    return '${parts.join(' · ')} (ID ${item.index})';
  }

  @override
  Widget build(BuildContext context) {
    final voices = environment?.voices ?? const <BeatriceVoiceInfo>[];
    final voiceItems = <int, String>{
      for (final item in voices) item.index: _voiceLabel(item),
    };
    if (!voiceItems.containsKey(voice.beatriceVoice)) {
      voiceItems[voice.beatriceVoice] = 'ID ${voice.beatriceVoice}';
    }
    var selectedName = '';
    for (final item in voices) {
      if (item.index == voice.beatriceVoice) selectedName = item.name;
    }
    final selectedCuration = BeatriceVoiceCatalog.forVoice(selectedName);
    final matches = voices
        .where((item) => item.index == voice.beatriceVoice)
        .toList();
    final targetVoice = matches.isEmpty ? null : matches.first;
    // Packs the switcher offers: managed installs plus the configured path.
    final packs = BeatriceEnvironmentProbe.discoverPacks(
      voice.beatriceModelPath,
    );
    final selectedPack =
        packs.any((pack) => pack.path == voice.beatriceModelPath.trim())
            ? voice.beatriceModelPath.trim()
            : (packs.isNotEmpty ? packs.first.path : voice.beatriceModelPath.trim());

    return StudioPanel(
      padding: const EdgeInsets.all(14),
      color: MoonlightPalette.surfaceSunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'Beatrice 2 runtime',
            subtitle: 'The official VST3 and a prepared model pack, hosted '
                'locally. Not bundled with the app.',
            trailing: StatusPill(
              label: 'LOCAL VST3',
              color: MoonlightPalette.accentSecondary,
            ),
          ),
          const SizedBox(height: 10),
          const FieldLabel('Beatrice VST3'),
          TextFormField(
            initialValue: voice.beatriceVstPath,
            decoration: const InputDecoration(
              hintText:
                  r'C:\VST3\Beatrice.vst3 (bundle or Contents\x86_64-win binary)',
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(beatriceVstPath: value.trim()),
            ),
          ),
          const SizedBox(height: 10),
            const FieldLabel('Model pack'),
            StudioDropdown<String>(
              value: selectedPack,
              items: {
                for (final pack in packs) pack.path: pack.label,
              },
              onChanged: (value) {
                if (value == null) return;
                onChanged((v) => v.copyWith(beatriceModelPath: value));
                onCheck();
              },
            ),
            const SizedBox(height: 4),
            const HintText(
              'Switch between every pack installed on this machine; '
              'the voice list reloads for the chosen pack.',
            ),
            const SizedBox(height: 10),
          const FieldLabel('Model pack TOML'),
          TextFormField(
            key: ValueKey(voice.beatriceModelPath),
            initialValue: voice.beatriceModelPath,
            decoration: InputDecoration(
              hintText: r'C:\VST3\models\beatrice_paraphernalia_*.toml',
              suffixIcon: IconButton(
                icon: const Icon(Icons.folder_open, size: 18),
                tooltip: 'Browse for a model pack TOML',
                onPressed: () async {
                  final result = await FilePicker.platform.pickFiles(
                    dialogTitle: 'Select the Beatrice model pack TOML',
                    type: FileType.custom,
                    allowedExtensions: const ['toml'],
                  );
                  final files = result?.files ?? const <PlatformFile>[];
                  if (files.isEmpty) return;
                  final path = files.first.path;
                  if (path != null) {
                    onChanged((v) => v.copyWith(beatriceModelPath: path));
                  }
                },
              ),
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(beatriceModelPath: value.trim()),
            ),
          ),
          const SizedBox(height: 4),
          const HintText(
            'Packs installed from the Models tab fill this in automatically. '
            'Community packs from the Beatrice 2 model distribution list '
            '(prj-beatrice.com) work too — browse to the .toml inside the '
            'pack folder.',
          ),
          const SizedBox(height: 10),
          const FieldLabel('Python interpreter'),
          TextFormField(
            initialValue: voice.beatricePythonExecutable,
            decoration: const InputDecoration(
              hintText: 'python (or the venv python.exe with pedalboard)',
            ),
            onChanged: (value) => onChanged(
              (v) => v.copyWith(beatricePythonExecutable: value.trim()),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Voice'),
                    StudioDropdown<int>(
                      value: voice.beatriceVoice,
                      items: voiceItems,
                      hint: 'Check the environment to list voices',
                      onChanged: (value) {
                        if (value == null) return;
                        final name = voices
                            .firstWhere(
                              (item) => item.index == value,
                              orElse: () => const BeatriceVoiceInfo(
                                index: -1,
                                name: '',
                                averagePitch: 0,
                              ),
                            )
                            .name;
                        final curation = BeatriceVoiceCatalog.forVoice(name);
                        onChanged((v) {
                          if (curation == null) {
                            return v.copyWith(beatriceVoice: value);
                          }
                          // Picking a known voice applies its curated
                          // starting point. The worker still computes the
                          // actual shift from the target's average pitch.
                          return v.copyWith(
                            beatriceVoice: value,
                            beatriceFormantShift:
                                curation.recommendedFormantShift,
                            beatricePitchOffset: curation.recommendedPitchOffset,
                          );
                        });
                      },
                    ),
                    if (selectedCuration != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: HintText(selectedCuration.note),
                    ),
                    if (targetVoice != null && voice.beatriceSourcePitch > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: HintText(
                        'Estimated pitch shift: '
                        '+${(targetVoice.averagePitch - voice.beatriceSourcePitch
                            + voice.beatricePitchOffset).toStringAsFixed(1)} st '
                        '(${targetVoice.name} avg '
                        '${targetVoice.averagePitch.toStringAsFixed(1)} - your pitch '
                        '${voice.beatriceSourcePitch.toStringAsFixed(1)}.',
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
                    const FieldLabel('Your average pitch'),
                    TextFormField(
                      key: ValueKey(voice.beatriceSourcePitch),
                      initialValue:
                          voice.beatriceSourcePitch.toStringAsFixed(1),
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: const InputDecoration(hintText: '52.0'),
                      onChanged: (value) {
                        final parsed = double.tryParse(value);
                        if (parsed == null) return;
                        onChanged(
                          (v) => v.copyWith(
                            beatriceSourcePitch: parsed.clamp(0.0, 128.0),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const HintText(
            'You only need to pick a voice — Beatrice computes the '
            'pitch shift from the target voice and your measured pitch '
            'by itself (shift = target − your pitch + offset), and your '
            'pitch is measured from the mic while a session runs. The '
            'formant, offset and gain controls below are optional '
            'fine-tuning; their defaults (0) are correct for most '
            'voices.',
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('Formant shift'),
                    StudioDropdown<double>(
                      value: voice.beatriceFormantShift,
                      items: {
                        -2.0: '-2.0 st',
                        -1.5: '-1.5 st',
                        -1.0: '-1.0 st',
                        -0.5: '-0.5 st',
                        0.0: '0 st',
                        0.5: '+0.5 st',
                        1.0: '+1.0 st',
                        1.5: '+1.5 st',
                        2.0: '+2.0 st',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        onChanged(
                          (v) => v.copyWith(beatriceFormantShift: value),
                        );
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
                    const FieldLabel('Pitch offset'),
                    StudioDropdown<double>(
                      value: voice.beatricePitchOffset,
                      items: {
                        -12.0: '-12 st',
                        -6.0: '-6 st',
                        -3.0: '-3 st',
                        0.0: '0 st',
                        3.0: '+3 st',
                        6.0: '+6 st',
                        12.0: '+12 st',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        onChanged(
                          (v) => v.copyWith(beatricePitchOffset: value),
                        );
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
                    const FieldLabel('Output gain'),
                    StudioDropdown<double>(
                      value: voice.beatriceOutputGainDb,
                      items: {
                        -12.0: '-12 dB',
                        -6.0: '-6 dB',
                        -3.0: '-3 dB',
                        0.0: '0 dB',
                        3.0: '+3 dB',
                        6.0: '+6 dB',
                      },
                      onChanged: (value) {
                        if (value == null) return;
                        onChanged(
                          (v) => v.copyWith(beatriceOutputGainDb: value),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const HintText(
            'Beatrice converts toward a voice already trained into the model '
            'pack, so it does not use a reference recording. Pitch shift is '
            'computed from the selected voice and your average pitch, matching '
            'the official VST GUI. Nothing is uploaded.',
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  environment == null
                      ? 'Check the VST, model pack and interpreter before '
                          'starting a session.'
                      : environment!.summary,
                  style: TextStyle(
                    fontSize: 11,
                    color: environment == null
                        ? MoonlightPalette.textTertiary
                        : environment!.ready
                            ? MoonlightPalette.success
                            : MoonlightPalette.warning,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton(
                onPressed: checking ? null : onCheck,
                child: Text(checking ? 'Checking…' : 'Check environment'),
              ),
            ],
          ),
          if (environment != null)
            for (final detail in environment!.details) HintText('• $detail'),
        ],
      ),
    );
  }
}

class _EffectsSection extends StatelessWidget {
  final String effect;
  final ValueChanged<String> onChanged;

  const _EffectsSection({required this.effect, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return StudioPanel(
      padding: const EdgeInsets.all(14),
      color: MoonlightPalette.surfaceSunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'DSP voice effect',
            subtitle: 'Runs in Dart, instantly. This is an effect, not an AI '
                'voice clone.',
          ),
          const SizedBox(height: 10),
          StudioDropdown<String>(
            value: effect,
            items: voiceEffectLabels,
            onChanged: (value) {
              if (value != null) onChanged(value);
            },
          ),
          if (effect != 'none')
            HintText(
              'Effect: ${voiceEffectLabel(effect)}. '
              'Only effects implemented by the local DSP engine are listed. '
              'Rain, crowd, and wind are synthesised ambience mixed under '
              'your voice; they do not change how you sound.',
            ),
        ],
      ),
    );
  }
}

class _ProfileSection extends StatelessWidget {
  final List<VoiceProfileRecord> profiles;
  final String? activeReference;
  final TextEditingController nameController;
  final VoidCallback onSave;
  final ValueChanged<VoiceProfileRecord> onUse;
  final ValueChanged<VoiceProfileRecord> onDelete;

  const _ProfileSection({
    required this.profiles,
    required this.activeReference,
    required this.nameController,
    required this.onSave,
    required this.onUse,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    return StudioPanel(
      padding: const EdgeInsets.all(14),
      color: MoonlightPalette.surfaceSunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            'Voice profiles',
            subtitle: 'Saved pointers to local recordings. No audio is copied.',
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: nameController,
                  decoration: const InputDecoration(
                    hintText: 'Profile name (optional)',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: onSave,
                child: const Text('Save profile'),
              ),
            ],
          ),
          if (profiles.isEmpty)
            const HintText('No profiles saved yet.')
          else
            for (final profile in profiles)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    Icon(
                      profile.referencePath == activeReference
                          ? Icons.check_circle_outline
                          : Icons.record_voice_over_outlined,
                      size: 15,
                      color: profile.referencePath == activeReference
                          ? MoonlightPalette.success
                          : MoonlightPalette.textTertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            profile.name,
                            style: const TextStyle(fontSize: 12),
                          ),
                          Text(
                            profile.referencePath,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10,
                              color: MoonlightPalette.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: () => onUse(profile),
                      child: const Text('Use'),
                    ),
                    IconButton(
                      tooltip: 'Delete profile',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.delete_outline, size: 16),
                      onPressed: () => onDelete(profile),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}
