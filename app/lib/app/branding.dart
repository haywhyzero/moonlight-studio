/// Application version shown in the sidebar and About surfaces.
///
/// Single source of truth: `version:` in pubspec.yaml. The installer build
/// passes it at compile time with `--dart-define=APP_VERSION=<version>`; a
/// plain `flutter build` falls back to [fallback] so the UI still shows a
/// version instead of a stale literal.
abstract final class AppVersion {
  static const String _defined = String.fromEnvironment(
    'APP_VERSION',
    defaultValue: '',
  );
  static const String fallback = '1.1.9';
  static const String current = _defined == '' ? fallback : _defined;
  static const String label = 'v$current';
}

/// Branding asset paths, kept in one place so a logo swap cannot miss a screen.
abstract final class BrandingAssets {
  /// Transparent moon/wave mark. Use this anywhere a compact logo is shown.
  static const mark = 'assets/branding/icon-nobg.png';

  /// Wide branded lockup used by the startup splash.
  static const splash = 'assets/branding/splash.png';
}
