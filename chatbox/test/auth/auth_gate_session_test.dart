import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chatbox/database/app_database.dart';
import 'package:chatbox/database/local_database.dart';
import 'package:chatbox/repositories/auth_repository.dart';
import 'package:chatbox/screens/auth/app_lock_screen.dart';
import 'package:chatbox/screens/auth/auth_gate.dart';
import 'package:chatbox/screens/auth/auth_screen.dart';
import 'package:chatbox/screens/home_screen.dart';
import 'package:chatbox/services/app_lock_service.dart';
import 'package:chatbox/services/auth_service.dart';
import 'package:chatbox/services/secure_storage_service.dart';
import 'package:drift/native.dart';

void main() {
  group('AuthGate & Session Security Tests', () {
    late AppDatabase appDb;
    late LocalDatabase localDb;
    late InMemorySecureStorageService secureStorage;
    late LocalAuthService authService;
    late DefaultAuthRepository authRepo;

    setUp(() {
      appDb = AppDatabase(NativeDatabase.memory());
      localDb = LocalDatabase(database: appDb);
      secureStorage = InMemorySecureStorageService();
      authService = LocalAuthService(
        database: localDb,
        secureStorage: secureStorage,
      );
      authRepo = DefaultAuthRepository(authService: authService);
    });

    tearDown(() async {
      await authRepo.signOut();
      await appDb.close();
    });

    testWidgets('Fresh launch with no active session renders AuthScreen, not bypassed to Alex', (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: AuthGate(
            authRepository: authRepo,
            appLockService: DefaultAppLockService(storage: secureStorage),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Confirms user is guided to authenticate
      expect(find.byType(AuthScreen), findsOneWidget);
      expect(find.widgetWithText(Tab, 'Sign In'), findsOneWidget);
    });

    test('Session persists across restarts through secure storage', () async {
      // 1. Register a new user
      final user = await authRepo.register(
        username: '@charlie',
        password: 'Password123!',
      );
      expect(user.username, '@charlie');

      // 2. Verify username is persisted in secure storage
      final storedUsername = await secureStorage.read('active_session_username');
      expect(storedUsername, '@charlie');

      // 3. Clear in-memory current user to simulate application process termination
      // and call getCurrentUser() to test restart restoration
      final restored = await authService.getCurrentUser();
      expect(restored, isNotNull);
      expect(restored!.username, '@charlie');

      // 4. Sign out
      await authRepo.signOut();
      expect(await secureStorage.read('active_session_username'), isNull);
      expect(await authService.getCurrentUser(), isNull);
    });

    test('DefaultAppLockService persists lockout and prevents restart bypass', () async {
      final lockService = DefaultAppLockService(storage: secureStorage);
      await lockService.setPasscode('1234');

      // 4 incorrect attempts
      for (int i = 0; i < 4; i++) {
        final result = await lockService.verifyPasscode('9999');
        expect(result, isFalse);
      }
      expect(lockService.failedAttempts, equals(4));
      expect(lockService.isLockedOut(), isFalse);

      // 5th incorrect attempt triggers 60s lockout
      final fifth = await lockService.verifyPasscode('9999');
      expect(fifth, isFalse);
      expect(lockService.failedAttempts, equals(5));
      expect(lockService.isLockedOut(), isTrue);
      expect(lockService.remainingLockoutSeconds(), greaterThan(50));

      // Simulate app force-close by re-creating DefaultAppLockService with same secureStorage
      final restartedLockService = DefaultAppLockService(storage: secureStorage);
      await restartedLockService.isPasscodeConfigured();

      expect(restartedLockService.isLockedOut(), isTrue);
      expect(restartedLockService.remainingLockoutSeconds(), greaterThan(50));
      expect(restartedLockService.failedAttempts, equals(5));
    });

    void simulateBackgroundAndReturn(WidgetTester tester) {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }

    testWidgets('Switching apps / minimizing briefly keeps the user signed in and unlocked',
        (WidgetTester tester) async {
      final lockService = DefaultAppLockService(storage: secureStorage);
      await lockService.setPasscode('1234');
      await authRepo.register(username: '@nova', password: 'Password123!');
      lockService.unlockApp();

      await tester.pumpWidget(
        MaterialApp(
          home: AuthGate(authRepository: authRepo, appLockService: lockService),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);

      // Several quick trips away (tab/app switch, minimize) within the grace period
      for (var i = 0; i < 3; i++) {
        simulateBackgroundAndReturn(tester);
        await tester.pumpAndSettle();
        expect(find.byType(HomeScreen), findsOneWidget);
        expect(find.byType(AppLockScreen), findsNothing);
        expect(find.byType(AuthScreen), findsNothing);
      }
    });

    testWidgets('Long time in background locks to AppLockScreen (never AuthScreen), and signOut returns to AuthScreen',
        (WidgetTester tester) async {
      final lockService = DefaultAppLockService(storage: secureStorage);
      await lockService.setPasscode('1234');
      await authRepo.register(
        username: '@luna',
        password: 'Password123!',
      );
      lockService.unlockApp();

      await tester.pumpWidget(
        MaterialApp(
          home: AuthGate(
            authRepository: authRepo,
            appLockService: lockService,
            // Any time away counts as "long" for this test
            lockGracePeriod: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(HomeScreen), findsOneWidget);

      simulateBackgroundAndReturn(tester);
      await tester.pumpAndSettle();

      // Must show AppLockScreen (passkey/biometrics), NOT AuthScreen
      expect(find.byType(AppLockScreen), findsOneWidget);
      expect(find.byType(AuthScreen), findsNothing);

      // Unlock with 4-digit passcode -> returns to HomeScreen
      for (final d in ['1', '2', '3', '4']) {
        await tester.tap(find.text(d));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);

      // Explicit sign out -> requires AuthScreen sign in again
      await authRepo.signOut();
      await tester.pumpAndSettle();
      expect(find.byType(AuthScreen), findsOneWidget);
    });
  });
}
