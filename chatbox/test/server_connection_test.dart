import 'package:chatbox/core/config/app_environment.dart';
import 'package:chatbox/database/app_database.dart';
import 'package:chatbox/database/local_database.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/models/user_account.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/screens/inbox/inbox_screen.dart';
import 'package:chatbox/screens/profile/profile_screen.dart';
import 'package:chatbox/services/server_connection_service.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() {
    AppEnvironment.setEnvironment(EnvironmentType.mockTest);
    ServerConnectionService.instance.resetForTest();
  });

  group('ServerConnectionService & UI Status Tests', () {
    test('defaults to testing mode when AppEnvironment is mockTest', () {
      AppEnvironment.setEnvironment(EnvironmentType.mockTest);
      ServerConnectionService.instance.resetForTest();

      final status = ServerConnectionService.instance.currentStatus;
      expect(status.mode, ServerConnectionMode.testing);
      expect(status.statusLabel, 'Test Mode');
      expect(status.isFullyConnected, isFalse);
    });

    test('transitions cleanly between offline, localOnly, and connected in production mode', () async {
      AppEnvironment.setEnvironment(EnvironmentType.production);
      final svc = ServerConnectionService.instance;
      svc.resetForTest();

      final emitted = <ServerConnectionStatus>[];
      final sub = svc.statusStream.listen(emitted.add);

      expect(svc.currentStatus.mode, ServerConnectionMode.offline);
      expect(svc.currentStatus.statusLabel, 'Offline');

      // WiFi/RTDB socket connected, but Firebase Auth missing (CONFIGURATION_NOT_FOUND)
      svc.markAuthConfigurationMissing();
      svc.updateForTest(rtdbConnected: true, firebaseAuthenticated: false);
      expect(svc.currentStatus.mode, ServerConnectionMode.localOnly);
      expect(svc.currentStatus.statusLabel, 'Auth Required');
      expect(svc.currentStatus.detailMessage,
          "Server sign-in isn't enabled for this project yet. You can use the app on this phone, but you can't reach other people until it is.");
      expect(svc.currentStatus.detailMessage, isNot(contains('WiFi')));

      // Signed out while the server is reachable
      svc.clearAuthConfigurationMissing();
      svc.updateForTest(rtdbConnected: true, firebaseAuthenticated: false);
      expect(svc.currentStatus.detailMessage,
          'Connected to the server, but not signed in. Sign out and sign in again.');

      // Firebase Auth succeeds
      svc.clearAuthConfigurationMissing();
      svc.updateForTest(
        rtdbConnected: true,
        firebaseAuthenticated: true,
        firebaseUid: 'uid_test_123',
      );
      expect(svc.currentStatus.mode, ServerConnectionMode.connected);
      expect(svc.currentStatus.statusLabel, 'Connected');
      expect(svc.currentStatus.isFullyConnected, isTrue);

      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(emitted.length, greaterThanOrEqualTo(3));
    });

    testWidgets('InboxScreen renders connection pill in production and opens diagnostic dialog', (tester) async {
      ServerConnectionService.instance.resetForTest();
      ServerConnectionService.instance.markAuthConfigurationMissing();
      ServerConnectionService.instance.updateForTest(
        mode: ServerConnectionMode.localOnly,
        rtdbConnected: true,
        firebaseAuthenticated: false,
      );

      final appDb = AppDatabase(NativeDatabase.memory());
      final db = LocalDatabase(database: appDb);
      final repo = LocalChatRepository(database: db);
      final user = User(
        id: 'acc_1',
        username: '@alice',
        displayName: 'Alice',
        isCurrentUser: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: InboxScreen(
            currentUser: user,
            chatRepository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final pill = find.byKey(const ValueKey('server_connection_pill'));
      expect(pill, findsOneWidget);
      expect(find.text('Auth Required'), findsOneWidget);

      await tester.tap(pill);
      await tester.pumpAndSettle();

      expect(find.text('Server: Auth Required'), findsOneWidget);
      expect(find.textContaining("Server sign-in isn't enabled"), findsOneWidget);
      expect(find.text('Reconnect'), findsOneWidget);

      await appDb.close();
    });

    testWidgets('ProfileScreen displays Server Connection card and status badge', (tester) async {
      ServerConnectionService.instance.resetForTest();
      ServerConnectionService.instance.updateForTest(
        mode: ServerConnectionMode.connected,
        rtdbConnected: true,
        firebaseAuthenticated: true,
        firebaseUid: 'uid_alice',
      );

      final user = User(
        id: 'uid_alice',
        username: '@alice',
        displayName: 'Alice',
        isCurrentUser: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ProfileScreen(currentUser: user),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Server Connection'),
        200,
      );
      expect(find.text('Server Connection'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_server_status_badge')), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('Check & Reconnect Server'), findsOneWidget);
    });

    test('LocalDatabase.replaceAccountId atomically upgrades local acc_ ID to Firebase UID', () async {
      final appDb = AppDatabase(NativeDatabase.memory());
      final db = LocalDatabase(database: appDb);
      final original = UserAccount.create(
        accountId: 'acc_12345_678',
        username: '@bob',
        plaintextPassword: 'Password123!',
        publicIdentityKey: 'pub_key_bob',
      );
      await db.saveAccount(original);

      final upgraded = original.copyWith(accountId: 'firebase_uid_bob');
      await db.replaceAccountId('acc_12345_678', upgraded);

      expect(await db.getAccountById('acc_12345_678'), isNull);
      final fetched = await db.getAccountByUsername('@bob');
      expect(fetched, isNotNull);
      expect(fetched!.accountId, 'firebase_uid_bob');
      expect(fetched.publicIdentityKey, 'pub_key_bob');

      await appDb.close();
    });
  });
}
