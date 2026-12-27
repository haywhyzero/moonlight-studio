import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/branding.dart';
import '../../app/settings/app_settings.dart';
import '../../app/settings/settings_providers.dart';
import '../../app/shell/app_shell.dart';
import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import '../../core/logging/session_log.dart';
import '../../core/performance/metrics_collector.dart';
import '../../domain/pipeline/pipeline_health.dart';
import '../../infrastructure/audio/audio_source.dart';
import '../../infrastructure/camera/camera_source.dart';
import '../voice/voice_studio_dialog.dart';
import 'branded_loading_overlay.dart';
import 'inspector_panel.dart';
import 'raw_frame_preview.dart';
import 'studio_providers.dart';

/// The Studio page: sources, live preview, inspector, and session controls.
///
/// Layout adapts to the window: the inspector becomes a modal sheet below
/// 1180 px so the preview never collapses to nothing.
class StudioScreen extends ConsumerStatefulWidget {
  const StudioScreen({super.key});

  @override
  ConsumerState<StudioScreen> createState() => _StudioScreenState();
}

class _StudioScreenState extends ConsumerState<StudioScreen> {
  bool _seededDevices = false;
  bool _dismissedError = false;
  String? _lastError;

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(appSettingsProvider);
    final snapshot = ref.watch(studioControllerProvider);
    final status = snapshot.status;

    // A new error must be visible even if the previous one was dismissed.
    if (snapshot.error != _lastError) {
      _lastError = snapshot.error;
      _dismissedError = false;
    }

    _seedDevicesIfNeeded(settings);

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1180;
        final medium = constraints.maxWidth >= 900;
        return Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _Header(
                          status: status,
                          onOpenInspector:
                              wide ? null : () => _showInspectorSheet(context),
                        ),
                        const SizedBox(height: MoonlightSpacing.md),
                        if (snapshot.error != null && !_dismissedError)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: InlineNotice(
                              message: snapshot.error!,
                              color: MoonlightPalette.danger,
                              icon: Icons.error_outline,
                              action: IconButton(
                                tooltip: 'Dismiss',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.close, size: 16),
                                onPressed: () => setState(
                                  () => _dismissedError = true,
                                ),
                              ),
                            ),
                          ),
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (medium) ...[
                                SizedBox(
                                  width: wide ? 286 : 264,
                                  child: _SourcesPanel(
                                    enabled: !status.isActive,
                                    onCameraChanged: (camera) =>
                                        _persistCamera(camera),
                                    onMicrophoneChanged: (mic) =>
                                        _persistMicrophone(mic),
                                  ),
                                ),
                                const SizedBox(width: MoonlightSpacing.sm),
                              ],
                              Expanded(
                                child: _PreviewPanel(settings: settings),
                              ),
                              if (wide) ...[
                                const SizedBox(width: MoonlightSpacing.sm),
                                const SizedBox(
                                  width: 316,
                                  child: InspectorPanel(),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: MoonlightSpacing.sm),
                      ],
                    ),
                  ),
                ),
                const _TransportBar(),
              ],
            ),
            if (status == StudioStatus.initializing)
              BrandedLoadingOverlay(
                message: snapshot.stage.isEmpty
                    ? 'Initializing engines…'
                    : snapshot.stage,
                logoAssetPath: BrandingAssets.mark,
                progress: settings.general.reduceMotion ? 1 : null,
              ),
            if (status == StudioStatus.stopping)
              const BrandedLoadingOverlay(message: 'Stopping studio…'),
          ],
        );
      },
    );
  }

  void _seedDevicesIfNeeded(AppSettings settings) {
    if (_seededDevices) return;
    final cameras = ref.watch(cameraDevicesProvider).asData?.value;
    final microphones = ref.watch(audioDevicesProvider).asData?.value;
    if ((cameras == null || cameras.isEmpty) &&
        (microphones == null || microphones.isEmpty)) {
      return;
    }
    _seededDevices = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final camera = _pickCamera(
        cameras ?? const [],
        settings.general.restoreLastSession ? settings.video.cameraId : null,
      );
      if (camera != null && ref.read(selectedCameraProvider) == null) {
        ref.read(selectedCameraProvider.notifier).state = camera;
      }
      final mic = _pickMicrophone(
        microphones ?? const [],
        settings.general.restoreLastSession
            ? settings.audio.microphoneId
            : null,
      );
      if (mic != null && ref.read(selectedMicrophoneProvider) == null) {
        ref.read(selectedMicrophoneProvider.notifier).state = mic;
      }
    });
  }

  static CameraDevice? _pickCamera(List<CameraDevice> devices, String? id) {
    if (devices.isEmpty) return null;
    if (id != null) {
      for (final device in devices) {
        if (device.id == id) return device;
      }
    }
    return devices.first;
  }

  static AudioDevice? _pickMicrophone(List<AudioDevice> devices, String? id) {
    if (devices.isEmpty) return null;
    if (id != null) {
      for (final device in devices) {
        if (device.id == id) return device;
      }
    }
    return devices.first;
  }

  void _persistCamera(CameraDevice device) {
    ref.read(appSettingsProvider.notifier).update(
          (s) => s.copyWith(video: s.video.copyWith(cameraId: device.id)),
        );
  }

  void _persistMicrophone(AudioDevice device) {
    ref.read(appSettingsProvider.notifier).update(
          (s) => s.copyWith(audio: s.audio.copyWith(microphoneId: device.id)),
        );
  }

  void _showInspectorSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: MoonlightPalette.surface,
      isScrollControlled: true,
      builder: (context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.86,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (context, controller) => SingleChildScrollView(
          controller: controller,
          padding: const EdgeInsets.all(16),
          child: const InspectorPanel(),
        ),
      ),
    );
  }
}

class _Header extends ConsumerWidget {
  final StudioStatus status;
  final VoidCallback? onOpenInspector;

  const _Header({required this.status, this.onOpenInspector});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (color, label) = _statusStyle(status);
    final isCloud = ref.watch(
      appSettingsProvider
          .select((s) => isCloudAvatarEngine(s.video.avatarEngineId)),
    );

    return Row(
      children: [
        const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Studio',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
              ),
            ),
            SizedBox(height: 2),
            Text(
              'Real-time transformation session',
              style: TextStyle(
                fontSize: 12,
                color: MoonlightPalette.textTertiary,
              ),
            ),
          ],
        ),
        const SizedBox(width: 16),
        StatusPill(label: label.toUpperCase(), color: color),
        if (isCloud)
          const Padding(
            padding: EdgeInsets.only(left: 8),
            child: StatusPill(
              label: 'CLOUD',
              color: MoonlightPalette.cloud,
              icon: Icons.cloud_outlined,
            ),
          ),
        const Spacer(),
        if (onOpenInspector != null)
          OutlinedButton.icon(
            onPressed: onOpenInspector,
            icon: const Icon(Icons.tune, size: 16),
            label: const Text('Inspector'),
          ),
      ],
    );
  }

  static (Color, String) _statusStyle(StudioStatus status) => switch (status) {
        StudioStatus.idle => (MoonlightPalette.textSecondary, 'Idle'),
        StudioStatus.initializing => (MoonlightPalette.warning, 'Initializing'),
        StudioStatus.ready => (MoonlightPalette.success, 'Ready'),
        StudioStatus.connecting => (MoonlightPalette.warning, 'Connecting'),
        StudioStatus.processing => (MoonlightPalette.success, 'Processing'),
        StudioStatus.stopping => (MoonlightPalette.warning, 'Stopping'),
        StudioStatus.disconnected => (MoonlightPalette.warning, 'Disconnected'),
        StudioStatus.error => (MoonlightPalette.danger, 'Error'),
      };
}

class _SourcesPanel extends ConsumerWidget {
  final bool enabled;
  final ValueChanged<CameraDevice> onCameraChanged;
  final ValueChanged<AudioDevice> onMicrophoneChanged;

  const _SourcesPanel({
    required this.enabled,
    required this.onCameraChanged,
    required this.onMicrophoneChanged,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cameras = ref.watch(cameraDevicesProvider);
    final microphones = ref.watch(audioDevicesProvider);
    final selectedCamera = ref.watch(selectedCameraProvider);
    final selectedMic = ref.watch(selectedMicrophoneProvider);

    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: MoonlightSpacing.lg),
      child: StudioPanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionHeader(
              'Sources',
              subtitle: 'Captured locally with FFmpeg.',
              trailing: IconButton(
                tooltip: 'Refresh devices',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.refresh, size: 16),
                onPressed: () {
                  ref.invalidate(cameraDevicesProvider);
                  ref.invalidate(audioDevicesProvider);
                },
              ),
            ),
            const SizedBox(height: MoonlightSpacing.md),
            const FieldLabel('Camera'),
            cameras.when(
              data: (devices) => devices.isEmpty
                  ? const HintText(
                      'No cameras found. Check that ffmpeg is on PATH.',
                    )
                  : StudioDropdown<String>(
                      value: selectedCamera?.id,
                      items: {for (final d in devices) d.id: d.label},
                      onChanged: enabled
                          ? (id) {
                              if (id == null) return;
                              for (final device in devices) {
                                if (device.id == id) {
                                  ref
                                      .read(selectedCameraProvider.notifier)
                                      .state = device;
                                  onCameraChanged(device);
                                  break;
                                }
                              }
                            }
                          : null,
                    ),
              loading: () => const _InlineLoading(),
              error: (error, _) =>
                  _InlineError('Camera enumeration failed: $error'),
            ),
            const SizedBox(height: MoonlightSpacing.md),
            const FieldLabel('Microphone'),
            microphones.when(
              data: (devices) => devices.isEmpty
                  ? const HintText(
                      'No microphones found. Check that ffmpeg is on PATH.',
                    )
                  : StudioDropdown<String>(
                      value: selectedMic?.id,
                      items: {for (final d in devices) d.id: d.label},
                      onChanged: enabled
                          ? (id) {
                              if (id == null) return;
                              for (final device in devices) {
                                if (device.id == id) {
                                  ref
                                      .read(selectedMicrophoneProvider.notifier)
                                      .state = device;
                                  onMicrophoneChanged(device);
                                  break;
                                }
                              }
                            }
                          : null,
                    ),
              loading: () => const _InlineLoading(),
              error: (error, _) =>
                  _InlineError('Microphone enumeration failed: $error'),
            ),
            if (!enabled) ...[
              const SizedBox(height: MoonlightSpacing.sm),
              const HintText('Devices are locked while a session is active.'),
            ],
            const SizedBox(height: MoonlightSpacing.md),
            const Divider(),
            const SizedBox(height: MoonlightSpacing.sm),
            const _SessionSummary(),
          ],
        ),
      ),
    );
  }
}

class _SessionSummary extends ConsumerWidget {
  const _SessionSummary();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(appSettingsProvider);
    final snapshot = ref.watch(studioControllerProvider);
    final voice = switch (settings.voice.mode) {
      VoiceMode.original => 'Original voice',
      VoiceMode.seedVc => 'Seed-VC conversion',
      VoiceMode.meanVc2 => 'MeanVC2 conversion (CPU)',
      VoiceMode.beatrice => 'Beatrice 2 conversion',
      VoiceMode.effects => 'DSP effect',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'ACTIVE ROUTING',
          style: TextStyle(
            fontSize: 10,
            letterSpacing: 1,
            fontWeight: FontWeight.w600,
            color: MoonlightPalette.textTertiary,
          ),
        ),
        const SizedBox(height: 8),
        KeyValueRow('Video', _videoSummary(settings)),
        KeyValueRow('Voice', voice),
        KeyValueRow(
          'Virtual camera',
          settings.video.avatarEngineId == 'mock_avatar'
              ? 'Raw camera passthrough'
              : 'Processed frames',
        ),
        if (snapshot.audioDegraded)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: InlineNotice(
              message:
                  'Audio is degraded. Video keeps running with the microphone '
                  'on a passthrough path.',
              color: MoonlightPalette.warning,
              icon: Icons.volume_off_outlined,
            ),
          ),
      ],
    );
  }

  static String _videoSummary(AppSettings settings) {
    final id = settings.video.avatarEngineId ?? 'mock_avatar';
    return switch (id) {
      'mock_avatar' => 'Camera only',
      'joyai_cloud' => settings.cloud.mockMode
          ? 'JoyAI (mock, no frames sent)'
          : 'JoyAI cloud',
      'instant_mirror' => settings.cloud.mockMode
          ? 'Instant Mirror (mock, no frames sent)'
          : 'Instant Mirror (cloud)',
      'liveportrait' => 'LivePortrait (experimental)',
      'inswapper_onnx' => 'Face swap (local ONNX)',
      _ => id,
    };
  }
}

class _PreviewPanel extends ConsumerWidget {
  final AppSettings settings;

  const _PreviewPanel({required this.settings});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(activeSessionProvider);
    final snapshot = ref.watch(studioControllerProvider);

    return StudioPanel(
      padding: const EdgeInsets.all(MoonlightSpacing.sm),
      child: Column(
        children: [
          Row(
            children: [
              const Text(
                'LIVE PREVIEW',
                style: TextStyle(
                  fontSize: 11,
                  letterSpacing: 1.2,
                  fontWeight: FontWeight.w600,
                  color: MoonlightPalette.textSecondary,
                ),
              ),
              const Spacer(),
              if (snapshot.stage.isNotEmpty)
                Flexible(
                  child: Text(
                    snapshot.stage,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      fontSize: 11,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          const _PipelineHealthBanner(),
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(MoonlightRadius.medium),
                border: Border.all(color: MoonlightPalette.border),
              ),
              alignment: Alignment.center,
              clipBehavior: Clip.antiAlias,
              child: session == null
                  ? const EmptyState(
                      icon: Icons.videocam_off_outlined,
                      title: 'No active session',
                      message:
                          'Choose a camera and microphone, then press Start '
                          'Studio. Nothing is captured until you start.',
                    )
                  : RawFramePreview(frames: session.previewController.stream),
            ),
          ),
          if (settings.general.showPerformanceStats) ...[
            const SizedBox(height: 10),
            const _StatusBar(),
          ],
        ],
      ),
    );
  }
}

class _PipelineHealthBanner extends ConsumerWidget {
  const _PipelineHealthBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(activeSessionProvider);
    if (session == null) return const SizedBox.shrink();
    final health =
        ref.watch(pipelineHealthProvider).asData?.value ?? session.health;
    if (health.isOk) return const SizedBox.shrink();

    final failed = health.level == PipelineHealthLevel.failed;
    final color = failed ? MoonlightPalette.danger : MoonlightPalette.warning;
    final fullText = [
      if (health.stage != null) 'Stage: ${health.stage}',
      if (health.message != null) health.message,
      if (health.detail != null) health.detail,
    ].join('\n');

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InlineNotice(
        message: '${health.stage ?? 'pipeline'}: ${health.message ?? ''}',
        color: color,
        icon: failed ? Icons.error_outline : Icons.warning_amber_outlined,
        action: IconButton(
          tooltip: 'Copy diagnostics',
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.copy, size: 15, color: color),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: fullText));
            final saved = SessionLog.saveDiagnostics(fullText);
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(saved == null
                    ? 'Diagnostics copied.'
                    : 'Diagnostics copied and saved to $saved'),
                duration: const Duration(seconds: 8),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _StatusBar extends ConsumerWidget {
  const _StatusBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final perf =
        ref.watch(performanceProvider).asData?.value ?? PerformanceSample.empty;

    String fmt(double? value, String suffix, {int decimals = 0}) =>
        value == null ? '—' : '${value.toStringAsFixed(decimals)}$suffix';

    Widget stat(String label, String value) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: const TextStyle(
                fontSize: 10,
                color: MoonlightPalette.textTertiary,
              ),
            ),
            Text(
              value,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        );

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        stat('FPS', fmt(perf.fps, '')),
        stat(
          'Capture',
          perf.captureFps == null
              ? '—'
              : '${perf.captureFps!.toStringAsFixed(0)}fps '
                  '${perf.captureFrameAgeMs?.round() ?? 0}ms',
        ),
        stat('Latency', fmt(perf.latencyMs, 'ms')),
        stat(
          'Voice delay',
          perf.voiceLatencyMs == null
              ? '—'
              : '${perf.voiceLatencyMs!.toStringAsFixed(0)}ms'
                  ' (p95 ${perf.voiceLatencyP95Ms?.toStringAsFixed(0) ?? '—'})',
        ),
        stat('Dropped', '${perf.droppedVideoFrames}'),
        stat('CPU', fmt(perf.cpuPercent, '%')),
        stat(
          'RAM',
          perf.usedMemoryMb == null || perf.totalMemoryMb == null
              ? '—'
              : '${perf.usedMemoryMb!.toStringAsFixed(0)}/'
                  '${perf.totalMemoryMb!.toStringAsFixed(0)}MB',
        ),
      ],
    );
  }
}

class _TransportBar extends ConsumerWidget {
  const _TransportBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(studioControllerProvider);
    final status = snapshot.status;
    final running = status.isActive && status != StudioStatus.initializing;
    final busy = status.isBusy;
    final camera = ref.watch(selectedCameraProvider);
    final mic = ref.watch(selectedMicrophoneProvider);
    final settings = ref.watch(appSettingsProvider);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      decoration: const BoxDecoration(
        color: MoonlightPalette.surface,
        border: Border(top: BorderSide(color: MoonlightPalette.border)),
      ),
      child: Row(
        children: [
          ElevatedButton.icon(
            onPressed: busy ? null : () => _toggle(context, ref, running),
            style: ElevatedButton.styleFrom(
              backgroundColor: running
                  ? MoonlightPalette.danger
                  : MoonlightPalette.accentPrimary,
            ),
            icon: Icon(running ? Icons.stop : Icons.play_arrow, size: 18),
            label: Text(running ? 'Stop Studio' : 'Start Studio'),
          ),
          const SizedBox(width: 16),
          _DeviceIndicator(
            icon: Icons.videocam_outlined,
            label: camera?.label ?? 'No camera',
          ),
          const SizedBox(width: 12),
          _DeviceIndicator(
            icon: Icons.mic_none,
            label: mic?.label ?? 'No mic',
          ),
          if (snapshot.audioDegraded)
            const Padding(
              padding: EdgeInsets.only(left: 12),
              child: Tooltip(
                message: 'Audio is on a passthrough path',
                child: StatusPill(
                  label: 'AUDIO DEGRADED',
                  color: MoonlightPalette.warning,
                ),
              ),
            ),
          const Spacer(),
          OutlinedButton.icon(
            onPressed: () => showVoiceStudioDialog(context),
            icon: const Icon(Icons.graphic_eq, size: 16),
            label: Text(
              settings.voice.mode == VoiceMode.original
                  ? 'Voice Studio'
                  : 'Voice · ${_voiceLabel(settings.voice.mode)}',
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Settings',
            onPressed: () => ref.read(appSectionProvider.notifier).state =
                AppSection.settings,
            icon: const Icon(Icons.settings_outlined, size: 20),
          ),
        ],
      ),
    );
  }

  static String _voiceLabel(VoiceMode mode) => switch (mode) {
        VoiceMode.original => 'Original',
        VoiceMode.seedVc => 'Seed-VC',
        VoiceMode.meanVc2 => 'MeanVC2',
        VoiceMode.beatrice => 'Beatrice 2',
        VoiceMode.effects => 'Effects',
      };

  Future<void> _toggle(
    BuildContext context,
    WidgetRef ref,
    bool running,
  ) async {
    final controller = ref.read(studioControllerProvider.notifier);
    if (running) {
      await controller.stop();
      return;
    }
    final camera = ref.read(selectedCameraProvider);
    final mic = ref.read(selectedMicrophoneProvider);
    if (camera == null || mic == null) {
      _snack(context, 'Select a camera and microphone first.');
      return;
    }
    final settings = ref.read(appSettingsProvider);
    final isCloud = isCloudAvatarEngine(settings.video.avatarEngineId);
    if (isCloud &&
        !settings.cloud.mockMode &&
        settings.general.confirmCloudStart) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Send frames to the cloud?'),
          content: const Text(
            'The selected cloud engine runs on a remote GPU. Camera '
            'frames will be transmitted to the configured server only '
            'after you start, and only while this '
            'session is running.\n\n'
            'Nothing is recorded by the app. Press Stop Studio at any time to '
            'immediately close the cloud session.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Start cloud session'),
            ),
          ],
        ),
      );
      if (accepted != true) return;
    }
    await controller.start(
      camera: camera,
      microphone: mic,
      cloudConsent: true,
    );
    if (!context.mounted) return;
    final error = ref.read(studioControllerProvider).error;
    if (ref.read(studioControllerProvider).status == StudioStatus.error &&
        error != null) {
      _snack(context, error);
    }
  }

  static void _snack(BuildContext context, String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 8)),
    );
  }
}

class _DeviceIndicator extends StatelessWidget {
  final IconData icon;
  final String label;

  const _DeviceIndicator({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 15, color: MoonlightPalette.textTertiary),
        const SizedBox(width: 6),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 150),
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12,
              color: MoonlightPalette.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}

class _InlineLoading extends StatelessWidget {
  const _InlineLoading();

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: SizedBox(
          height: 14,
          width: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
}

class _InlineError extends StatelessWidget {
  final String message;
  const _InlineError(this.message);

  @override
  Widget build(BuildContext context) => Text(
        message,
        style: const TextStyle(color: MoonlightPalette.danger, fontSize: 11),
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      );
}
