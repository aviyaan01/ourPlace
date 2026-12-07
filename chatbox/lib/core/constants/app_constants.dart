/// Application-wide constants adhering to Nest privacy principles
class AppConstants {
  static const String appName = 'Nest';
  static const String appTagline = 'Private • Anonymous • Local-first';

  // Identity Validation Rules
  static const int minUsernameLength = 3;
  static const int maxUsernameLength = 20;
  static const int minPasswordLength = 6;

  // Defaults
  static const String currentUserId = 'current_user';
  static const String databaseName = 'nest_chat';
  static const String firebaseDatabaseUrl =
      'https://ourplace-chat-default-rtdb.asia-southeast1.firebasedatabase.app';

  // Session & App Lock
  /// How long the app may sit in the background before the passcode lock
  /// re-engages. Short trips (switching apps, answering a call, a permission
  /// dialog) keep the session unlocked. Signing in is never required again
  /// unless the user logs out or the server revokes the session.
  static const Duration appLockGracePeriod = Duration(minutes: 5);

  // Persistence Keys
  static const String prefActiveUserId = 'nest_active_account_id';

  // Structured Logging Configuration
  static const bool enableDebugLogs = true;
}
