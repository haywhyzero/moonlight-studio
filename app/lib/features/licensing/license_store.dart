import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'license_models.dart';

/// Persists the activated entitlement and usage cache in `license.json`.
///
/// The signed entitlement token is deliberately kept out of `settings.json`:
/// settings are treated as shareable preferences, while this file is the
/// device's activation record. It contains no card data; the token is a
/// signed, device-bound summary that the service can revoke.
class LicenseStore {
  final File? _file;
  LicenseSnapshot _initial;
  Future<void> _writeQueue = Future<void>.value();

  LicenseStore.file(File file, {LicenseSnapshot? initial})
      : _file = file,
        _initial = _withHostname(initial ?? LicenseSnapshot.fresh());

  LicenseStore.memory({LicenseSnapshot? initial})
      : _file = null,
        _initial = _withHostname(initial ?? LicenseSnapshot.fresh());

  LicenseSnapshot get initial => _initial;

  String? get path => _file?.path;

  static Future<LicenseStore> open() async {
    try {
      final dir = await getApplicationSupportDirectory();
      await dir.create(recursive: true);
      final file = File('${dir.path}${Platform.pathSeparator}license.json');
      final store = LicenseStore.file(file);
      await store.reload();
      return store;
    } catch (error) {
      // ignore: avoid_print
      print('[license] persistence unavailable: $error');
      return LicenseStore.memory();
    }
  }

  Future<void> reload() async {
    final file = _file;
    if (file == null || !file.existsSync()) return;
    try {
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final snapshot =
            LicenseSnapshot.fromJson(decoded.cast<String, dynamic>());
        // Fill in a friendly name for records created before the field existed.
        _initial = snapshot.deviceName.isEmpty
            ? snapshot.copyWith(deviceName: _hostname())
            : snapshot;
      }
    } catch (error) {
      // A corrupt activation file means the user must reactivate, but the rest
      // of the app still starts. Keep a copy for diagnosis.
      try {
        final backup =
            File('${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}');
        await file.copy(backup.path);
      } catch (_) {}
      // ignore: avoid_print
      print('[license] could not parse license.json: $error');
    }
  }

  Future<void> write(LicenseSnapshot snapshot) {
    _initial = snapshot;
    final file = _file;
    if (file == null) return Future<void>.value();
    _writeQueue = _writeQueue.then((_) async {
      final tmp = File('${file.path}.tmp');
      try {
        await tmp.writeAsString(
          const JsonEncoder.withIndent('  ').convert(snapshot.toJson()),
          flush: true,
        );
        if (file.existsSync()) await file.delete();
        await tmp.rename(file.path);
      } catch (error) {
        // ignore: avoid_print
        print('[license] could not save license.json: $error');
        try {
          if (tmp.existsSync()) await tmp.delete();
        } catch (_) {}
      }
    });
    return _writeQueue;
  }

  Future<void> clear() async {
    _initial = LicenseSnapshot(
      deviceId: _initial.deviceId,
      deviceName: _initial.deviceName,
      onboardingComplete: _initial.onboardingComplete,
    );
    final file = _file;
    if (file == null) return Future<void>.value();
    try {
      if (file.existsSync()) await file.delete();
    } catch (error) {
      // ignore: avoid_print
      print('[license] could not delete license.json: $error');
    }
  }

  static String _hostname() {
    try {
      final host = Platform.localHostname.trim();
      return host.isEmpty ? defaultDeviceName() : host;
    } catch (_) {
      return defaultDeviceName();
    }
  }

  static LicenseSnapshot _withHostname(LicenseSnapshot snapshot) =>
      snapshot.deviceName.isEmpty
          ? snapshot.copyWith(deviceName: _hostname())
          : snapshot;
}
