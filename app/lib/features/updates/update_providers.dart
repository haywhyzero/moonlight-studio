import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/branding.dart';
import '../../app/settings/settings_providers.dart';
import 'update_service.dart';

enum UpdatePhase { idle, checking, upToDate, available, downloading, error }

class UpdateState {
  const UpdateState({
    this.phase = UpdatePhase.idle,
    this.latest,
    this.progress = 0,
    this.message,
  });

  final UpdatePhase phase;
  final AppUpdateManifest? latest;

  /// Download progress in 0..1 while [UpdatePhase.downloading].
  final double progress;

  /// Error text while [UpdatePhase.error].
  final String? message;

  bool get busy =>
      phase == UpdatePhase.checking || phase == UpdatePhase.downloading;

  UpdateState copyWith({
    UpdatePhase? phase,
    AppUpdateManifest? latest,
    double? progress,
    String? message,
    bool clearLatest = false,
    bool clearMessage = false,
  }) =>
      UpdateState(
        phase: phase ?? this.phase,
        latest: clearLatest ? null : latest ?? this.latest,
        progress: progress ?? this.progress,
        message: clearMessage ? null : message ?? this.message,
      );
}

class UpdateController extends StateNotifier<UpdateState> {
  UpdateController(this._ref) : super(const UpdateState());

  final Ref _ref;
  final UpdateService _service = UpdateService();
  bool _autoCheckStarted = false;

  /// Startup check, guarded so AppShell rebuilds cannot trigger repeats.
  /// Skips silently when the user turned auto-check off in Settings.
  Future<void> autoCheckOnce() async {
    if (_autoCheckStarted) return;
    _autoCheckStarted = true;
    if (!_ref.read(appSettingsProvider).update.autoCheck) return;
    await check();
  }

  Future<void> check() async {
    if (state.busy) return;
    state = state.copyWith(
      phase: UpdatePhase.checking,
      clearLatest: true,
      clearMessage: true,
    );
    final manifest = await _service.fetchLatest();
    if (manifest == null) {
      // Keep the previous outcome; a failed check must not nag the user.
      state = state.copyWith(
        phase: state.latest != null
            ? UpdatePhase.available
            : UpdatePhase.idle,
      );
      return;
    }
    final newer = compareVersions(manifest.version, AppVersion.current) > 0;
    state = state.copyWith(
      latest: manifest,
      phase: newer ? UpdatePhase.available : UpdatePhase.upToDate,
      clearMessage: true,
    );
  }

  /// Downloads the pending update, verifies it, and hands off to the
  /// installer (which restarts the app).
  Future<void> downloadAndInstall() async {
    final manifest = state.latest;
    if (manifest == null || state.busy) return;
    state = state.copyWith(
      phase: UpdatePhase.downloading,
      progress: 0,
      clearMessage: true,
    );
    try {
      final installer = await _service.downloadInstaller(
        manifest,
        onProgress: (value) {
          if (state.phase == UpdatePhase.downloading) {
            state = state.copyWith(progress: value);
          }
        },
      );
      await _service.launchInstaller(installer.path);
    } on UpdateException catch (error) {
      state = state.copyWith(
        phase: UpdatePhase.error,
        message: error.message,
      );
    } catch (error) {
      state = state.copyWith(
        phase: UpdatePhase.error,
        message: 'Update failed: $error',
      );
    }
  }

  /// Hides the update notice for [version] until a newer one appears.
  Future<void> dismiss(String version) =>
      _ref.read(appSettingsProvider.notifier).update((settings) {
        return settings.copyWith(
          update: settings.update.copyWith(dismissedVersion: version),
        );
      });
}

final updateControllerProvider =
    StateNotifierProvider<UpdateController, UpdateState>((ref) {
  return UpdateController(ref);
});