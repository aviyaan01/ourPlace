import 'package:flutter/material.dart';

/// Centralized theme tokens and styles adhering to Nest design aesthetics
class AppTheme {
  // Brand Palette
  static const Color background = Colors.black;
  static const Color surfaceCharcoal = Color(0xFF383838);
  static const Color chipBackground = Color(0xFF222222);
  static const Color chipBorder = Color(0xFF333333);
  static const Color textPrimary = Colors.white;
  static const Color textSecondary = Color(0xFFAAAAAA);
  static const Color textMuted = Colors.white54;
  static const Color accentBlue = Color(0xFF64B5F6);

  /// The single warm accent: couple features, unread counts, typing.
  static const Color rose = Color(0xFFFF6B8A);
  static const Color surfaceRaised = Color(0xFF161616);
  static const Color divider = Color(0xFF2A2A2A);
  static const Color danger = Color(0xFFFF6B6B);

  // High-Visibility Notification & Upper-Screen Banner Tokens
  static const Color notificationSurface = Color(0xFF1E1E26);
  static const Color notificationBorder = Color(0xFF4D4D62);
  static const Color notificationTextPrimary = Colors.white;
  static const Color notificationTextSecondary = Color(0xFFE2E2EC);
  static const Color notificationDiscreetGold = Color(0xFFFFB300);
  static const Color notificationLovePink = Color(0xFFFF4081);
  static const Color notificationChatBlue = Color(0xFF00E5FF);
  static const Color notificationSuccessGreen = Color(0xFF00E676);
  static const Color notificationBadgeBackground = Color(0xFF2A2A38);

  // Typography
  static const String fontFamily = 'Jost';

  /// Application dark theme configuration
  static ThemeData get darkTheme {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: background,
      colorScheme: const ColorScheme.dark(
        primary: Colors.white,
        surface: surfaceCharcoal,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? Colors.black : textSecondary,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? Colors.white : surfaceCharcoal,
        ),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: surfaceCharcoal,
        contentTextStyle: TextStyle(color: Colors.white),
        behavior: SnackBarBehavior.floating,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: background,
        elevation: 0,
      ),
    );
  }
}
