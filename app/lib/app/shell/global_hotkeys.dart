import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hotkey_manager/hotkey_manager.dart';

import '../../features/studio/studio_providers.dart';

/// Global (system-scope) keyboard shortcuts, registered once the shell is up.
///
/// The bindings live here so they can grow without touching the UI: today
/// Ctrl+Shift+S toggles the studio session. Hotkeys silently do nothing when
/// their prerequisites are missing (e.g. no session running, no devices
/// chosen) so they never fight the transport bar.
class GlobalHotkeys {
  GlobalHotkeys(this._ref);

  final Ref _ref;
  bool _registered = false;

  static final HotKey _toggleSession = HotKey(
    key: LogicalKeyboardKey.keyS,
    modifiers: const [
      HotKeyModifier.control,
      HotKeyModifier.shift,
    ],
    scope: HotKeyScope.system,
  );

  Future<void> register() async {
    if (_registered) return;
    _registered = true;
    await HotKeyManager.instance.register(
      _toggleSession,
      keyDownHandler: (_) => _toggleSessionStartStop(),
    );
  }

  void _toggleSessionStartStop() {
    final controller = _ref.read(studioControllerProvider.notifier);
    final snapshot = _ref.read(studioControllerProvider);
    final status = snapshot.status;
    if (status.isBusy) return;
    if (status.isActive) {
      controller.stop();
      return;
    }
    final camera = _ref.read(selectedCameraProvider);
    final mic = _ref.read(selectedMicrophoneProvider);
    if (camera == null || mic == null) return;
    controller.start(camera: camera, microphone: mic);
  }

  Future<void> dispose() async {
    if (!_registered) return;
    _registered = false;
    await HotKeyManager.instance.unregister(_toggleSession);
  }
}

final globalHotkeysProvider = Provider<GlobalHotkeys>((ref) {
  final hotkeys = GlobalHotkeys(ref);
  ref.onDispose(hotkeys.dispose);
  return hotkeys;
});