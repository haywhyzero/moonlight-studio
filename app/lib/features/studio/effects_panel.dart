import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import '../../app/theme/moonlight_theme.dart';
import '../../domain/pipeline/pipeline_config.dart';
import '../voice/voice_effect_labels.dart';
import 'studio_providers.dart';

/// Right-hand panel: choose which engines run, and configure them.
///
/// The dropdowns are populated from the EngineRegistry — registering a new
/// engine in bootstrap.dart makes it appear here with no UI change. The
/// mock_* engines are hidden: they exist for tests/dev only.
///
/// Settings are locked while the studio is running, because engines are
/// initialized at Start (that's when Python workers spawn and voice models
/// load) — changing them mid-run would silently do nothing.
class EffectsPanel extends ConsumerWidget {
  const EffectsPanel({super.key});

  static const _providerLabels = {
    'auto': 'ONNX provider: Auto (DirectML, CPU fallback)',
    'dml': 'ONNX provider: DirectML only',
    'cpu': 'ONNX provider: CPU only',
  };

  static bool _isReal(String id) => !id.startsWith('mock_');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final registry = ref.watch(engineRegistryProvider);
    final config = ref.watch(pipelineConfigProvider);
    final status = ref.watch(studioStatusProvider);
    final locked = status.isActive;

    void update(PipelineConfig Function(PipelineConfig) change) {
      final notifier = ref.read(pipelineConfigProvider.notifier);
      notifier.state = change(notifier.state);
    }

    final avatarEngines = registry.avatarEngines
        .where((e) => e.id == 'mock_avatar' || _isReal(e.id))
        .toList();
    final lipSyncEngines =
        registry.lipSyncEngines.where((e) => _isReal(e.id)).toList();
    final voiceEngines =
        registry.voiceEngines.where((e) => _isReal(e.id)).toList();

    final selectedAvatar = registry.getAvatarEngine(config.avatarEngineId);
    final selectedLipSync = config.lipSyncEngineId == null
        ? null
        : registry.getLipSyncEngine(config.lipSyncEngineId!);
    final selectedVoice = registry.getVoiceEngine(config.voiceEngineId);
    final voiceSettings =
        config.engineSettings[config.voiceEngineId] ?? const {};
    final avatarSettings =
        config.engineSettings[config.avatarEngineId] ?? const {};
    final motionSettings =
        config.engineSettings[config.motionTrackerId] ?? const {};
    final avatarRecommendedFps =
        selectedAvatar?.capabilities.recommendedFps ?? 30;

    String? avatarHint() {
      if (selectedAvatar == null) return null;
      if (selectedAvatar.capabilities.supportsIdentitySwap) {
        return 'Swaps the largest detected face in the camera frame with the '
            'face in your selected reference image while leaving the camera '
            'background in place. The local weights in models/faceswap are '
            'preconfigured; use the file rows below only to choose alternatives. '
            'No models are downloaded automatically. '
            'Measured 10.5 s per frame on the Intel HD 515 dev laptop (CPU was '
            '5.4x slower), so the engine is the bottleneck and the frame cap '
            'mostly stops queueing there; provider speed is model-specific on '
            'other GPUs. Check model licenses before use or '
            'redistribution.';
      }
      if (selectedAvatar.capabilities.supportsMotionTransfer &&
          !selectedAvatar.capabilities.supportsRealtime) {
        return 'Animates your uploaded portrait with the head movement and '
            'expression from the camera, then composites the generated face '
            'onto the live camera frame, keeping your real background. This is '
            'portrait reenactment, not identity swapping. It is experimental '
            'and far slower than real time on the tested Intel HD Graphics 515 '
            '(about 50 s per frame).';
      }
      if (!selectedAvatar.capabilities.supportsMotionTransfer) {
        return 'Avatar motion transfer is unavailable for this engine.';
      }
      return null;
    }

    String? lipSyncHint() {
      if (selectedLipSync == null) return null;
      return 'Lip-sync inference is not implemented for this engine yet.';
    }

    return Card(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionLabel('MOTION'),
            const Text(
              'ONNX face tracking uses DirectML where supported and retries on CPU. CPU fallback may be too slow for real-time use. LivePortrait is experimental portrait reenactment, not identity face swapping.',
              style: TextStyle(fontSize: 12, color: MoonlightPalette.warning),
            ),
            if (config.motionTrackerId == 'onnx_face_tracker') ...[
              const SizedBox(height: 8),
              _EngineDropdown<String>(
                value: (motionSettings['onnxProvider'] as String?) ?? 'auto',
                items: _providerLabels,
                enabled: !locked,
                onChanged: (v) => update((c) =>
                    c.withSetting(config.motionTrackerId, 'onnxProvider', v)),
              ),
            ],
            const SizedBox(height: 20),

            const _SectionLabel('AVATAR ENGINE'),
            _EngineDropdown<String>(
              value: avatarEngines.any((e) => e.id == config.avatarEngineId)
                  ? config.avatarEngineId
                  : null,
              items: {for (final e in avatarEngines) e.id: e.name},
              enabled: !locked,
              onChanged: (id) => update((c) => c.copyWith(avatarEngineId: id)),
            ),
            if (selectedAvatar != null) _Hint(avatarHint()),
            if (_isReal(config.avatarEngineId)) ...[
              const SizedBox(height: 8),
              _EngineDropdown<int>(
                value: (avatarSettings['frameRateCap'] as int?) ?? -1,
                items: {
                  -1: 'Frame rate cap: Auto ($avatarRecommendedFps fps)',
                  2: 'Frame rate cap: 2 fps',
                  5: 'Frame rate cap: 5 fps',
                  10: 'Frame rate cap: 10 fps',
                  15: 'Frame rate cap: 15 fps',
                  24: 'Frame rate cap: 24 fps',
                  30: 'Frame rate cap: 30 fps',
                  0: 'Frame rate cap: Unlimited',
                },
                enabled: !locked,
                onChanged: (v) => update((c) => v == -1
                    ? c.withoutSetting(config.avatarEngineId, 'frameRateCap')
                    : c.withSetting(config.avatarEngineId, 'frameRateCap', v)),
              ),
              const SizedBox(height: 8),
              _EngineDropdown<String>(
                value: (avatarSettings['onnxProvider'] as String?) ?? 'auto',
                items: _providerLabels,
                enabled: !locked,
                onChanged: (v) => update((c) =>
                    c.withSetting(config.avatarEngineId, 'onnxProvider', v)),
              ),
              const _Hint(
                'Frames arriving faster than the cap are dropped before '
                'inference, so the number in the performance panel stays '
                'honest. Provider changes apply on the next Start.',
              ),
            ],
            if (selectedAvatar?.capabilities.supportsIdentitySwap ?? false) ...[
              const SizedBox(height: 10),
              _FilePickerRow(
                label: 'Face-swap model (.onnx)',
                path: avatarSettings['swapperModelPath'] as String?,
                enabled: !locked,
                onPick: () async {
                  final result = await FilePicker.platform.pickFiles(
                    type: FileType.custom,
                    allowedExtensions: ['onnx'],
                  );
                  final path = result?.files.single.path;
                  if (path != null) {
                    update((c) => c.withSetting(
                        config.avatarEngineId, 'swapperModelPath', path));
                  }
                },
              ),
              const SizedBox(height: 8),
              _FilePickerRow(
                label: 'Face-recognition model (.onnx)',
                path: avatarSettings['recognitionModelPath'] as String?,
                enabled: !locked,
                onPick: () async {
                  final result = await FilePicker.platform.pickFiles(
                    type: FileType.custom,
                    allowedExtensions: ['onnx'],
                  );
                  final path = result?.files.single.path;
                  if (path != null) {
                    update((c) => c.withSetting(
                        config.avatarEngineId, 'recognitionModelPath', path));
                  }
                },
              ),
            ],
            const SizedBox(height: 20),

            const _SectionLabel('LIP SYNC'),
            _EngineDropdown<String?>(
              value: config.lipSyncEngineId,
              items: {
                null: 'None',
                for (final e in lipSyncEngines) e.id: e.name,
              },
              enabled: !locked,
              onChanged: (id) => update((c) => id == null
                  ? c.copyWith(clearLipSync: true)
                  : c.copyWith(lipSyncEngineId: id)),
            ),
            if (selectedLipSync != null) _Hint(lipSyncHint()),
            const SizedBox(height: 20),

            const _SectionLabel('VOICE'),
            _EngineDropdown<String>(
              value: voiceEngines.any((e) => e.id == config.voiceEngineId)
                  ? config.voiceEngineId
                  : null,
              items: {for (final e in voiceEngines) e.id: e.name},
              enabled: !locked,
              onChanged: (id) => update((c) => c.copyWith(voiceEngineId: id)),
            ),
            const SizedBox(height: 10),

            // Engine-specific settings. This is the one place the UI has to
            // know about individual engines, since settings are by nature
            // per-engine.
            if (config.voiceEngineId == 'realtime_effects') ...[
              const Text('Voice Effects',
                  style: TextStyle(
                      fontSize: 12, color: MoonlightPalette.textSecondary)),
              const SizedBox(height: 4),
              _EngineDropdown<String>(
                value: (voiceSettings['effect'] as String?) ?? 'none',
                items: voiceEffectLabels,
                enabled: !locked,
                onChanged: (v) => update(
                    (c) => c.withSetting('realtime_effects', 'effect', v)),
              ),
              const _Hint(
                  'Applies lightweight DSP effects to the microphone. Rain, '
                  'crowd, and wind add synthesised ambience under your voice; '
                  'they are not voice clones.'),
            ],

            if (selectedVoice != null &&
                selectedVoice.capabilities.requiresReferenceAudio) ...[
              _FilePickerRow(
                label: 'Voice model (.pth)',
                path: voiceSettings['pthPath'] as String?,
                enabled: !locked,
                onPick: () async {
                  final r = await FilePicker.platform.pickFiles(
                    type: FileType.custom,
                    allowedExtensions: ['pth'],
                  );
                  final p = r?.files.single.path;
                  if (p != null) {
                    update((c) =>
                        c.withSetting(config.voiceEngineId, 'pthPath', p));
                  }
                },
              ),
              const SizedBox(height: 8),
              _FilePickerRow(
                label: 'Index (.index, optional)',
                path: voiceSettings['indexPath'] as String?,
                enabled: !locked,
                onPick: () async {
                  final r = await FilePicker.platform.pickFiles(
                    type: FileType.custom,
                    allowedExtensions: ['index'],
                  );
                  final p = r?.files.single.path;
                  if (p != null) {
                    update((c) =>
                        c.withSetting(config.voiceEngineId, 'indexPath', p));
                  }
                },
              ),
              const _Hint(
                'A voice model is a TRAINED file for one target voice — you '
                'can\'t clone from a single sample. See docs/engine-evaluation.md '
                'for how to get or train one.',
              ),
            ],

            if (locked) ...[
              const SizedBox(height: 16),
              const _Hint('Settings are locked while the studio is running.'),
            ],
          ],
        ),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel(this.text);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text,
            style: const TextStyle(
                fontSize: 12,
                letterSpacing: 1.2,
                color: MoonlightPalette.textSecondary)),
      );
}

class _Hint extends StatelessWidget {
  final String? text;
  const _Hint(this.text);
  @override
  Widget build(BuildContext context) => text == null
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(text!,
              style: const TextStyle(
                  fontSize: 11, color: MoonlightPalette.textSecondary)),
        );
}

class _EngineDropdown<T> extends StatelessWidget {
  final T? value;
  final Map<T, String> items;
  final bool enabled;
  final ValueChanged<T> onChanged;

  const _EngineDropdown({
    required this.value,
    required this.items,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      decoration: BoxDecoration(
        color: MoonlightPalette.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: MoonlightPalette.border),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          isExpanded: true,
          value: items.containsKey(value) ? value : null,
          hint: Text(items[null] ?? 'Select',
              style: const TextStyle(
                  fontSize: 13, color: MoonlightPalette.textPrimary)),
          dropdownColor: MoonlightPalette.surfaceRaised,
          style: const TextStyle(
              fontSize: 13, color: MoonlightPalette.textPrimary),
          items: [
            for (final e in items.entries)
              DropdownMenuItem<T>(
                  value: e.key,
                  child: Text(e.value, overflow: TextOverflow.ellipsis)),
          ],
          onChanged: enabled ? (v) => onChanged(v as T) : null,
        ),
      ),
    );
  }
}

class _FilePickerRow extends StatelessWidget {
  final String label;
  final String? path;
  final bool enabled;
  final VoidCallback onPick;

  const _FilePickerRow({
    required this.label,
    required this.path,
    required this.enabled,
    required this.onPick,
  });

  @override
  Widget build(BuildContext context) {
    final fileName = path?.split(RegExp(r'[\\/]')).last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label,
            style: const TextStyle(
                fontSize: 12, color: MoonlightPalette.textSecondary)),
        const SizedBox(height: 4),
        InkWell(
          onTap: enabled ? onPick : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: MoonlightPalette.surface,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: MoonlightPalette.border),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    fileName ?? 'Choose file…',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: fileName == null
                          ? MoonlightPalette.textSecondary
                          : MoonlightPalette.textPrimary,
                    ),
                  ),
                ),
                const Icon(Icons.folder_open,
                    size: 18, color: MoonlightPalette.textSecondary),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
