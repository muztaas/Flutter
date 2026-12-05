import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kThemeModeKey = 'theme.mode';
const _kTextScaleKey = 'theme.textScale';

// Helpers to persist settings
Future<void> persistThemeMode(ThemeMode mode) async {
  final prefs = await SharedPreferences.getInstance();
  final s = mode == ThemeMode.light
      ? 'light'
      : mode == ThemeMode.dark
      ? 'dark'
      : 'system';
  await prefs.setString(_kThemeModeKey, s);
}

Future<void> persistTextScale(double scale) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setDouble(_kTextScaleKey, scale);
}

ThemeData buildLightTheme() {
  const seed = Color(0xFF1565C0);
  final colorScheme = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: Brightness.light,
  );
  return ThemeData(
    colorScheme: colorScheme,
    snackBarTheme: SnackBarThemeData(
      backgroundColor: colorScheme.surface.withValues(alpha: 0.6),
      contentTextStyle: TextStyle(color: colorScheme.onSurface),
    ),
    useMaterial3: true,
  );
}

ThemeData buildDarkTheme() {
  const seed = Color(0xFF1565C0);
  final colorScheme = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: Brightness.dark,
  );
  return ThemeData(
    colorScheme: colorScheme,
    snackBarTheme: SnackBarThemeData(
      backgroundColor: colorScheme.surface.withValues(alpha: 0.88),
      contentTextStyle: TextStyle(color: colorScheme.onSurface),
    ),
    useMaterial3: true,
  );
}
