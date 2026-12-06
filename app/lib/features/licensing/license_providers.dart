import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/settings/app_settings.dart';
import '../../app/settings/settings_providers.dart';
import 'license_api.dart';
import 'license_models.dart';
import 'license_store.dart';

/// Overridden in `main()` with the on-disk store. The default is in-memory so
/// widget tests and a broken support directory still work.
final licenseStoreProvider =
    Provider<LicenseStore>((ref) => LicenseStore.memory());

/// Whether Start Studio requires an active entitlement.
///
/// Release builds always enforce the subscription; the settings switch only
/// exists for debug builds and tests, where it keeps the shell usable without
/// a live license service.
final licenseEnforcementEnabledProvider = Provider<bool>((ref) {
  if (kProductBuild) return true;
  return ref.watch(
    appSettingsProvider.select((settings) => settings.account.enforceLicense),
  );
});

final licenseControllerProvider =
    StateNotifierProvider<LicenseController, LicenseState>((ref) {
  final store = ref.watch(licenseStoreProvider);
  return LicenseController(
    store: store,
    serverUrl: () => ref.read(appSettingsProvider).account.resolvedServerUrl,
    offlineGraceDays: () =>
        ref.read(appSettingsProvider).account.offlineGraceDays,
  );
});

/// Owns activation, cached entitlement state, and usage reporting.
///
/// The design is deliberately offline-tolerant: an activated device keeps
/// working from its signed, cached entitlement, while usage heartbeats keep the
/// server's daily counter accurate when the network is available.
class LicenseController extends StateNotifier<LicenseState> {
  LicenseController({
    required LicenseStore store,
    required String Function() serverUrl,
    required int Function() offlineGraceDays,
  })  : _store = store,
        _serverUrl = serverUrl,
        _offlineGraceDays = offlineGraceDays,
        super(_initialState(store.initial)) {
    if (state.phase == LicensePhase.active) {
      unawaited(refresh(silent: true));
    }
  }

  final LicenseStore _store;
  final String Function() _serverUrl;
  final int Function() _offlineGraceDays;

  DateTime? _lastTick;
  int _unreportedSeconds = 0;
  bool _ticking = false;

  LicenseApi get _api => LicenseApi(_serverUrl());

  String get deviceId => _store.initial.deviceId;

  String get deviceName => _store.initial.deviceName;

  /// The signed device entitlement currently stored for this installation.
  ///
  /// JoyAI uses this as its bearer credential. It is not a second secret and
  /// is never written to `settings.json`; it lives with the activation record.
  String get currentToken => _store.initial.token;

  String get serverUrl => _serverUrl();

  bool get onboardingComplete => _store.initial.onboardingComplete;

  static LicenseState _initialState(LicenseSnapshot snapshot) {
    final entitlement = snapshot.entitlement;
    if (!snapshot.hasToken || entitlement == null) {
      return const LicenseState.unlicensed();
    }
    if (entitlement.status == 'revoked') {
      return LicenseState(
        phase: LicensePhase.revoked,
        entitlement: entitlement,
        usage: snapshot.usage,
      );
    }
    if (entitlement.isExpired) {
      return LicenseState(
        phase: LicensePhase.expired,
        entitlement: entitlement,
        usage: snapshot.usage,
      );
    }
    final usage = _normalizeUsage(snapshot.usage, entitlement);
    return LicenseState(
      phase: LicensePhase.active,
      entitlement: entitlement,
      usage: usage,
      lastSyncedAt: snapshot.lastSyncedAt,
      message: usage.exhausted ? entitlement.exhaustedMessage : null,
    );
  }

  static UsageSnapshot _normalizeUsage(
    UsageSnapshot? usage,
    Entitlement entitlement,
  ) =>
      normalizeUsage(usage, entitlement);

  /// Activates [code] for this device. Returns an error message, or null.
  Future<String?> activate(String code) async {
    final normalized = code.trim();
    if (normalized.isEmpty) {
      state = state.copyWith(
        message: 'Enter the subscription code from your receipt.',
      );
      return state.message;
    }
    if (state.busy) return null;
    state = state.copyWith(busy: true, clearMessage: true);
    final now = DateTime.now().toUtc();
    try {
      final result = await _api.activate(
        code: normalized,
        deviceId: _store.initial.deviceId,
        deviceName: _store.initial.deviceName,
      );
      final usage = _normalizeUsage(result.usage, result.entitlement);
      final snapshot = _store.initial.copyWith(
        token: result.token,
        entitlement: result.entitlement,
        usage: usage,
        lastSyncedAt: now,
      );
      await _store.write(snapshot);
      _lastTick = now;
      _unreportedSeconds = 0;
      state = result.entitlement.isActive
          ? LicenseState(
              phase: LicensePhase.active,
              entitlement: result.entitlement,
              usage: usage,
              lastSyncedAt: now,
            )
          : LicenseState(
              phase: LicensePhase.expired,
              entitlement: result.entitlement,
              usage: usage,
              lastSyncedAt: now,
            );
      return null;
    } on LicenseApiException catch (error) {
      state = state.copyWith(busy: false, message: error.message);
      return error.message;
    } catch (error) {
      final message = 'Activation failed: $error';
      state = state.copyWith(busy: false, message: message);
      return message;
    }
  }

  /// Re-validates the cached entitlement with the service.
  ///
  /// Returns an error message, or null when the refresh succeeded. A failed
  /// refresh does not immediately revoke an unexpired entitlement; the cached
  /// record remains usable until its expiry or the offline grace window ends.
  Future<String?> refresh({bool silent = false}) async {
    final snapshot = _store.initial;
    if (!snapshot.hasToken || snapshot.entitlement == null) return null;
    if (!silent) state = state.copyWith(busy: true, clearMessage: true);
    final now = DateTime.now().toUtc();
    try {
      final result = await _api.refresh(
        token: snapshot.token,
        deviceId: snapshot.deviceId,
      );
      final usage = _normalizeUsage(result.usage, result.entitlement);
      final next = snapshot.copyWith(
        entitlement: result.entitlement,
        usage: usage,
        lastSyncedAt: now,
      );
      await _store.write(next);
      _lastTick = now;
      _unreportedSeconds = 0;
      state = LicenseState(
        phase: result.entitlement.isActive
            ? LicensePhase.active
            : LicensePhase.expired,
        entitlement: result.entitlement,
        usage: usage,
        lastSyncedAt: now,
      );
      return null;
    } on LicenseApiException catch (error) {
      return _applyRefreshFailure(snapshot, error, now);
    } catch (error) {
      return _applyRefreshFailure(
        snapshot,
        LicenseApiException('Refresh failed: $error'),
        now,
      );
    }
  }

  String? _applyRefreshFailure(
    LicenseSnapshot snapshot,
    LicenseApiException error,
    DateTime now,
  ) {
    final entitlement = snapshot.entitlement;
    if (entitlement == null) {
      state = state.copyWith(
        phase: LicensePhase.error,
        busy: false,
        message: error.message,
      );
      return error.message;
    }
    final usage = _normalizeUsage(snapshot.usage, entitlement);
    final kind = entitlement.isSingleUse ? 'pass' : 'subscription';
    LicensePhase phase;
    String message;
    if (error.code == 'revoked') {
      phase = LicensePhase.revoked;
      message = 'This $kind has been revoked.';
    } else if (entitlement.isExpired) {
      phase = LicensePhase.expired;
      message = 'This $kind expired on ${formatDate(entitlement.expiresAt)}.';
    } else if (_offlineGraceExpired(snapshot.lastSyncedAt, now)) {
      phase = LicensePhase.expired;
      message = 'We could not verify this $kind for more than '
          '${_offlineGraceDays()} days. Connect to the internet and refresh.';
    } else {
      phase = LicensePhase.active;
      message = error.message;
    }
    state = LicenseState(
      phase: phase,
      entitlement: entitlement,
      usage: usage,
      message: message,
      busy: false,
      offline: true,
      lastSyncedAt: snapshot.lastSyncedAt,
    );
    return message;
  }

  bool _offlineGraceExpired(DateTime? lastSyncedAt, DateTime now) {
    if (lastSyncedAt == null) return false;
    final days = _offlineGraceDays().clamp(0, kMaxOfflineGraceDays);
    if (days <= 0) return true;
    return now.difference(lastSyncedAt).inDays >= days;
  }

  /// Starts a studio session's usage clock. Idle time before the first Start is
  /// not billed.
  void beginSession() {
    _lastTick = DateTime.now().toUtc();
  }

  void endSession() {
    _lastTick = null;
  }

  /// Reports elapsed studio seconds. Safe to call on a fixed heartbeat.
  Future<void> tickUsage() async {
    final entitlement = state.entitlement;
    if (state.phase != LicensePhase.active || entitlement == null) return;
    final now = DateTime.now().toUtc();
    final last = _lastTick;
    _lastTick = now;
    if (last == null) return;
    final elapsed = now.difference(last).inSeconds.clamp(0, 300);
    if (elapsed <= 0) return;

    _unreportedSeconds += elapsed;
    final local =
        _normalizeUsage(state.usage, entitlement).plus(elapsed).cappedAtLimit();
    state = state.copyWith(usage: local);

    if (_ticking) return;
    _ticking = true;
    try {
      final send = min(_unreportedSeconds, 300);
      if (send <= 0) return;
      final usage = await _api.recordUsage(
        token: _store.initial.token,
        deviceId: _store.initial.deviceId,
        eventId: newUsageEventId(_store.initial.deviceId),
        seconds: send,
      );
      _unreportedSeconds = max(0, _unreportedSeconds - send);
      final merged = _normalizeUsage(usage, entitlement)
          .plus(_unreportedSeconds)
          .cappedAtLimit();
      final next = _store.initial.copyWith(usage: merged, lastSyncedAt: now);
      await _store.write(next);
      state = state.copyWith(
        usage: merged,
        offline: false,
        clearMessage: true,
        lastSyncedAt: now,
      );
    } on LicenseApiException catch (error) {
      state = state.copyWith(
        offline: true,
        message: 'Usage sync failed: ${error.message}',
      );
    } catch (error) {
      state = state.copyWith(
        offline: true,
        message: 'Usage sync failed: $error',
      );
    } finally {
      _ticking = false;
    }
  }

  /// Clears this device's local activation. The server-side code stays bound
  /// until support moves it, so the UI must warn the user before calling this.
  Future<String?> deactivate() async {
    final snapshot = _store.initial;
    if (!snapshot.hasToken) {
      await _store.clear();
      _lastTick = null;
      _unreportedSeconds = 0;
      state = const LicenseState.unlicensed();
      return null;
    }
    try {
      await _api.deactivate(token: snapshot.token, deviceId: snapshot.deviceId);
    } on LicenseApiException catch (error) {
      return error.message;
    } catch (error) {
      return 'Could not remove this device: $error';
    }
    await _store.clear();
    _lastTick = null;
    _unreportedSeconds = 0;
    state = const LicenseState.unlicensed();
    return null;
  }

  Future<void> markOnboardingComplete() async {
    final next = _store.initial.copyWith(onboardingComplete: true);
    await _store.write(next);
  }
}
