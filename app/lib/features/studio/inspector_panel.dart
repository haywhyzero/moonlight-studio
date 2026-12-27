import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/settings/app_settings.dart';
import '../../app/settings/settings_providers.dart';
import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import '../../domain/models/joyai_config.dart';
import '../../domain/models/joyai_state.dart';
import '../../infrastructure/joyai/joyai_health_probe.dart';
import '../../engines/avatar/joyai/joyai_avatar_engine.dart';
import '../voice/voice_effect_labels.dart';
import '../voice/voice_studio_dialog.dart';
import 'prompt_presets.dart';
import 'studio_providers.dart';

/// Right-hand inspector: transformation engine, reference image, cloud prompt,
/// and voice entry point. Only controls the selected engine actually supports
/// are shown.
class InspectorPanel extends ConsumerWidget {
  const InspectorPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appSettingsProvider);
    final registry = ref.watch(engineRegistryProvider);
    final status = ref.watch(studioStatusProvider);
    final locked = status.isActive;

    final engines = registry.avatarEngines
        .where((engine) =>
            engine.id == 'mock_avatar' || !engine.id.startsWith('mock_'))
        .toList();
    final engine = registry.getAvatarEngine(
      settings.video.avatarEngineId ?? 'mock_avatar',
    );
    final isCloud = isCloudAvatarEngine(engine?.id);
    final isMirror = engine?.id == JoyAiAvatarEngine.mirrorEngineId;

    void update(AppSettings Function(AppSettings current) change) {
      ref.read(appSettingsProvider.notifier).update(change);
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: MoonlightSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StudioPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SectionHeader(
                  'Transformation',
                  subtitle: 'Applied on the next Start.',
                  trailing: locked
                      ? const StatusPill(
                          label: 'LOCKED',
                          color: MoonlightPalette.textTertiary,
                        )
                      : null,
                ),
                const SizedBox(height: MoonlightSpacing.sm),
                StudioDropdown<String>(
                  value: engine?.id,
                  items: {
                    for (final item in engines) item.id: item.name,
                  },
                  onChanged: locked
                      ? null
                      : (id) {
                          if (id == null) return;
                          update((s) => s.copyWith(
                                video: s.video.copyWith(avatarEngineId: id),
                              ));
                        },
                ),
                if (engine != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _engineDescription(engine.id),
                    style: const TextStyle(
                      fontSize: 11,
                      height: 1.45,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ],
                const SizedBox(height: MoonlightSpacing.md),
                if (!isMirror) ...[
                  FieldLabel(
                    engine?.capabilities.supportsIdentitySwap == true
                        ? 'Identity reference'
                        : 'Reference image',
                    hint: 'PNG, JPEG or WebP',
                  ),
                  _ReferenceImage(
                    path: settings.video.referenceImagePath,
                    enabled: !locked,
                    onPick: () async {
                      final result = await FilePicker.platform.pickFiles(
                        type: FileType.custom,
                        allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
                      );
                      final path = result?.files.single.path;
                      if (path == null) return;
                      update((s) => s.copyWith(
                            video: s.video.copyWith(referenceImagePath: path),
                          ));
                    },
                    onRemove: () => update((s) => s.copyWith(
                          video: s.video.copyWith(clearReferenceImage: true),
                        )),
                  ),
                ],
              ],
            ),
          ),
          if (isCloud) ...[
            const SizedBox(height: MoonlightSpacing.sm),
            _CloudInspector(
              key: ValueKey(isMirror),
              locked: locked,
              mirror: isMirror,
            ),
          ],
          const SizedBox(height: MoonlightSpacing.sm),
          StudioPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SectionHeader('Voice', subtitle: _voiceSummary(settings.voice)),
                const SizedBox(height: MoonlightSpacing.sm),
                OutlinedButton.icon(
                  onPressed: () => showVoiceStudioDialog(context),
                  icon: const Icon(Icons.graphic_eq, size: 16),
                  label: const Text('Open Voice Studio'),
                ),
                const SizedBox(height: 6),
                if (settings.voice.mode == VoiceMode.effects)
                  const HintText(
                    'DSP effects are not voice cloning. No AI model runs in '
                    'this mode.',
                  ),
                if (settings.voice.mode == VoiceMode.seedVc)
                  const HintText(
                    'Seed-VC converts your voice locally. It requires the '
                    'separate Seed-VC environment documented in docs/.',
                  ),
                if (settings.voice.mode == VoiceMode.meanVc2)
                  const HintText(
                    'MeanVC2 converts your voice locally on the CPU. It is not '
                    'bundled; point it at your own MeanVC2 checkout in Voice '
                    'Studio.',
                  ),
                if (settings.voice.mode == VoiceMode.beatrice)
                  const HintText(
                    'Beatrice 2 hosts the official VST3 locally with a prepared '
                    'model pack. It is not bundled and needs no reference '
                    'recording.',
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _voiceSummary(VoiceSettings voice) => switch (voice.mode) {
        VoiceMode.original => 'Original voice · passthrough',
        VoiceMode.seedVc => 'Seed-VC · AI voice conversion',
        VoiceMode.meanVc2 => 'MeanVC2 · zero-shot conversion (CPU)',
        VoiceMode.beatrice => 'Beatrice 2 · prepared model (VST3)',
        VoiceMode.effects => 'DSP effect · ${voiceEffectLabel(voice.effect)}',
      };

  static String _engineDescription(String id) => switch (id) {
        'mock_avatar' =>
          'Camera passthrough. No model runs; the preview shows your webcam.',
        'liveportrait' =>
          'Portrait reenactment. Experimental and far slower than real time on '
              'weak hardware.',
        'inswapper_onnx' =>
          'Swaps the largest face onto your reference face. Local ONNX '
              'inference; slow on CPU.',
        'joyai_cloud' =>
          'Sends frames to a JoyAI-Video-Edit server over WebSocket. Explicit '
              'consent is required before any frame leaves this machine.',
        'instant_mirror' =>
          'Restyles the whole frame from your prompt (StreamDiffusionV2) over '
              'the shared cloud WebSocket. No reference image is used.',
        _ => 'Engine settings apply on the next Start.',
      };
}

class _ReferenceImage extends StatelessWidget {
  final String? path;
  final bool enabled;
  final VoidCallback onPick;
  final VoidCallback onRemove;

  const _ReferenceImage({
    required this.path,
    required this.enabled,
    required this.onPick,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    if (path == null) {
      return InkWell(
        onTap: enabled ? onPick : null,
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        child: Container(
          height: 96,
          decoration: BoxDecoration(
            color: MoonlightPalette.surfaceSunken,
            borderRadius: BorderRadius.circular(MoonlightRadius.medium),
            border: Border.all(color: MoonlightPalette.border),
          ),
          child: const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.add_photo_alternate_outlined,
                    size: 22, color: MoonlightPalette.textTertiary),
                SizedBox(height: 6),
                Text(
                  'Choose image',
                  style: TextStyle(
                    fontSize: 12,
                    color: MoonlightPalette.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(MoonlightRadius.medium),
          child: Container(
            height: 132,
            color: MoonlightPalette.surfaceSunken,
            child: Image.file(
              File(path!),
              fit: BoxFit.cover,
              errorBuilder: (context, error, stackTrace) => const Center(
                child: Icon(Icons.broken_image_outlined,
                    color: MoonlightPalette.textTertiary),
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                path!.split(RegExp(r'[\\/]')).last,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11,
                  color: MoonlightPalette.textSecondary,
                ),
              ),
            ),
            if (enabled) ...[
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
          ],
        ),
      ],
    );
  }
}

class _CloudInspector extends ConsumerStatefulWidget {
  final bool locked;

  /// True renders the Instant Mirror variant (own prompt + style presets,
  /// no reference image, no face gate / prompt enhancement).
  final bool mirror;

  const _CloudInspector({
    super.key,
    required this.locked,
    required this.mirror,
  });

  @override
  ConsumerState<_CloudInspector> createState() => _CloudInspectorState();
}

class _CloudInspectorState extends ConsumerState<_CloudInspector> {
  final _promptController = TextEditingController();
  bool _promptInitialized = false;
  bool _testing = false;
  JoyAiHealthResult? _testResult;

  static const _mirrorCons =
      'Instant Mirror restyles your camera from the prompt '
      '(StreamDiffusionV2). Output is ~15\u201318 fps at 832\u00d7480 and '
      'stylised, not identity-grade or photoreal.\n'
      'Your avatar reference image is not used by Instant Mirror.\n'
      'Still cloud, not a local mirror: ~0.55\u20130.65 s end-to-end.\n'
      'One engine runs on the server at a time.';

  @override
  void dispose() {
    _promptController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appSettingsProvider);
    final engine = widget.mirror
        ? ref.watch(mirrorEngineProvider)
        : ref.watch(joyaiEngineProvider);
    final status = (widget.mirror
                ? ref.watch(mirrorStatusProvider)
                : ref.watch(joyaiStatusProvider))
            .asData
            ?.value ??
        engine?.status ??
        JoyAiStatus.initial;
    final config = ref.watch(joyaiConfigProvider);
    final cloud = settings.cloud;

    if (!_promptInitialized) {
      _promptController.text =
          widget.mirror ? cloud.mirrorPrompt : cloud.prompt;
      if (widget.mirror && cloud.mirrorPrompt.trim().isEmpty) {
        // Auto-fill the first style preset so Start works immediately.
        _promptController.text = kMirrorPromptPresets.first.text;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ref.read(appSettingsProvider.notifier).update((s) => s.copyWith(
              cloud: s.cloud
                  .copyWith(mirrorPrompt: kMirrorPromptPresets.first.text)));
        });
      }
      _promptInitialized = true;
    }

    final (color, label) = _statusStyle(status, cloud);

    return StudioPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            widget.mirror
                ? 'Cloud \u00b7 Instant Mirror'
                : 'Cloud \u00b7 JoyAI',
            subtitle: cloud.resolvedServerUrl.trim().isEmpty
                ? 'No server configured'
                : cloud.resolvedServerUrl,
            trailing: StatusPill(label: label, color: color),
          ),
          const SizedBox(height: MoonlightSpacing.sm),
          if (!cloud.isConfigured && !cloud.mockMode)
            const InlineNotice(
              message: 'This build has no built-in cloud origin. The local '
                  'engines stay fully usable without it.',
              color: MoonlightPalette.warning,
              icon: Icons.cloud_off_outlined,
            )
          else if (cloud.mockMode)
            const InlineNotice(
              message:
                  'Mock mode: handshake and UI states only. No video is sent '
                  'and no inference is performed.',
              color: MoonlightPalette.warning,
              icon: Icons.science_outlined,
            )
          else ...[
            if (widget.mirror) ...[
              const InlineNotice(
                message: _mirrorCons,
                color: MoonlightPalette.warning,
                icon: Icons.speed_outlined,
              ),
              const SizedBox(height: MoonlightSpacing.sm),
            ],
            const FieldLabel('Transformation prompt'),
            TextField(
              controller: _promptController,
              minLines: 2,
              maxLines: 4,
              enabled: !widget.locked,
              decoration: InputDecoration(
                hintText: widget.mirror
                    ? 'Describe the overall look, e.g. "oil painting, warm '
                        'palette".'
                    : 'Describe the look you want, e.g. "clean studio '
                        'lighting, warm cinematic grade".',
              ),
              onChanged: (value) => ref
                  .read(appSettingsProvider.notifier)
                  .update((s) => s.copyWith(
                        cloud: widget.mirror
                            ? s.cloud.copyWith(mirrorPrompt: value)
                            : s.cloud.copyWith(prompt: value),
                      )),
            ),
            if (_promptController.text.trim().isEmpty)
              const HintText(
                'A prompt is required. The server also accepts an empty prompt '
                'but the result is unpredictable, so the Studio blocks Start.',
                color: MoonlightPalette.textTertiary,
              ),
            const SizedBox(height: MoonlightSpacing.sm),
            FieldLabel(widget.mirror ? 'Style presets' : 'Presets'),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final preset
                    in widget.mirror ? kMirrorPromptPresets : kPromptPresets)
                  ActionChip(
                    avatar: !widget.mirror && preset.referenceAware
                        ? const Icon(Icons.person_outline, size: 14)
                        : null,
                    label:
                        Text(preset.name, style: const TextStyle(fontSize: 11)),
                    onPressed: widget.locked
                        ? null
                        : () {
                            _promptController.text = preset.text;
                            ref
                                .read(appSettingsProvider.notifier)
                                .update((s) => s.copyWith(
                                      cloud: widget.mirror
                                          ? s.cloud.copyWith(
                                              mirrorPrompt: preset.text)
                                          : s.cloud
                                              .copyWith(prompt: preset.text),
                                    ));
                            setState(() {});
                          },
                  ),
              ],
            ),
            HintText(
              widget.mirror
                  ? 'Presets restyle the whole frame; Instant Mirror keeps no '
                      'identity or reference image.'
                  : 'Presets describe the target look; JoyAI keeps your motion '
                      'and framing. Presets with a person icon pair with a '
                      'reference image (identity transfer).',
              color: MoonlightPalette.textTertiary,
            ),
            if (!widget.mirror) ...[
              const SizedBox(height: MoonlightSpacing.sm),
              const FieldLabel('Face detection'),
              StudioDropdown<String>(
                value: cloud.detectionMode,
                items: const {
                  'off': 'Off (fastest)',
                  'near': 'Near (recommended)',
                  'full': 'Full',
                },
                onChanged: widget.locked
                    ? null
                    : (value) {
                        if (value == null) return;
                        ref.read(appSettingsProvider.notifier).update((s) =>
                            s.copyWith(
                                cloud: s.cloud.copyWith(detectionMode: value)));
                      },
              ),
              SettingSwitchRow(
                title: 'Prompt enhancement',
                subtitle:
                    'Runs the server-side Qwen prompt enhancer. Disabled on '
                    'the RTX 5090 profile because it costs VRAM.',
                value: cloud.promptEnhancement,
                onChanged: widget.locked
                    ? null
                    : (value) => ref.read(appSettingsProvider.notifier).update(
                        (s) => s.copyWith(
                            cloud: s.cloud.copyWith(promptEnhancement: value))),
              ),
            ],
            const SizedBox(height: MoonlightSpacing.sm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed:
                        _testing || widget.locked ? null : () => _test(config),
                    icon: _testing
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.network_check, size: 16),
                    label: Text(_testing ? 'Testing\u2026' : 'Test connection'),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: status.state == JoyAiState.disconnected ||
                          status.state == JoyAiState.error
                      ? () => ref
                          .read(studioControllerProvider.notifier)
                          .reconnectCloud()
                      : null,
                  child: const Text('Reconnect'),
                ),
              ],
            ),
            if (_testResult != null) ...[
              const SizedBox(height: 8),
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
            const SizedBox(height: MoonlightSpacing.sm),
            KeyValueRow('Sent', '${status.sentFrames} frames'),
            KeyValueRow('Received', '${status.receivedFrames} frames'),
            KeyValueRow('Dropped', '${status.droppedFrames} frames'),
            if (status.latencyMs != null)
              KeyValueRow('Glass-to-glass', '${status.latencyMs} ms'),
            if (status.detail != null) HintText(status.detail!),
          ],
        ],
      ),
    );
  }

  Future<void> _test(JoyAiConfig config) async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final result = await JoyAiConnectionProbe().test(config);
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = result;
    });
  }

  static (Color, String) _statusStyle(
    JoyAiStatus status,
    CloudSettings cloud,
  ) {
    if (cloud.mockMode) {
      return (MoonlightPalette.warning, 'MOCK');
    }
    return switch (status.state) {
      JoyAiState.unconfigured => (
          MoonlightPalette.textTertiary,
          'NOT CONFIGURED'
        ),
      JoyAiState.idle => (MoonlightPalette.textSecondary, 'IDLE'),
      JoyAiState.initializing => (MoonlightPalette.warning, 'INITIALIZING'),
      JoyAiState.ready => (MoonlightPalette.success, 'READY'),
      JoyAiState.connecting => (MoonlightPalette.warning, 'CONNECTING'),
      JoyAiState.processing => (MoonlightPalette.success, 'PROCESSING'),
      JoyAiState.stopping => (MoonlightPalette.warning, 'STOPPING'),
      JoyAiState.disconnected => (MoonlightPalette.warning, 'DISCONNECTED'),
      JoyAiState.error => (MoonlightPalette.danger, 'ERROR'),
      JoyAiState.mock => (MoonlightPalette.warning, 'MOCK'),
    };
  }
}
