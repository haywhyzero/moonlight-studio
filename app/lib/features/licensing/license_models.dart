/// License, entitlement, and usage models for the desktop app.
///
/// These types mirror the JSON returned by the license service. They are
/// intentionally immutable and Flutter-free so they can be unit-tested without
/// a widget binding.
library;

import 'dart:math';

/// Generates the opaque device id stored next to the entitlement.
///
/// This is a random installation id, not a hardware fingerprint. It only
/// identifies one app installation to the activation service.
String newDeviceId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

int _usageEventSeq = 0;

/// Builds a unique idempotency key for one usage event (H2).
///
/// The server keys billing rows on `(entitlement, event_id)` and only reads
/// the first 96 characters, so a repeated id suppresses the charge. This id
/// stays short and unique even when the system clock is rewound or two ticks
/// land in the same microsecond: a per-process monotonic sequence plus a
/// secure-random suffix guarantees uniqueness.
String newUsageEventId(String deviceId) {
  final random = Random.secure();
  final suffix = List<int>.generate(8, (_) => random.nextInt(256))
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  final prefix = deviceId.length > 16 ? deviceId.substring(0, 16) : deviceId;
  final id = '$prefix-${_usageEventSeq++}-$suffix';
  return id.length <= 96 ? id : id.substring(0, 96);
}

DateTime? _parseDate(Object? value) {
  if (value is! String || value.isEmpty) return null;
  return DateTime.tryParse(value)?.toUtc();
}

int _int(Object? value, [int fallback = 0]) =>
    value is num ? value.toInt() : fallback;

String _string(Object? value, [String fallback = '']) =>
    value is String ? value : fallback;

/// A plan-bound, device-bound entitlement issued by the service.
class Entitlement {
  final String id;
  final String planId;
  final String planName;
  final String term;
  final DateTime startsAt;
  final DateTime expiresAt;
  final int dailyHours;
  final int maxDevices;
  final int devicesUsed;
  final int maxWidth;
  final int maxHeight;
  final int maxFps;
  final int cloudMinutes;
  final String status;

  const Entitlement({
    required this.id,
    required this.planId,
    required this.planName,
    required this.term,
    required this.startsAt,
    required this.expiresAt,
    this.dailyHours = 0,
    this.maxDevices = 1,
    this.devicesUsed = 1,
    this.maxWidth = 1280,
    this.maxHeight = 720,
    this.maxFps = 24,
    this.cloudMinutes = 0,
    this.status = 'active',
  });

  bool get isExpired => !expiresAt.isAfter(DateTime.now().toUtc());

  bool get isActive => status == 'active' && !isExpired;

  /// A single-use pass is a lifetime allowance, not a recurring daily quota.
  ///
  /// The service encodes this only in [term]; there is no separate JSON flag.
  bool get isSingleUse => term == 'single_use';

  /// Allowance in seconds.
  ///
  /// For a subscription this is the per-day allowance; for a single-use pass it
  /// is the whole lifetime allowance.
  int get dailyLimitSeconds => dailyHours * 3600;

  String get termLabel => switch (term) {
        'monthly' => 'Monthly',
        'six_months' => '6 months',
        'yearly' => 'Yearly',
        'single_use' => 'Single Pass',
        _ => term.replaceAll('_', ' '),
      };

  /// Message shown once the allowance is used up.
  String get exhaustedMessage => isSingleUse
      ? 'Your $planName pass is used up. Activate a new pass to keep going.'
      : "Today's $dailyHours-hour limit is used up. It resets at 00:00 UTC.";

  Map<String, dynamic> toJson() => {
        'id': id,
        'planId': planId,
        'planName': planName,
        'term': term,
        'startsAt': startsAt.toIso8601String(),
        'expiresAt': expiresAt.toIso8601String(),
        'dailyHours': dailyHours,
        'maxDevices': maxDevices,
        'devicesUsed': devicesUsed,
        'maxWidth': maxWidth,
        'maxHeight': maxHeight,
        'maxFps': maxFps,
        'cloudMinutes': cloudMinutes,
        'status': status,
      };

  factory Entitlement.fromJson(Map<String, dynamic> json) => Entitlement(
        id: _string(json['id']),
        planId: _string(json['planId']),
        planName: _string(json['planName'], 'Moonlight Studio'),
        term: _string(json['term'], 'monthly'),
        startsAt: _parseDate(json['startsAt']) ?? DateTime.now().toUtc(),
        expiresAt: _parseDate(json['expiresAt']) ?? DateTime.now().toUtc(),
        dailyHours: _int(json['dailyHours'], 0),
        maxDevices: _int(json['maxDevices'], 1),
        devicesUsed: _int(json['devicesUsed'], 1),
        maxWidth: _int(json['maxWidth'], 1280),
        maxHeight: _int(json['maxHeight'], 720),
        maxFps: _int(json['maxFps'], 24),
        cloudMinutes: _int(json['cloudMinutes'], 0),
        status: _string(json['status'], 'active'),
      );
}

/// One day of studio usage. The day key is the UTC date from the service.
class UsageSnapshot {
  final String day;
  final int usedSeconds;
  final int limitSeconds;

  const UsageSnapshot({
    required this.day,
    required this.usedSeconds,
    required this.limitSeconds,
  });

  int get remainingSeconds => max(0, limitSeconds - usedSeconds);

  bool get exhausted => remainingSeconds <= 0;

  double get fraction {
    if (limitSeconds <= 0) return 0;
    return (usedSeconds / limitSeconds).clamp(0.0, 1.0);
  }

  UsageSnapshot plus(int seconds) => UsageSnapshot(
        day: day,
        usedSeconds: usedSeconds + max(0, seconds),
        limitSeconds: limitSeconds,
      );

  UsageSnapshot cappedAtLimit() => UsageSnapshot(
        day: day,
        usedSeconds: min(usedSeconds, limitSeconds),
        limitSeconds: limitSeconds,
      );

  Map<String, dynamic> toJson() => {
        'day': day,
        'usedSeconds': usedSeconds,
        'limitSeconds': limitSeconds,
      };

  factory UsageSnapshot.fromJson(Map<String, dynamic> json) => UsageSnapshot(
        day: _string(json['day'], _todayKey()),
        usedSeconds: _int(json['usedSeconds'], 0),
        limitSeconds: _int(json['limitSeconds'], 0),
      );
}

String todayKey() => _todayKey();

/// Normalizes a cached usage snapshot for [entitlement].
///
/// Daily plans start a fresh counter when the cached UTC day is stale. A
/// single-use pass is a lifetime allowance, so its total is kept across days
/// and only the server can exhaust it.
///
/// [today] overrides the UTC day key for tests.
UsageSnapshot normalizeUsage(
  UsageSnapshot? usage,
  Entitlement entitlement, {
  String? today,
}) {
  final day = today ?? todayKey();
  final limit = entitlement.dailyLimitSeconds;
  if (entitlement.isSingleUse) {
    return UsageSnapshot(
      day: (usage?.day.isNotEmpty ?? false) ? usage!.day : day,
      usedSeconds: usage?.usedSeconds ?? 0,
      limitSeconds:
          (usage?.limitSeconds ?? 0) > 0 ? usage!.limitSeconds : limit,
    );
  }
  if (usage == null || usage.day != day) {
    return UsageSnapshot(day: day, usedSeconds: 0, limitSeconds: limit);
  }
  return UsageSnapshot(
    day: usage.day,
    usedSeconds: usage.usedSeconds,
    limitSeconds: usage.limitSeconds > 0 ? usage.limitSeconds : limit,
  );
}

String _todayKey() {
  final now = DateTime.now().toUtc();
  final month = now.month.toString().padLeft(2, '0');
  final day = now.day.toString().padLeft(2, '0');
  return '${now.year}-$month-$day';
}

/// The activation/refresh response: a signed token plus its decoded summary.
class LicenseActivation {
  final String token;
  final Entitlement entitlement;
  final UsageSnapshot usage;

  const LicenseActivation({
    required this.token,
    required this.entitlement,
    required this.usage,
  });

  factory LicenseActivation.fromJson(Map<String, dynamic> json) {
    final entitlement = json['entitlement'];
    final usage = json['usage'];
    if (entitlement is! Map || usage is! Map) {
      throw const FormatException(
          'The license service returned no entitlement.');
    }
    return LicenseActivation(
      token: _string(json['token']),
      entitlement: Entitlement.fromJson(entitlement.cast<String, dynamic>()),
      usage: UsageSnapshot.fromJson(usage.cast<String, dynamic>()),
    );
  }
}

/// Everything that needs to survive an app restart for offline use.
class LicenseSnapshot {
  final String deviceId;
  final String deviceName;
  final String token;
  final Entitlement? entitlement;
  final UsageSnapshot? usage;
  final DateTime? lastSyncedAt;
  final bool onboardingComplete;

  const LicenseSnapshot({
    required this.deviceId,
    this.deviceName = '',
    this.token = '',
    this.entitlement,
    this.usage,
    this.lastSyncedAt,
    this.onboardingComplete = false,
  });

  factory LicenseSnapshot.fresh() => LicenseSnapshot(
        deviceId: newDeviceId(),
        deviceName: defaultDeviceName(),
      );

  bool get hasToken => token.isNotEmpty;

  LicenseSnapshot copyWith({
    String? deviceName,
    String? token,
    Entitlement? entitlement,
    UsageSnapshot? usage,
    DateTime? lastSyncedAt,
    bool? onboardingComplete,
    bool clearEntitlement = false,
    bool clearUsage = false,
  }) =>
      LicenseSnapshot(
        deviceId: deviceId,
        deviceName: deviceName ?? this.deviceName,
        token: token ?? this.token,
        entitlement:
            clearEntitlement ? null : (entitlement ?? this.entitlement),
        usage: clearUsage ? null : (usage ?? this.usage),
        lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
        onboardingComplete: onboardingComplete ?? this.onboardingComplete,
      );

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'token': token,
        'entitlement': entitlement?.toJson(),
        'usage': usage?.toJson(),
        'lastSyncedAt': lastSyncedAt?.toIso8601String(),
        'onboardingComplete': onboardingComplete,
      };

  factory LicenseSnapshot.fromJson(Map<String, dynamic> json) {
    final entitlement = json['entitlement'];
    final usage = json['usage'];
    return LicenseSnapshot(
      deviceId: _string(json['deviceId']).isEmpty
          ? newDeviceId()
          : _string(json['deviceId']),
      deviceName: _string(json['deviceName'], defaultDeviceName()),
      token: _string(json['token']),
      entitlement: entitlement is Map
          ? Entitlement.fromJson(entitlement.cast<String, dynamic>())
          : null,
      usage: usage is Map
          ? UsageSnapshot.fromJson(usage.cast<String, dynamic>())
          : null,
      lastSyncedAt: _parseDate(json['lastSyncedAt']),
      onboardingComplete: json['onboardingComplete'] == true,
    );
  }
}

/// Best-effort human-readable device label. It is cosmetic; the persisted
/// random device id is what binds the entitlement.
String defaultDeviceName() => 'Windows PC';

/// The phase the app uses to decide whether Start Studio is allowed.
enum LicensePhase { loading, unlicensed, active, expired, revoked, error }

class LicenseState {
  final LicensePhase phase;
  final Entitlement? entitlement;
  final UsageSnapshot? usage;
  final String? message;
  final bool busy;
  final bool offline;
  final DateTime? lastSyncedAt;

  const LicenseState({
    this.phase = LicensePhase.loading,
    this.entitlement,
    this.usage,
    this.message,
    this.busy = false,
    this.offline = false,
    this.lastSyncedAt,
  });

  const LicenseState.unlicensed()
      : phase = LicensePhase.unlicensed,
        entitlement = null,
        usage = null,
        message = null,
        busy = false,
        offline = false,
        lastSyncedAt = null;

  bool get isActive => phase == LicensePhase.active;

  bool get canStartStudio =>
      isActive && entitlement != null && usage != null && !usage!.exhausted;

  int get remainingSeconds => usage?.remainingSeconds ?? 0;

  String get startBlockMessage {
    final ent = entitlement;
    final kind = (ent?.isSingleUse ?? false) ? 'pass' : 'subscription';
    return switch (phase) {
      LicensePhase.loading => 'Checking your license. Try again in a moment.',
      LicensePhase.unlicensed => 'Activate a code before starting the studio. '
          'Open Settings → Account and enter your code.',
      LicensePhase.expired =>
        'Your $kind expired${ent == null ? '' : ' on ${formatDate(ent.expiresAt)}'}. '
            'Enter a new code in Settings → Account.',
      LicensePhase.revoked =>
        'This $kind has been revoked. Contact support or activate a new code.',
      LicensePhase.error =>
        message ?? 'Your $kind could not be checked. Open Settings → Account.',
      LicensePhase.active => usage == null
          ? 'Your usage could not be loaded. Refresh in Settings → Account.'
          : ent?.exhaustedMessage ??
              'Your studio time is used up. Activate a new code to keep going.',
    };
  }

  LicenseState copyWith({
    LicensePhase? phase,
    Entitlement? entitlement,
    UsageSnapshot? usage,
    String? message,
    bool clearMessage = false,
    bool? busy,
    bool? offline,
    DateTime? lastSyncedAt,
  }) =>
      LicenseState(
        phase: phase ?? this.phase,
        entitlement: entitlement ?? this.entitlement,
        usage: usage ?? this.usage,
        message: clearMessage ? null : (message ?? this.message),
        busy: busy ?? this.busy,
        offline: offline ?? this.offline,
        lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
      );
}

/// Formats a duration for the account panel ("2h 14m", "45m", "38s").
String formatRemaining(int seconds) {
  final clamped = max(0, seconds);
  final hours = clamped ~/ 3600;
  final minutes = (clamped % 3600) ~/ 60;
  if (hours > 0) return minutes > 0 ? '${hours}h ${minutes}m' : '${hours}h';
  if (minutes > 0) return '${minutes}m';
  return '${clamped}s';
}

String formatDate(DateTime value) {
  final local = value.toLocal();
  final month = local.month.toString().padLeft(2, '0');
  final day = local.day.toString().padLeft(2, '0');
  return '${local.year}-$month-$day';
}

String formatDateTime(DateTime value) {
  final local = value.toLocal();
  final hour = local.hour.toString().padLeft(2, '0');
  final minute = local.minute.toString().padLeft(2, '0');
  return '${formatDate(value)} $hour:$minute';
}
