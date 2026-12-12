// SealedInboxRelayService: every envelope is stored as an opaque sealed blob
// under the recipient's uid; the server never sees who sent it.
import 'dart:convert';

import 'package:chatbox/core/errors/app_exception.dart';
import 'package:chatbox/models/ephemeral_relay_envelope.dart';
import 'package:chatbox/services/encryption_service.dart';
import 'package:chatbox/services/inbox_store.dart';
import 'package:chatbox/services/sealed_inbox_relay_service.dart';
import 'package:chatbox/services/secure_storage_service.dart';
import 'package:chatbox/services/user_directory_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Directory whose lookups can be made to fail, like a network error.
class _FlakyDirectory extends InMemoryUserDirectoryService {
  bool failing = false;
  @override
  Future<DirectoryProfile?> lookupProfile(String username, {bool fresh = false}) async {
    if (failing) throw Exception('network down');
    return super.lookupProfile(username, fresh: fresh);
  }
}

/// Directory with a stale cache: returns the cached key unless asked fresh.
class _CachingDirectory extends InMemoryUserDirectoryService {
  final Map<String, DirectoryProfile> cache = {};
  @override
  Future<DirectoryProfile?> lookupProfile(String username, {bool fresh = false}) async {
    if (!fresh && cache.containsKey(username)) return cache[username];
    return super.lookupProfile(username, fresh: fresh);
  }
}

class _Phone {
  final String username;
  final String accountId;
  final StandardE2EEEncryptionService keys =
      StandardE2EEEncryptionService(secureStorage: InMemorySecureStorageService());
  late SealedInboxRelayService relay;

  _Phone(this.username, this.accountId);
}

DirectoryProfile _profile(String accountId, String username, String key) =>
    DirectoryProfile(accountId: accountId, username: username, publicIdentityKey: key);

void main() {
  late InMemoryInboxStore store;
  late InMemoryUserDirectoryService directory;
  late _Phone a;
  late _Phone b;
  late _Phone c;

  Future<void> publish(_Phone p) async {
    await directory.publishProfile(_profile(p.accountId, p.username, await p.keys.getPublicIdentityKey()));
  }

  EphemeralRelayEnvelope message(String from, String to, String body, {String? id}) =>
      EphemeralRelayEnvelope.create(
        id: id ?? 'msg_${DateTime.now().microsecondsSinceEpoch}',
        senderId: from,
        recipientId: to,
        ciphertextPayload: body,
      );

  setUp(() async {
    store = InMemoryInboxStore();
    directory = InMemoryUserDirectoryService();
    a = _Phone('@usera', 'uid_a');
    b = _Phone('@userb', 'uid_b');
    c = _Phone('@userc', 'uid_c');
    for (final p in [a, b, c]) {
      await p.keys.initializeUserKeys(p.accountId);
      await publish(p);
      p.relay = SealedInboxRelayService(store: store, encryption: p.keys, directory: directory);
    }
  });

  test('A to B round trip', () async {
    await a.relay.enqueueMessage(message('@usera', '@userb', 'E2EE_BLOB', id: 'msg_1'));
    final got = await b.relay.fetchPendingMessages('@userb');
    expect(got.single.id, 'msg_1');
    expect(got.single.senderId, '@usera');
    expect(got.single.recipientId, '@userb');
    expect(got.single.ciphertextPayload, 'E2EE_BLOB');
    expect(got.single.pushId, isNotNull);
  });

  test('server record has no sender identifiers', () async {
    await a.relay.enqueueMessage(message('@usera', '@userb', 'E2EE_BLOB'));
    final raw = jsonEncode(store.rawRecords('uid_b'));
    for (final leak in ['@usera', 'usera', 'uid_a', await a.keys.getPublicIdentityKey(), 'E2EE_BLOB']) {
      expect(raw, isNot(contains(leak)), reason: 'server must not see $leak');
    }
    expect(store.rawRecords('uid_b').values.single.keys.toSet(), {'c', 'x'});
  });

  test('signals are sealed too and short-lived', () async {
    final before = DateTime.now().toUtc();
    await a.relay.enqueueMessage(EphemeralRelayEnvelope.typing(
      senderId: '@usera',
      recipientId: '@userb',
      isTyping: true,
      ttl: const Duration(hours: 1),
    ));
    final record = store.rawRecords('uid_b').values.single;
    expect(record.keys.toSet(), {'c', 'x'});
    expect(jsonEncode(record), isNot(contains('typing')));
    final cap = before.add(const Duration(minutes: 2, seconds: 1)).millisecondsSinceEpoch;
    expect(record['x'] as int, lessThanOrEqualTo(cap));
  });

  test('message ttl is clamped to 47h', () async {
    final before = DateTime.now().toUtc();
    await a.relay.enqueueMessage(EphemeralRelayEnvelope.create(
      id: 'msg_long',
      senderId: '@usera',
      recipientId: '@userb',
      ciphertextPayload: 'x',
      ttl: const Duration(days: 30),
    ));
    final x = store.rawRecords('uid_b').values.single['x'] as int;
    expect(x, lessThanOrEqualTo(before.add(const Duration(hours: 47, seconds: 1)).millisecondsSinceEpoch));
  });

  test('forged sender claim is dropped', () async {
    // C seals a blob that claims to come from @usera.
    await c.relay.enqueueMessage(message('@usera', '@userb', 'forged'));
    expect(await b.relay.fetchPendingMessages('@userb'), isEmpty);
    expect(store.rawRecords('uid_b'), isEmpty, reason: 'forged record is removed');
  });

  test('stale sender key is dropped', () async {
    await a.relay.enqueueMessage(message('@usera', '@userb', 'old key'));
    // A reinstalls: new key published under the same username.
    final reinstalled = StandardE2EEEncryptionService(secureStorage: InMemorySecureStorageService());
    await reinstalled.initializeUserKeys('uid_a');
    await directory.publishProfile(_profile('uid_a', '@usera', await reinstalled.getPublicIdentityKey()));

    expect(await b.relay.fetchPendingMessages('@userb'), isEmpty);
  });

  test('malformed and legacy records are skipped', () async {
    store.putRaw('uid_b', {'senderUsername': '@x', 'ciphertext': 'y'});
    store.putRaw('uid_b', {'c': 'not json', 'x': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch});
    await a.relay.enqueueMessage(message('@usera', '@userb', 'good', id: 'msg_good'));

    final got = await b.relay.fetchPendingMessages('@userb');
    expect(got.map((e) => e.id), ['msg_good']);
    expect(store.rawRecords('uid_b').length, 1, reason: 'bad records are removed');
  });

  test('expired records are removed on read', () async {
    await store.put('uid_b', 'whatever', DateTime.now().toUtc().subtract(const Duration(minutes: 1)));
    expect(await b.relay.fetchPendingMessages('@userb'), isEmpty);
    expect(store.rawRecords('uid_b'), isEmpty);
  });

  test('unknown recipient fails closed', () async {
    await expectLater(
      a.relay.enqueueMessage(message('@usera', '@nobody', 'x')),
      throwsA(isA<SecurityException>()),
    );
  });

  test('ack removes record', () async {
    await a.relay.enqueueMessage(message('@usera', '@userb', 'x', id: 'msg_ack'));
    await b.relay.fetchPendingMessages('@userb');
    expect(await b.relay.acknowledgeAndPurge('msg_ack', recipientId: '@userb'), isTrue);
    expect(await b.relay.getPendingQueueCount('@userb'), 0);
  });

  test('ack of unknown message returns false', () async {
    expect(await b.relay.acknowledgeAndPurge('msg_none', recipientId: '@userb'), isFalse);
  });

  test('watch emits on new message', () async {
    final stream = b.relay.watchPendingMessages('@userb');
    final expectation = expectLater(
      stream,
      emitsThrough(predicate<List<EphemeralRelayEnvelope>>((l) => l.any((e) => e.id == 'msg_w'))),
    );
    await Future<void>.delayed(Duration.zero);
    await a.relay.enqueueMessage(message('@usera', '@userb', 'x', id: 'msg_w'));
    await expectation;
  });

  test('C cannot read messages sent to B', () async {
    await a.relay.enqueueMessage(message('@usera', '@userb', 'secret'));
    expect(await c.relay.fetchPendingMessages('@userc'), isEmpty);
  });

  group('directory is exact-lookup only', () {
    test('partial username finds nothing', () async {
      await directory.publishProfile(_profile('uid_alice', '@alice', 'KEY'));
      expect(await directory.lookupProfile('ali'), isNull);
      expect(await directory.lookupProfile('@alice'), isNotNull);
    });

    test('published profile has exactly three fields', () {
      expect(_profile('uid_x', '@x', 'KEY').toJson().keys.toSet(),
          {'accountId', 'username', 'publicIdentityKey'});
    });
  });

  group('review fixes', () {
    test('a directory outage keeps the message for later instead of deleting it', () async {
      final flaky = _FlakyDirectory();
      for (final p in [a, b]) {
        await flaky.publishProfile(_profile(p.accountId, p.username, await p.keys.getPublicIdentityKey()));
      }
      final sender = SealedInboxRelayService(store: store, encryption: a.keys, directory: flaky);
      final receiver = SealedInboxRelayService(
        store: store,
        encryption: b.keys,
        directory: flaky,
        resolveOwnUid: (_) async => 'uid_b',
      );
      await sender.enqueueMessage(message('@usera', '@userb', 'keep me', id: 'msg_keep'));

      flaky.failing = true;
      expect(await receiver.fetchPendingMessages('@userb'), isEmpty);
      expect(store.rawRecords('uid_b'), hasLength(1), reason: 'not deleted on a transient error');

      flaky.failing = false;
      expect((await receiver.fetchPendingMessages('@userb')).single.id, 'msg_keep');
    });

    test('a stale cached sender key is re-checked fresh before dropping', () async {
      final caching = _CachingDirectory();
      for (final p in [a, b]) {
        await caching.publishProfile(_profile(p.accountId, p.username, await p.keys.getPublicIdentityKey()));
      }
      // Bob's cache still holds a key A no longer uses (A reinstalled).
      caching.cache['@usera'] = _profile('uid_a', '@usera', 'OLD_KEY');
      final sender = SealedInboxRelayService(store: store, encryption: a.keys, directory: caching);
      final receiver = SealedInboxRelayService(store: store, encryption: b.keys, directory: caching);
      await sender.enqueueMessage(message('@usera', '@userb', 'new key msg', id: 'msg_new'));

      expect((await receiver.fetchPendingMessages('@userb')).single.id, 'msg_new');
    });

    test('keys not loaded yet keeps the message', () async {
      await a.relay.enqueueMessage(message('@usera', '@userb', 'x', id: 'msg_wait'));
      final unloaded = StandardE2EEEncryptionService(secureStorage: InMemorySecureStorageService());
      final receiver = SealedInboxRelayService(store: store, encryption: unloaded, directory: directory);
      expect(await receiver.fetchPendingMessages('@userb'), isEmpty);
      expect(store.rawRecords('uid_b'), hasLength(1));
    });

    test('own inbox uid comes from the resolver when the directory cannot answer', () async {
      final flaky = _FlakyDirectory();
      await flaky.publishProfile(_profile('uid_a', '@usera', await a.keys.getPublicIdentityKey()));
      await flaky.publishProfile(_profile('uid_b', '@userb', await b.keys.getPublicIdentityKey()));
      final receiver = SealedInboxRelayService(
        store: store,
        encryption: b.keys,
        directory: flaky,
        resolveOwnUid: (_) async => 'uid_b',
      );
      flaky.failing = true;
      final stream = receiver.watchPendingMessages('@userb');
      final events = <List<EphemeralRelayEnvelope>>[];
      final sub = stream.listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      flaky.failing = false;
      await a.relay.enqueueMessage(message('@usera', '@userb', 'x', id: 'msg_live'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(events.expand((l) => l).map((e) => e.id), contains('msg_live'));
      await sub.cancel();
    });

    test('all watchers of one inbox see the same signal from a single fetch', () async {
      final seen1 = <String>[];
      final seen2 = <String>[];
      final s1 = b.relay.watchPendingMessages('@userb').listen((l) => seen1.addAll(l.map((e) => e.id)));
      final s2 = b.relay.watchPendingMessages('@userb').listen((l) => seen2.addAll(l.map((e) => e.id)));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final typing = EphemeralRelayEnvelope.typing(senderId: '@usera', recipientId: '@userb', isTyping: true);
      await a.relay.enqueueMessage(typing);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(seen1, contains(typing.id));
      expect(seen2, contains(typing.id));
      expect(b.relay.fetchCount, lessThanOrEqualTo(3), reason: 'one shared fetch per change, not one per watcher');
      await s1.cancel();
      await s2.cancel();
    });
  });
}
