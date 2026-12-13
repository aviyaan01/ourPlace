// End-to-end private messaging between three separate users (A, B, C), each
// on their own simulated phone (own SQLite database, own identity keys, own
// secure storage), talking through one shared relay that stands in for the
// server. Exercises the real registration, encryption, relay, sync and inbox
// code paths; nothing here is seeded demo data.
import 'dart:convert';

import 'package:chatbox/core/utils/id_utils.dart';
import 'package:chatbox/database/app_database.dart';
import 'package:chatbox/database/local_database.dart';
import 'package:chatbox/models/conversation.dart';
import 'package:chatbox/models/message.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/models/user_account.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/repositories/conversation_repository.dart';
import 'package:chatbox/services/auth_service.dart';
import 'package:chatbox/services/chat_service.dart';
import 'package:chatbox/services/encryption_service.dart';
import 'package:chatbox/services/inbox_store.dart';
import 'package:chatbox/services/sealed_inbox_relay_service.dart';
import 'package:chatbox/services/secure_storage_service.dart';
import 'package:chatbox/services/user_directory_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// One user's phone.
class _Phone {
  final String username;
  final AppDatabase db = AppDatabase(NativeDatabase.memory());
  final StandardE2EEEncryptionService keys = StandardE2EEEncryptionService();
  final InMemorySecureStorageService storage = InMemorySecureStorageService();
  late LocalChatRepository chat;
  late User user;

  _Phone(this.username);

  /// LocalDatabase is a process-wide singleton in the app; switching the
  /// underlying database simulates picking up this user's phone. The inbox
  /// cache is cleared too, as it would be on a fresh app start.
  LocalDatabase activate() {
    final local = LocalDatabase(database: db);
    LocalConversationRepository(database: local).resetForTesting();
    return local;
  }

  LocalAuthService auth() => LocalAuthService(
        database: activate(),
        encryptionService: keys,
        secureStorage: storage,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late InMemoryInboxStore server;
  late InMemoryUserDirectoryService directory;
  late _Phone a;
  late _Phone b;
  late _Phone c;

  /// Each phone talks to the shared server through its own sealed relay,
  /// which seals with and opens using that phone's identity key.
  SealedInboxRelayService relayFor(_Phone phone) => SealedInboxRelayService(
        store: server,
        encryption: phone.keys,
        directory: directory,
      );

  LocalChatRepository chatFor(_Phone phone) => LocalChatRepository(
        database: phone.activate(),
        chatService: ChatService(relayService: relayFor(phone)),
        encryptionService: phone.keys,
      );

  Future<String> uidOf(_Phone phone) async =>
      (await directory.lookupProfile(phone.username))!.accountId;

  Future<List<Conversation>> inboxOf(_Phone phone) {
    final local = phone.activate();
    return LocalConversationRepository(database: local)
        .getConversations(currentUserId: phone.username);
  }

  setUp(() async {
    server = InMemoryInboxStore();
    directory = InMemoryUserDirectoryService();
    DefaultUserDirectoryService().setDelegate(directory);

    a = _Phone('@usera');
    b = _Phone('@userb');
    c = _Phone('@userc');
    for (final phone in [a, b, c]) {
      phone.user = await phone.auth().register(
            username: phone.username,
            password: 'Password123!',
          );
      phone.chat = chatFor(phone);
    }
  });

  tearDown(() async {
    for (final phone in [a, b, c]) {
      phone.activate();
      await LocalAuthService().signOut();
      await phone.db.close();
    }
  });

  test('A, B and C: private one-to-one messaging with isolation and persistence', () async {
    // 0. Every user registered for real and is discoverable in the directory.
    for (final phone in [a, b, c]) {
      final profile = await directory.lookupProfile(phone.username);
      expect(profile, isNotNull, reason: '${phone.username} should be discoverable');
      expect(profile!.publicIdentityKey, isNotEmpty);
    }
    // No demo conversations for anyone.
    for (final phone in [a, b, c]) {
      expect(await inboxOf(phone), isEmpty, reason: '${phone.username} inbox must start empty');
    }

    // 1. A starts a conversation with B (found via the directory).
    a.activate();
    final bProfile = (await directory.lookupProfile('@userb'))!;
    final conv = await LocalConversationRepository().startOrGetConversation(
      partner: User(id: bProfile.accountId, username: bProfile.username, displayName: 'Userb'),
      currentUserId: a.username,
    );
    expect(conv.id, Conversation.idFor('@usera', '@userb'));
    final aInboxAfterStart = await inboxOf(a);
    expect(aInboxAfterStart.map((c) => c.partner.username), ['@userb']);

    // 3. A sends a message to B.
    a.activate();
    final hello = ChatMessage(
      id: IdUtils.newId('msg'),
      senderId: a.username,
      recipientId: b.username,
      text: 'Hi B, this is A',
      timestamp: DateTime.now().subtract(const Duration(seconds: 5)),
    );
    await a.chat.sendMessage(hello);

    // The server only holds sealed blobs: no text, no sender identity.
    final onServer = jsonEncode(server.rawRecords(await uidOf(b)));
    expect(server.rawRecords(await uidOf(b)), isNotEmpty);
    expect(onServer, isNot(contains('Hi B, this is A')));
    expect(onServer, isNot(contains('usera')));
    expect(onServer, isNot(contains(await uidOf(a))));

    // 2 + 4. B's relay listener delivers it; B's inbox now shows A.
    b.activate();
    final bReceived = await b.chat.syncPendingRelayMessages(b.username);
    expect(bReceived.map((m) => m.text), contains('Hi B, this is A'));
    final bInbox = await inboxOf(b);
    expect(bInbox.map((c) => c.partner.username), ['@usera']);
    expect(bInbox.single.lastMessage?.text, 'Hi B, this is A');
    expect(bInbox.single.unreadCount, 1);
    expect(bInbox.single.id, conv.id, reason: 'both sides share one conversation id');

    // 5. B replies.
    b.activate();
    final reply = ChatMessage(
      id: IdUtils.newId('msg'),
      senderId: b.username,
      recipientId: a.username,
      text: 'Hey A, got it!',
      timestamp: DateTime.now(),
    );
    await b.chat.sendMessage(reply);

    // 6. A receives the reply; preview updates to the latest message.
    a.activate();
    final aReceived = await a.chat.syncPendingRelayMessages(a.username);
    expect(aReceived.map((m) => m.text), contains('Hey A, got it!'));
    final aInbox = await inboxOf(a);
    expect(aInbox.single.partner.username, '@userb');
    expect(aInbox.single.lastMessage?.text, 'Hey A, got it!');

    // 7. C sees nothing of A <-> B: no inbound envelopes, empty inbox,
    //    no stored messages with either of them.
    c.activate();
    expect(await c.chat.syncPendingRelayMessages(c.username), isEmpty);
    expect(await inboxOf(c), isEmpty);
    c.activate();
    expect(await c.chat.getMessages(a.username, currentUserId: c.username), isEmpty);
    expect(await c.chat.getMessages(b.username, currentUserId: c.username), isEmpty);

    // Chat messages were purged from the relay after delivery (ACK). Only
    // receipts not yet picked up by the other side may remain.
    expect(
      (await relayFor(b).fetchPendingMessages(b.username)).where((e) => !e.isSignalEnvelope),
      isEmpty,
    );
    expect(
      (await relayFor(a).fetchPendingMessages(a.username)).where((e) => !e.isSignalEnvelope),
      isEmpty,
    );

    // 8 + 9. A "closes and reopens the app": fresh repositories, same phone.
    final reopened = chatFor(a);
    final history = await reopened.getMessages(b.username, currentUserId: a.username);
    final ordered = [...history]..sort((x, y) => x.timestamp.compareTo(y.timestamp));
    expect(ordered.map((m) => m.text).toList(), ['Hi B, this is A', 'Hey A, got it!']);
    expect(ordered.first.senderId, a.username);
    expect(ordered.last.senderId, b.username);
    final reopenedInbox = await inboxOf(a);
    expect(reopenedInbox.map((c) => c.partner.username), ['@userb']);

    // 10. Still no predefined / dummy conversations anywhere.
    for (final phone in [a, b, c]) {
      final names = (await inboxOf(phone)).map((c) => c.partner.username).toSet();
      expect(names.intersection({'@twilight', '@sarah', '@rahim', '@elena'}), isEmpty);
    }
  });

  test('A started-but-empty conversation survives an app restart', () async {
    a.activate();
    await LocalConversationRepository().startOrGetConversation(
      partner: User(id: 'acc_c', username: c.username, displayName: 'Userc'),
      currentUserId: a.username,
    );
    // Restart: in-memory inbox cache cleared, database kept.
    final inbox = await inboxOf(a);
    expect(inbox.map((c) => c.partner.username), ['@userc']);
    expect(inbox.single.lastMessage, isNull);
  });

  test('Session is restored after restart and only cleared by explicit sign out', () async {
    // Simulate restart: drop the in-memory session, keep secure storage + DB.
    final auth = a.auth();
    await auth.signOut();
    expect(await auth.getCurrentUser(), isNull, reason: 'explicit sign out ends the session');

    await auth.login(username: a.username, password: 'Password123!');
    final storedName = await a.storage.read('active_session_username');
    expect(storedName, a.username);
    // Only the username is persisted; the password never is.
    for (final key in ['password', 'active_session_password']) {
      expect(await a.storage.read(key), isNull);
    }

    final restoredByFreshLookup = await LocalAuthService().getCurrentUser();
    expect(restoredByFreshLookup?.username, a.username);
  });

  test('Directory public key takes priority over stale local UserAccounts key', () async {
    // Seed a stale local account row for @userb on phone A (e.g. @userb once
    // logged in on A, then moved to phone B and rotated their directory key).
    final localA = a.activate();
    final staleAccount = UserAccount.create(
      accountId: 'stale_uid_b',
      username: b.username,
      plaintextPassword: 'Password123!',
      publicIdentityKey: 'STALE_LOCAL_KEY_DO_NOT_USE==',
    );
    await localA.saveAccount(staleAccount);

    final msg = ChatMessage(
      id: IdUtils.newId('msg'),
      senderId: a.username,
      recipientId: b.username,
      text: 'Hello fresh directory key!',
      timestamp: DateTime.now(),
    );
    await a.chat.sendMessage(msg);

    // Phone B must decrypt cleanly using its real key (not the stale local one).
    b.activate();
    final received = await b.chat.syncPendingRelayMessages(b.username);
    expect(received.map((m) => m.text), contains('Hello fresh directory key!'));
  });
}
