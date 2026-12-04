import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'app_settings.dart';

/// Loads and saves [AppSettings] as a single JSON document in the app's
/// per-user support directory. Writes are atomic-ish (temp file + rename) so
/// a crash mid-write cannot leave a half-written settings file.
///
/// Secrets are not persisted; [CloudSettings.toJson] omits the auth token.
class SettingsStore {
  final File? _file;
  AppSettings _initial;
  Future<void> _writeQueue = Future<void>.value();

  SettingsStore.file(File file, {AppSettings initial = const AppSettings()})
      : _file = file,
        _initial = initial;

  SettingsStore.memory({AppSettings initial = const AppSettings()})
      : _file = null,
        _initial = initial;

  /// Settings available synchronously after [open]. The provider layer reads
  /// this during construction, so the app never renders a stale default and
  /// then flips to the persisted value a frame later.
  AppSettings get initial => _initial;

  /// The path shown in Settings > About. Null for the in-memory store.
  String? get path => _file?.path;

  static Future<SettingsStore> open() async {
    try {
      final dir = await getApplicationSupportDirectory();
      await dir.create(recursive: true);
      final file = File('${dir.path}${Platform.pathSeparator}settings.json');
      final store = SettingsStore.file(file);
      await store.reload();
      return store;
    } catch (error) {
      // A missing/read-only support directory must not stop the app. The
      // in-memory store keeps the session usable and is honest about not
      // persisting anything.
      // ignore: avoid_print
      print('[settings] persistence unavailable: $error');
      return SettingsStore.memory();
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
        _initial = AppSettings.fromJson(decoded.cast<String, dynamic>());
      }
    } catch (error) {
      // Keep the corrupt file for diagnosis instead of deleting the user's
      // preferences silently.
      try {
        final backup =
            File('${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}');
        await file.copy(backup.path);
      } catch (_) {
        // Best effort only.
      }
      // ignore: avoid_print
      print('[settings] could not parse settings.json: $error');
    }
  }

  Future<void> write(AppSettings settings) {
    _initial = settings;
    final file = _file;
    if (file == null) return Future<void>.value();

    // Serialize writes; rapid slider/toggle changes must not interleave.
    _writeQueue = _writeQueue.then((_) async {
      final tmp = File('${file.path}.tmp');
      try {
        await tmp.writeAsString(
          const JsonEncoder.withIndent('  ').convert(settings.toJson()),
          flush: true,
        );
        if (file.existsSync()) await file.delete();
        await tmp.rename(file.path);
      } catch (error) {
        // ignore: avoid_print
        print('[settings] could not save settings: $error');
        try {
          if (tmp.existsSync()) await tmp.delete();
        } catch (_) {}
      }
    });
    return _writeQueue;
  }
}
