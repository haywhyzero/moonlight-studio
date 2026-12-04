import 'package:flutter/material.dart';

/// The "moonlight" visual language: neutral charcoal/slate surfaces, a
/// restrained indigo accent, clear typography. Deliberately no gradients,
/// neon glows, or decorative card stacks.
///
/// This file is the single place colour, radius, spacing and component
/// decisions live, so the rest of the UI never hardcodes a `Color` value.
class MoonlightPalette {
  static const background = Color(0xFF0D0F12);
  static const surface = Color(0xFF14171C);
  static const surfaceRaised = Color(0xFF1A1E24);
  static const surfaceSunken = Color(0xFF090B0E);
  static const surfaceHover = Color(0xFF20252C);
  static const border = Color(0xFF272C34);
  static const borderStrong = Color(0xFF343A44);

  static const accentPrimary = Color(0xFF7C8CF8);
  static const accentPrimarySoft = Color(0xFF23283F);
  static const accentSecondary = Color(0xFFA99AF7);

  static const textPrimary = Color(0xFFECEEF2);
  static const textSecondary = Color(0xFF9AA2AE);
  static const textTertiary = Color(0xFF697280);

  static const success = Color(0xFF5FD4A6);
  static const warning = Color(0xFFE8B15B);
  static const danger = Color(0xFFE86B6B);
  static const cloud = Color(0xFF6FC4D8);
}

class MoonlightRadius {
  static const small = 6.0;
  static const medium = 9.0;
  static const large = 12.0;
  static const pill = 999.0;
}

class MoonlightSpacing {
  static const xxs = 4.0;
  static const xs = 8.0;
  static const sm = 12.0;
  static const md = 16.0;
  static const lg = 24.0;
  static const xl = 32.0;
}

ThemeData buildMoonlightTheme() {
  final base = ThemeData.dark(useMaterial3: true);
  const scheme = ColorScheme.dark(
    primary: MoonlightPalette.accentPrimary,
    onPrimary: Colors.white,
    secondary: MoonlightPalette.accentSecondary,
    onSecondary: Colors.white,
    surface: MoonlightPalette.surface,
    onSurface: MoonlightPalette.textPrimary,
    surfaceContainerHighest: MoonlightPalette.surfaceRaised,
    outline: MoonlightPalette.border,
    error: MoonlightPalette.danger,
    onError: Colors.white,
  );

  final textTheme = base.textTheme
      .apply(
        bodyColor: MoonlightPalette.textPrimary,
        displayColor: MoonlightPalette.textPrimary,
      )
      .copyWith(
        headlineSmall: const TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.2,
          color: MoonlightPalette.textPrimary,
        ),
        titleLarge: const TextStyle(
          fontSize: 17,
          fontWeight: FontWeight.w600,
          color: MoonlightPalette.textPrimary,
        ),
        titleMedium: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: MoonlightPalette.textPrimary,
        ),
        titleSmall: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.2,
          color: MoonlightPalette.textPrimary,
        ),
        bodyLarge: const TextStyle(
          fontSize: 14,
          height: 1.4,
          color: MoonlightPalette.textPrimary,
        ),
        bodyMedium: const TextStyle(
          fontSize: 13,
          height: 1.45,
          color: MoonlightPalette.textPrimary,
        ),
        bodySmall: const TextStyle(
          fontSize: 12,
          height: 1.4,
          color: MoonlightPalette.textSecondary,
        ),
        labelLarge: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
        labelMedium: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.8,
          color: MoonlightPalette.textSecondary,
        ),
        labelSmall: const TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.6,
          color: MoonlightPalette.textTertiary,
        ),
      );

  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor: MoonlightPalette.background,
    canvasColor: MoonlightPalette.background,
    dividerColor: MoonlightPalette.border,
    textTheme: textTheme,
    visualDensity: VisualDensity.standard,
    splashFactory: InkRipple.splashFactory,
    cardTheme: CardThemeData(
      color: MoonlightPalette.surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.large),
        side: const BorderSide(color: MoonlightPalette.border),
      ),
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: MoonlightPalette.background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      titleSpacing: 20,
      foregroundColor: MoonlightPalette.textPrimary,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: MoonlightPalette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 24,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.large),
        side: const BorderSide(color: MoonlightPalette.border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: MoonlightPalette.surfaceSunken,
      isDense: true,
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      hintStyle: const TextStyle(
        color: MoonlightPalette.textTertiary,
        fontSize: 13,
      ),
      helperStyle: const TextStyle(
        color: MoonlightPalette.textTertiary,
        fontSize: 11,
      ),
      errorStyle: const TextStyle(
        color: MoonlightPalette.danger,
        fontSize: 11,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        borderSide: const BorderSide(color: MoonlightPalette.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        borderSide: const BorderSide(color: MoonlightPalette.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        borderSide: const BorderSide(color: MoonlightPalette.accentPrimary),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        borderSide: const BorderSide(color: MoonlightPalette.danger),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: MoonlightPalette.accentPrimary,
        foregroundColor: Colors.white,
        disabledBackgroundColor: MoonlightPalette.surfaceRaised,
        disabledForegroundColor: MoonlightPalette.textTertiary,
        elevation: 0,
        minimumSize: const Size(0, 40),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: MoonlightPalette.textPrimary,
        minimumSize: const Size(0, 38),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        side: const BorderSide(color: MoonlightPalette.border),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: MoonlightPalette.accentPrimary,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MoonlightRadius.small),
        ),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: MoonlightPalette.textSecondary,
        hoverColor: MoonlightPalette.surfaceHover,
        highlightColor: MoonlightPalette.surfaceHover,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MoonlightRadius.small),
        ),
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: MoonlightPalette.border,
      thickness: 1,
      space: 1,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: MoonlightPalette.surfaceRaised,
        borderRadius: BorderRadius.circular(MoonlightRadius.small),
        border: Border.all(color: MoonlightPalette.border),
      ),
      textStyle: const TextStyle(
        color: MoonlightPalette.textPrimary,
        fontSize: 12,
      ),
      waitDuration: const Duration(milliseconds: 500),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: MoonlightPalette.surfaceRaised,
      contentTextStyle: const TextStyle(
        color: MoonlightPalette.textPrimary,
        fontSize: 13,
      ),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        side: const BorderSide(color: MoonlightPalette.border),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? Colors.white
            : MoonlightPalette.textTertiary,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? MoonlightPalette.accentPrimary
            : MoonlightPalette.surfaceRaised,
      ),
      trackOutlineColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? MoonlightPalette.accentPrimary
            : MoonlightPalette.borderStrong,
      ),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: MoonlightPalette.accentPrimary,
      linearTrackColor: MoonlightPalette.surfaceRaised,
      circularTrackColor: MoonlightPalette.surfaceRaised,
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor:
          WidgetStateProperty.all(MoonlightPalette.borderStrong),
      radius: const Radius.circular(4),
      thickness: WidgetStateProperty.all(6),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: MoonlightPalette.surfaceRaised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(MoonlightRadius.medium),
        side: const BorderSide(color: MoonlightPalette.border),
      ),
      textStyle: const TextStyle(
        color: MoonlightPalette.textPrimary,
        fontSize: 13,
      ),
    ),
  );
}
