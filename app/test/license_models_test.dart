import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/features/licensing/license_models.dart';

Entitlement _entitlement({
  String status = 'active',
  DateTime? expiresAt,
  int dailyHours = 4,
  int maxDevices = 3,
  int devicesUsed = 2,
  String term = 'monthly',
  String planId = 'studio',
  String planName = 'Studio',
}) =>
    Entitlement(
      id: 'ent-1',
      planId: planId,
      planName: planName,
      term: term,
      startsAt: DateTime.utc(2026, 1, 1),
      expiresAt: expiresAt ?? DateTime.utc(2099, 1, 1),
      dailyHours: dailyHours,
      maxDevices: maxDevices,
      devicesUsed: devicesUsed,
      status: status,
    );

void main() {
  group('UsageSnapshot', () {
    test('tracks the shared pool and caps at the plan limit', () {
      const usage = UsageSnapshot(
        day: '2026-05-01',
        usedSeconds: 3600,
        limitSeconds: 14400,
      );

      expect(usage.remainingSeconds, 10800);
      expect(usage.exhausted, isFalse);
      expect(usage.fraction, 0.25);
      expect(usage.plus(1800).usedSeconds, 5400);
      expect(
        usage.plus(20000).cappedAtLimit().usedSeconds,
        14400,
      );
      expect(usage.plus(20000).cappedAtLimit().exhausted, isTrue);
    });

    test('a different day in the cache is not trusted', () {
      const usage = UsageSnapshot(
        day: '2020-01-01',
        usedSeconds: 999,
        limitSeconds: 100,
      );
      expect(usage.exhausted, isTrue);
      expect(usage.fraction, 1.0);
    });
  });

  group('Entitlement', () {
    test('exposes the shared device count and term label', () {
      final entitlement = _entitlement();
      expect(entitlement.devicesUsed, 2);
      expect(entitlement.maxDevices, 3);
      expect(entitlement.dailyLimitSeconds, 4 * 3600);
      expect(entitlement.termLabel, 'Monthly');
      expect(entitlement.isActive, isTrue);
    });

    test('an expired or revoked entitlement is not active', () {
      expect(
        _entitlement(expiresAt: DateTime.utc(2000, 1, 1)).isActive,
        isFalse,
      );
      expect(_entitlement(status: 'revoked').isActive, isFalse);
    });

    test('round-trips JSON without losing the device counts', () {
      final entitlement = _entitlement();
      final parsed = Entitlement.fromJson(entitlement.toJson());
      expect(parsed.planName, 'Studio');
      expect(parsed.devicesUsed, 2);
      expect(parsed.maxDevices, 3);
      expect(parsed.dailyHours, 4);
      expect(parsed.expiresAt, entitlement.expiresAt);
    });
  });

  group('Single-use passes', () {
    Entitlement pass({int hours = 1}) => _entitlement(
          term: 'single_use',
          planId: 'bud_spark',
          planName: 'Spark Pass',
          dailyHours: hours,
          maxDevices: 1,
          devicesUsed: 1,
        );

    test('are detected from the term and labelled as a pass', () {
      expect(pass().isSingleUse, isTrue);
      expect(pass().termLabel, 'Single Pass');
      expect(_entitlement().isSingleUse, isFalse);
    });

    test('report lifetime hours rather than a daily reset', () {
      final message = pass().exhaustedMessage;
      expect(message, contains('Spark Pass'));
      expect(message, contains('used up'));
      expect(message, isNot(contains('resets')));
      expect(message, isNot(contains('Today')));
    });

    test('keep their used total when the UTC day changes', () {
      final normalized = normalizeUsage(
        const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 900,
          limitSeconds: 3600,
        ),
        pass(),
        today: '2026-05-02',
      );
      expect(normalized.usedSeconds, 900);
      expect(normalized.day, '2026-05-01');
      expect(normalized.remainingSeconds, 2700);
    });

    test('start at zero when nothing has been cached', () {
      final normalized = normalizeUsage(
        null,
        pass(hours: 2),
        today: '2026-05-01',
      );
      expect(normalized.usedSeconds, 0);
      expect(normalized.limitSeconds, 7200);
      expect(normalized.day, '2026-05-01');
    });

    test('block the studio with pass-specific wording when exhausted', () {
      final state = LicenseState(
        phase: LicensePhase.active,
        entitlement: pass(),
        usage: const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 3600,
          limitSeconds: 3600,
        ),
      );
      expect(state.canStartStudio, isFalse);
      expect(state.startBlockMessage, contains('Spark Pass'));
      expect(state.startBlockMessage, isNot(contains('resets')));
    });
  });

  group('normalizeUsage', () {
    test('daily plans reset when the cached day is stale', () {
      final normalized = normalizeUsage(
        const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 3600,
          limitSeconds: 14400,
        ),
        _entitlement(),
        today: '2026-05-02',
      );
      expect(normalized.usedSeconds, 0);
      expect(normalized.day, '2026-05-02');
      expect(normalized.limitSeconds, 14400);
    });

    test('daily plans keep same-day totals and fall back to the plan limit',
        () {
      final normalized = normalizeUsage(
        const UsageSnapshot(
          day: '2026-05-02',
          usedSeconds: 1200,
          limitSeconds: 0,
        ),
        _entitlement(dailyHours: 3),
        today: '2026-05-02',
      );
      expect(normalized.usedSeconds, 1200);
      expect(normalized.limitSeconds, 10800);
    });
  });

  group('LicenseSnapshot', () {
    test('round-trips the token, entitlement, usage, and device id', () {
      final snapshot = LicenseSnapshot(
        deviceId: 'device-a',
        deviceName: 'Studio PC',
        token: 'signed-token',
        entitlement: _entitlement(),
        usage: const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 3660,
          limitSeconds: 14400,
        ),
        lastSyncedAt: DateTime.utc(2026, 5, 1, 12),
        onboardingComplete: true,
      );

      final parsed = LicenseSnapshot.fromJson(snapshot.toJson());
      expect(parsed.deviceId, 'device-a');
      expect(parsed.deviceName, 'Studio PC');
      expect(parsed.token, 'signed-token');
      expect(parsed.hasToken, isTrue);
      expect(parsed.entitlement?.devicesUsed, 2);
      expect(parsed.usage?.usedSeconds, 3660);
      expect(parsed.onboardingComplete, isTrue);
    });

    test('a fresh snapshot gets a random device id and a name', () {
      final first = LicenseSnapshot.fresh();
      final second = LicenseSnapshot.fresh();
      expect(first.deviceId, isNotEmpty);
      expect(first.deviceId, isNot(second.deviceId));
      expect(first.deviceName, isNotEmpty);
      expect(first.hasToken, isFalse);
    });
  });

  group('LicenseState', () {
    test('only an active, unexhausted entitlement can start Studio', () {
      final active = LicenseState(
        phase: LicensePhase.active,
        entitlement: _entitlement(),
        usage: const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 60,
          limitSeconds: 14400,
        ),
      );
      expect(active.canStartStudio, isTrue);
      expect(active.remainingSeconds, 14340);

      final exhausted = active.copyWith(
        usage: const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 14400,
          limitSeconds: 14400,
        ),
      );
      expect(exhausted.canStartStudio, isFalse);
      expect(exhausted.startBlockMessage, contains('limit is used up'));
    });

    test('unlicensed and expired states explain how to recover', () {
      const unlicensed = LicenseState.unlicensed();
      expect(unlicensed.canStartStudio, isFalse);
      expect(unlicensed.startBlockMessage, contains('Settings → Account'));

      final expired = LicenseState(
        phase: LicensePhase.expired,
        entitlement: _entitlement(expiresAt: DateTime.utc(2020, 1, 1)),
        usage: const UsageSnapshot(
          day: '2026-05-01',
          usedSeconds: 0,
          limitSeconds: 14400,
        ),
      );
      expect(expired.canStartStudio, isFalse);
      expect(expired.startBlockMessage, contains('expired'));
    });
  });

  test('formatRemaining prefers hours then minutes', () {
    expect(formatRemaining(0), '0s');
    expect(formatRemaining(38), '38s');
    expect(formatRemaining(60), '1m');
    expect(formatRemaining(45 * 60), '45m');
    expect(formatRemaining(2 * 3600 + 14 * 60), '2h 14m');
    expect(formatRemaining(-10), '0s');
  });
}
