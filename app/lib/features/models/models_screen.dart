import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/moonlight_theme.dart';
import '../../app/widgets/studio_ui.dart';
import 'model_catalog.dart';
import 'model_installer.dart';
import 'model_providers.dart';

/// Local model manager: install, remove, and bind engine checkouts.
class ModelsScreen extends ConsumerStatefulWidget {
  const ModelsScreen({super.key});

  @override
  ConsumerState<ModelsScreen> createState() => _ModelsScreenState();
}

class _ModelsScreenState extends ConsumerState<ModelsScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(modelManagerProvider.notifier).load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(modelManagerProvider);
    final catalog = state.catalog;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 760;
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            compact ? 16 : 24,
            16,
            compact ? 16 : 24,
            28,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Models',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.3,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Download local engines, or install a bundle you '
                          'already have. Paths are written into Settings for '
                          'you.',
                          style: TextStyle(
                            fontSize: 12,
                            color: MoonlightPalette.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: _openModelsFolder,
                    icon: const Icon(Icons.folder_open, size: 16),
                    label: const Text('Open folder'),
                  ),
                ],
              ),
              const SizedBox(height: MoonlightSpacing.md),
              const InlineNotice(
                message: 'Local models are optional; cloud JoyAI needs none of '
                    'them. Downloads are checked against the catalog SHA-256 '
                    'when one is provided, and every install stays under your '
                    'user profile, so app upgrades never overwrite it.',
                color: MoonlightPalette.cloud,
                icon: Icons.info_outline,
              ),
              const SizedBox(height: MoonlightSpacing.sm),
              _SummaryBar(state: state),
              const SizedBox(height: MoonlightSpacing.md),
              if (state.loading && catalog == null)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                )
              else if (state.loadError != null)
                InlineNotice(
                  message: state.loadError!,
                  color: MoonlightPalette.danger,
                  icon: Icons.error_outline,
                  action: TextButton(
                    onPressed: () =>
                        ref.read(modelManagerProvider.notifier).load(),
                    child: const Text('Retry'),
                  ),
                )
              else if (catalog != null)
                for (final group in catalog.groups) ...[
                  _GroupHeader(group),
                  const SizedBox(height: MoonlightSpacing.xs),
                  for (final entry in catalog.inGroup(group)) ...[
                    _ModelCard(
                      entry: entry,
                      state: state,
                      onDownload: () => _download(entry),
                      onInstallFromFile: () => _installFromFile(entry),
                      onDelete: () => _delete(entry),
                      onCancel: () =>
                          ref.read(modelManagerProvider.notifier).cancel(entry),
                      onForget: () => _forget(entry),
                      onSetupPython: () => _setupPython(entry),
                      onCancelPython: () => ref
                          .read(modelManagerProvider.notifier)
                          .cancelPython(entry),
                      onRemovePython: () => _removePython(entry),
                      onOpenHomepage: () => _openHomepage(entry),
                    ),
                    const SizedBox(height: MoonlightSpacing.sm),
                  ],
                  const SizedBox(height: MoonlightSpacing.xs),
                ],
            ],
          ),
        );
      },
    );
  }

  Future<void> _openModelsFolder() async {
    final directory = ref.read(modelEnginesRootProvider);
    try {
      await directory.create(recursive: true);
      await Process.start(
        'explorer.exe',
        [directory.path],
        mode: ProcessStartMode.detached,
      );
    } catch (error) {
      _showMessage('Could not open ${directory.path}: $error');
    }
  }

  Future<void> _download(ModelEntry entry) async {
    final report =
        await ref.read(modelManagerProvider.notifier).download(entry);
    _report(entry, report, installed: true);
  }

  Future<void> _installFromFile(ModelEntry entry) async {
    if (!entry.singleSource) return;
    final extensions = switch (entry.source.format) {
      ModelArchiveFormat.zip => ['zip'],
      ModelArchiveFormat.tarGz => ['gz', 'tgz', 'tar'],
      ModelArchiveFormat.file => null,
    };
    final picked = await FilePicker.platform.pickFiles(
      type: extensions == null ? FileType.any : FileType.custom,
      allowedExtensions: extensions,
      dialogTitle: 'Select the ${entry.name} archive',
    );
    final path = picked?.files.single.path;
    if (path == null) return;
    final report = await ref
        .read(modelManagerProvider.notifier)
        .installFromFile(entry, File(path));
    _report(entry, report, installed: true);
  }

  Future<void> _openHomepage(ModelEntry entry) async {
    final url = entry.homepage;
    if (url.isEmpty) return;
    try {
      if (Platform.isWindows) {
        await Process.start(
          'cmd.exe',
          ['/c', 'start', '', url],
          mode: ProcessStartMode.detached,
        );
      }
    } catch (error) {
      _showMessage('Could not open $url: $error');
    }
  }

  Future<void> _delete(ModelEntry entry) async {
    final status = ref.read(modelManagerProvider).statusOf(entry);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${entry.name}?'),
        content: Text(
          'This removes the downloaded files under\n${status.path}\n\n'
          'The matching path is cleared from Settings. Voice recordings, '
          'other models, and the app itself are not touched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: MoonlightPalette.danger,
              foregroundColor: MoonlightPalette.background,
            ),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final report =
        await ref.read(modelManagerProvider.notifier).uninstall(entry);
    _report(entry, report, removed: true);
  }

  Future<void> _forget(ModelEntry entry) async {
    final report = await ref.read(modelManagerProvider.notifier).forget(entry);
    _report(entry, report, cleared: true);
  }

  Future<void> _setupPython(ModelEntry entry) async {
    final report =
        await ref.read(modelManagerProvider.notifier).setupPython(entry);
    if (!mounted) return;
    switch (report.result) {
      case ModelActionResult.success:
        _showMessage('${entry.name} Python environment is ready.');
      case ModelActionResult.cancelled:
        _showMessage('${entry.name} Python setup cancelled.');
      case ModelActionResult.failed:
        _showMessage(report.message ?? '${entry.name} Python setup failed.');
    }
  }

  Future<void> _removePython(ModelEntry entry) async {
    final report =
        await ref.read(modelManagerProvider.notifier).removePython(entry);
    if (!mounted) return;
    if (report.result == ModelActionResult.success) {
      _showMessage('${entry.name} Python environment was deleted.');
    } else {
      _showMessage(report.message ?? 'Could not delete the environment.');
    }
  }

  void _report(
    ModelEntry entry,
    ModelActionReport report, {
    bool installed = false,
    bool removed = false,
    bool cleared = false,
  }) {
    switch (report.result) {
      case ModelActionResult.success:
        if (report.message != null && report.message!.isNotEmpty) {
          _showMessage(report.message!);
        } else if (removed) {
          _showMessage('${entry.name} files were deleted.');
        } else if (cleared) {
          _showMessage('${entry.name} path cleared from Settings.');
        } else if (installed) {
          _showMessage(
            entry.bindsSettings
                ? '${entry.name} is installed. The path is set in Settings.'
                : '${entry.name} is installed.',
          );
        }
      case ModelActionResult.cancelled:
        _showMessage('${entry.name} cancelled.');
      case ModelActionResult.failed:
        _showMessage(report.message ?? '${entry.name} failed.');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

class _SummaryBar extends ConsumerWidget {
  final ModelManagerState state;

  const _SummaryBar({required this.state});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final catalog = state.catalog;
    final installed =
        state.statuses.values.where((status) => status.installed).length;
    final root = ref.watch(modelEnginesRootProvider);
    return StudioPanel(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          const Icon(
            Icons.inventory_2_outlined,
            size: 16,
            color: MoonlightPalette.textSecondary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              catalog == null
                  ? 'Loading catalog…'
                  : '$installed of ${catalog.entries.length} models installed',
              style: const TextStyle(
                fontSize: 12,
                color: MoonlightPalette.textSecondary,
              ),
            ),
          ),
          Flexible(
            child: Text(
              root.path,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: const TextStyle(
                fontSize: 11,
                color: MoonlightPalette.textTertiary,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Refresh status',
            onPressed: state.loading
                ? null
                : () => ref.read(modelManagerProvider.notifier).refresh(),
            icon: const Icon(Icons.refresh, size: 16),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  final String group;

  const _GroupHeader(this.group);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6, top: 4),
      child: Text(
        group.toUpperCase(),
        style: const TextStyle(
          fontSize: 10,
          letterSpacing: 1.2,
          fontWeight: FontWeight.w700,
          color: MoonlightPalette.textTertiary,
        ),
      ),
    );
  }
}

class _ModelCard extends StatelessWidget {
  final ModelEntry entry;
  final ModelManagerState state;
  final VoidCallback onDownload;
  final VoidCallback onInstallFromFile;
  final VoidCallback onDelete;
  final VoidCallback onCancel;
  final VoidCallback onForget;
  final VoidCallback onSetupPython;
  final VoidCallback onCancelPython;
  final VoidCallback onRemovePython;
  final VoidCallback onOpenHomepage;

  const _ModelCard({
    required this.entry,
    required this.state,
    required this.onDownload,
    required this.onInstallFromFile,
    required this.onDelete,
    required this.onCancel,
    required this.onForget,
    required this.onSetupPython,
    required this.onCancelPython,
    required this.onRemovePython,
    required this.onOpenHomepage,
  });

  @override
  Widget build(BuildContext context) {
    final status = state.statusOf(entry);
    final busy = state.isBusy(entry);
    final progress = state.progressOf(entry);
    final error = state.errorOf(entry);
    final canDownload = entry.canDownload;
    final isDriver = entry.isVendorInstaller;
    final pythonReady = state.pythonReadyOf(entry);
    final pythonBusy = state.isPythonBusy(entry);
    final pythonProgress = state.pythonProgressOf(entry);
    final pythonError = state.pythonErrorOf(entry);

    return StudioPanel(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: MoonlightPalette.accentPrimarySoft,
              borderRadius: BorderRadius.circular(MoonlightRadius.medium),
            ),
            child: Icon(
              _iconForGroup(entry.group),
              size: 19,
              color: MoonlightPalette.accentPrimary,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      entry.name,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (entry.version.isNotEmpty)
                      Text(
                        'v${entry.version}',
                        style: const TextStyle(
                          fontSize: 10,
                          color: MoonlightPalette.textTertiary,
                        ),
                      ),
                    _StatusPill(
                      status: status,
                      busy: busy,
                      detectedLabel: isDriver ? 'Installed' : null,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  entry.summary,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: MoonlightPalette.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    _Meta(
                      icon: Icons.link,
                      value: entry.settingsLabel,
                    ),
                    if (entry.requires.isNotEmpty)
                      _Meta(
                        icon: Icons.memory,
                        value: entry.requires.map(_requirementLabel).join(', '),
                      ),
                    if (status.installed)
                      _Meta(
                        icon: isDriver
                            ? Icons.speaker_outlined
                            : Icons.folder_outlined,
                        value: status.path,
                        selectable: !isDriver,
                      ),
                    if (status.installed && entry.usesPython)
                      _Meta(
                        icon: Icons.terminal,
                        value: pythonReady
                            ? 'Python ready'
                            : 'Python packages not installed',
                      ),
                  ],
                ),
                if (progress != null && busy) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: progress.fraction,
                    minHeight: 4,
                    backgroundColor: MoonlightPalette.surfaceSunken,
                  ),
                  const SizedBox(height: 5),
                  Text(
                    _progressLabel(progress),
                    style: const TextStyle(
                      fontSize: 11,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ],
                if (pythonBusy && pythonProgress != null) ...[
                  const SizedBox(height: 8),
                  const LinearProgressIndicator(
                    minHeight: 4,
                    backgroundColor: MoonlightPalette.surfaceSunken,
                  ),
                  const SizedBox(height: 5),
                  Text(
                    pythonProgress.message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ],
                if (pythonError != null) ...[
                  const SizedBox(height: 8),
                  InlineNotice(
                    message: pythonError,
                    color: MoonlightPalette.danger,
                    icon: Icons.error_outline,
                  ),
                ],
                if (error != null) ...[
                  const SizedBox(height: 8),
                  InlineNotice(
                    message: error,
                    color: MoonlightPalette.danger,
                    icon: Icons.error_outline,
                  ),
                ],
                if (entry.notes.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    entry.notes,
                    style: const TextStyle(
                      fontSize: 11,
                      height: 1.45,
                      color: MoonlightPalette.textTertiary,
                    ),
                  ),
                ],
                if (status.missing.isNotEmpty && !status.installed) ...[
                  const SizedBox(height: 4),
                  Text(
                    'Missing: ${status.missing.join(', ')}',
                    style: const TextStyle(
                      fontSize: 11,
                      height: 1.4,
                      color: MoonlightPalette.warning,
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (busy)
                      OutlinedButton.icon(
                        onPressed: onCancel,
                        icon: const Icon(Icons.stop_circle_outlined, size: 16),
                        label: const Text('Cancel'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: MoonlightPalette.danger,
                        ),
                      )
                    else ...[
                      if (canDownload)
                        FilledButton.icon(
                          onPressed: onDownload,
                          icon: Icon(
                            isDriver ? Icons.system_update_alt : Icons.download,
                            size: 16,
                          ),
                          label: Text(
                            isDriver
                                ? (status.installed
                                    ? 'Run installer again'
                                    : 'Install driver')
                                : entry.id == 'python-runtime' &&
                                        status.external
                                    ? 'Install portable'
                                    : status.installed
                                        ? 'Reinstall'
                                        : 'Download',
                          ),
                        ),
                      if (entry.singleSource)
                        OutlinedButton.icon(
                          onPressed: onInstallFromFile,
                          icon: const Icon(Icons.folder_open, size: 16),
                          label: Text(
                            status.installed
                                ? 'Replace from file'
                                : 'Install from file',
                          ),
                        ),
                      if (!canDownload && entry.homepage.isNotEmpty)
                        TextButton.icon(
                          onPressed: onOpenHomepage,
                          icon: const Icon(Icons.public, size: 16),
                          label: const Text('Get files'),
                        ),
                      if (status.installed && status.managed)
                        TextButton.icon(
                          onPressed: onDelete,
                          icon: const Icon(Icons.delete_outline, size: 16),
                          label: const Text('Delete'),
                          style: TextButton.styleFrom(
                            foregroundColor: MoonlightPalette.danger,
                          ),
                        ),
                      if (status.external && entry.bindsSettings)
                        TextButton.icon(
                          onPressed: onForget,
                          icon: const Icon(Icons.link_off, size: 16),
                          label: const Text('Clear path'),
                        ),
                      if (status.installed && entry.usesPython) ...[
                        if (pythonBusy)
                          OutlinedButton.icon(
                            onPressed: onCancelPython,
                            icon: const Icon(
                              Icons.stop_circle_outlined,
                              size: 16,
                            ),
                            label: const Text('Cancel Python'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: MoonlightPalette.danger,
                            ),
                          )
                        else if (pythonReady)
                          TextButton.icon(
                            onPressed: onSetupPython,
                            icon: const Icon(Icons.build_outlined, size: 16),
                            label: const Text('Rebuild Python'),
                          )
                        else
                          FilledButton.tonalIcon(
                            onPressed: onSetupPython,
                            icon: const Icon(Icons.terminal, size: 16),
                            label: Text(_pythonButtonLabel(entry)),
                          ),
                        if (pythonReady && !pythonBusy)
                          TextButton.icon(
                            onPressed: onRemovePython,
                            icon: const Icon(
                              Icons.delete_sweep_outlined,
                              size: 16,
                            ),
                            label: const Text('Remove Python'),
                            style: TextButton.styleFrom(
                              foregroundColor: MoonlightPalette.danger,
                            ),
                          ),
                      ],
                    ],
                  ],
                ),
                if (!canDownload && !status.installed) ...[
                  const SizedBox(height: 4),
                  const Text(
                    'No verifiable public download exists for this engine. '
                    'See the note above, or use Get files for the vendor '
                    'archive.',
                    style: TextStyle(
                      fontSize: 10,
                      color: MoonlightPalette.textTertiary,
                    ),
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

class _StatusPill extends StatelessWidget {
  final ModelEntryStatus status;
  final bool busy;
  final String? detectedLabel;

  const _StatusPill({
    required this.status,
    required this.busy,
    this.detectedLabel,
  });

  @override
  Widget build(BuildContext context) {
    if (busy) {
      return const StatusPill(
        label: 'Installing',
        color: MoonlightPalette.accentPrimary,
      );
    }
    if (status.installed) {
      return StatusPill(
        label: status.managed ? 'Installed' : (detectedLabel ?? 'Detected'),
        color:
            status.managed ? MoonlightPalette.success : MoonlightPalette.cloud,
      );
    }
    return const StatusPill(
      label: 'Not installed',
      color: MoonlightPalette.textTertiary,
    );
  }
}

class _Meta extends StatelessWidget {
  final IconData icon;
  final String value;
  final bool selectable;

  const _Meta({
    required this.icon,
    required this.value,
    this.selectable = false,
  });

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(
      fontSize: 11,
      color: MoonlightPalette.textTertiary,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12, color: MoonlightPalette.textTertiary),
        const SizedBox(width: 4),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: selectable
              ? SelectableText(
                  value,
                  maxLines: 1,
                  style: style,
                )
              : Text(value, style: style),
        ),
      ],
    );
  }
}

IconData _iconForGroup(String group) {
  final lower = group.toLowerCase();
  if (lower.contains('avatar')) return Icons.face_retouching_natural;
  if (lower.contains('lip')) return Icons.record_voice_over_outlined;
  if (lower.contains('motion')) return Icons.center_focus_strong_outlined;
  if (lower.contains('runtime')) return Icons.settings_applications_outlined;
  if (lower.contains('system')) return Icons.speaker_outlined;
  return Icons.graphic_eq;
}

String _requirementLabel(String raw) => switch (raw.toLowerCase()) {
      'python' => 'Python 3.10+',
      'ffmpeg' => 'FFmpeg',
      'cuda' => 'NVIDIA CUDA',
      'directml' => 'DirectX 12',
      'admin' => 'Administrator (UAC)',
      'reboot' => 'Reboot after install',
      _ => raw,
    };

String _pythonButtonLabel(ModelEntry entry) {
  final mb = entry.pythonSizeMb;
  if (mb == null || mb <= 0) return 'Set up Python';
  final size = mb >= 1024 ? '${(mb / 1024).toStringAsFixed(1)} GB' : '$mb MB';
  return 'Set up Python (~$size)';
}

String _progressLabel(ModelInstallProgress progress) {
  return switch (progress.phase) {
    ModelInstallPhase.downloading => progress.totalBytes > 0
        ? 'Downloading ${(progress.fraction! * 100).toStringAsFixed(0)}% '
            '(${_formatBytes(progress.receivedBytes)} of '
            '${_formatBytes(progress.totalBytes)})'
        : 'Downloading…',
    ModelInstallPhase.verifying => 'Verifying checksum…',
    ModelInstallPhase.extracting => 'Extracting…',
    ModelInstallPhase.finalizing => 'Finishing…',
    ModelInstallPhase.idle => '',
  };
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final decimals = value >= 100 || unit == 0 ? 0 : 1;
  return '${value.toStringAsFixed(decimals)} ${units[unit]}';
}
