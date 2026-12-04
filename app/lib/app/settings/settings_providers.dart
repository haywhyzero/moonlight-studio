import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_settings.dart';
import 'settings_store.dart';

/// Overridden in `main()` with the loaded on-disk store. The default is
/// in-memory so widget tests and a broken support directory still work.
final settingsStoreProvider =
    Provider<SettingsStore>((ref) => SettingsStore.memory());

class AppSettingsController extends StateNotifier<AppSettings> {
  AppSettingsController(this._store) : super(_store.initial);

  final SettingsStore _store;

  Future<void> save(AppSettings next) async {
    state = next;
    await _store.write(next);
  }

  Future<void> update(AppSettings Function(AppSettings current) change) =>
      save(change(state));
}

final appSettingsProvider =
    StateNotifierProvider<AppSettingsController, AppSettings>((ref) {
  final store = ref.watch(settingsStoreProvider);
  return AppSettingsController(store);
});
