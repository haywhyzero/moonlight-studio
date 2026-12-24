import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:system_tray/system_tray.dart';
import 'package:window_manager/window_manager.dart';

/// Windows system-tray presence: a tray icon plus close-to-tray behaviour.
///
/// Enabled through the "Minimize to tray" general setting. When on, closing
/// the window hides it and the tray icon (left-click or the Show menu entry)
/// brings it back, keeping the virtual camera and microphone alive in the
/// background. Everything is a no-op on other platforms and before [init].
class TrayService {
  TrayService._();

  static final TrayService instance = TrayService._();

  static const String _menuShow = 'Show Moonlight Studio';
  static const String _menuExit = 'Exit';

  final SystemTray _tray = SystemTray();
  bool _initialized = false;
  bool _trayActive = false;
  bool _minimizeEnabled = false;
  String? _iconPath;

  /// Call once from `main()` after the bindings exist.
  Future<void> init({required bool minimizeEnabled}) async {
    if (!Platform.isWindows) return;
    _minimizeEnabled = minimizeEnabled;
    _initialized = true;
    try {
      await windowManager.ensureInitialized();
      windowManager.addListener(_CloseListener(this));
      await _applyTray();
    } catch (error) {
      debugPrint('Tray init skipped: $error');
    }
  }

  /// Apply a change to the "Minimize to tray" setting.
  Future<void> setMinimizeEnabled(bool enabled) async {
    if (!_initialized) return;
    _minimizeEnabled = enabled;
    try {
      await _applyTray();
    } catch (error) {
      debugPrint('Tray update skipped: $error');
    }
  }

  Future<void> _applyTray() async {
    // Prevent-close must track the tray setting: while it is off, a
    // pending intercept would make close() re-fire onWindowClose in a
    // loop and the window hangs instead of exiting.
    await windowManager.setPreventClose(_minimizeEnabled);
    if (!_minimizeEnabled) {
      // Toggling the setting off while hidden to tray would destroy the icon
      // with no way back; bring the window forward instead.
      final visible = await windowManager.isVisible();
      if (!visible) {
        await _showWindow();
      }
    }
    if (_minimizeEnabled && !_trayActive) {
      await _createTray();
    } else if (!_minimizeEnabled && _trayActive) {
      _destroyTray();
    }
  }

  Future<void> _createTray() async {
    final icon = await _extractIcon();
    if (icon == null) return;
    await _tray.initSystemTray(
      title: 'Moonlight Studio',
      toolTip: 'Moonlight Studio',
      iconPath: icon,
    );
    final menu = Menu();
    await menu.buildFrom(<MenuItemBase>[
      MenuItemLabel(
        label: _menuShow,
        onClicked: (_) => _showWindow(),
      ),
      MenuItemLabel(
        label: _menuExit,
        onClicked: (_) => _exit(),
      ),
    ]);
    await _tray.setContextMenu(menu);
    _tray.registerSystemTrayEventHandler((event) {
      if (event == 'click' || event == 'double-click') {
        _showWindow();
      }
    });
    _trayActive = true;
  }

  void _destroyTray() {
    _tray.destroy();
    _trayActive = false;
  }

  Future<void> _showWindow() async {
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> handleClose() async {
    if (_minimizeEnabled) {
      await windowManager.hide();
    } else {
      await windowManager.close();
    }
  }

  Future<void> _exit() async {
    _destroyTray();
    await windowManager.setPreventClose(false);
    await windowManager.close();
  }

  /// The tray icon must be a file path on Windows; the bundled .ico asset
  /// is copied to a stable location in the support directory once.
  Future<String?> _extractIcon() async {
    if (_iconPath != null) return _iconPath;
    try {
      final data = await rootBundle.load('assets/branding/tray.ico');
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}${Platform.pathSeparator}tray.ico');
      await file.writeAsBytes(
        data.buffer.asUint8List(),
        flush: true,
      );
      _iconPath = file.path;
      return _iconPath;
    } catch (error) {
      debugPrint('Tray icon unavailable: $error');
      return null;
    }
  }
}

class _CloseListener extends WindowListener {
  _CloseListener(this._service);

  final TrayService _service;

  @override
  Future<void> onWindowClose() async {
    await _service.handleClose();
  }
}