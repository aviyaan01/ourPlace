import 'dart:async';
import 'dart:convert';

import 'package:chatbox/core/errors/app_exception.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/core/utils/sealed_box.dart';
import 'package:chatbox/models/ephemeral_relay_envelope.dart';
import 'package:chatbox/services/encryption_service.dart';
import 'package:chatbox/services/inbox_store.dart';
import 'package:chatbox/services/relay_service.dart';
import 'package:chatbox/services/user_directory_service.dart';
import 'package:flutter/foundation.dart';

/// What to do with one stored inbox item after trying to open it.
enum _Outcome { deliver, keep, drop }

class _Opened {
  final _Outcome outcome;
  final EphemeralRelayEnvelope? envelope;
  const _Opened(this.outcome, [this.envelope]);
}

/// One live listener per inbox, shared by every watcher of that inbox, so a
/// new item is downloaded and opened once and all consumers see the same list.
class _SharedWatch {
  final StreamController<List<EphemeralRelayEnvelope>> controller =
      StreamController<List<EphemeralRelayEnvelope>>.broadcast();
  StreamSubscription<void>? changes;
  Timer? retry;
  List<EphemeralRelayEnvelope>? last;
  bool busy = false;
  bool again = false;
}

/// [RelayService] that stores every envelope (messages and signals alike) as
/// an authenticated sealed-sender blob under the recipient's uid.
///
/// The server sees `{c, x}` per item: no sender, no recipient username, no
/// type, no plaintext. The recipient opens the blob, then checks that the
/// sealing key matches the directory key of the sender the envelope claims;
/// anything that fails is deleted unseen.
class SealedInboxRelayService implements RelayService {
  final InboxStore _store;
  final EncryptionService _encryption;
  final UserDirectoryService _directory;

  /// Max lifetime of a stored item. Rules cap it at now + 48h (server clock);
  /// one hour of margin absorbs client clock skew.
  static const Duration maxTtl = Duration(hours: 47);

  /// Typing and presence are only useful for a moment.
  static const Duration signalTtl = Duration(minutes: 2);

  /// Resolves this device's own inbox uid (production: the Firebase Auth
  /// uid). Falls back to the directory entry for [recipientId].
  final Future<String?> Function(String recipientId)? _resolveOwnUid;

  /// messageId -> pushId for envelopes this instance has handed out.
  final Map<String, String> _pushIds = {};

  final Map<String, _SharedWatch> _watches = {};

  /// Number of full inbox reads, for tests.
  @visibleForTesting
  int fetchCount = 0;

  static const Duration _retryDelay = Duration(seconds: 5);

  SealedInboxRelayService({
    required InboxStore store,
    required EncryptionService encryption,
    required UserDirectoryService directory,
    Future<String?> Function(String recipientId)? resolveOwnUid,
  })  : _store = store,
        _encryption = encryption,
        _directory = directory,
        _resolveOwnUid = resolveOwnUid;

  @override
  Future<void> enqueueMessage(EphemeralRelayEnvelope envelope) async {
    final now = DateTime.now().toUtc();
    if (envelope.isExpired(now)) return;

    var recipient = await _directory.lookupProfile(envelope.recipientId);
    if (recipient == null ||
        recipient.accountId.isEmpty ||
        recipient.publicIdentityKey.isEmpty) {
      recipient = await _directory.lookupProfile(envelope.recipientId, fresh: true);
    }
    if (recipient == null ||
        recipient.accountId.isEmpty ||
        recipient.publicIdentityKey.isEmpty) {
      throw SecurityException(
        'Recipient ${envelope.recipientId} not found in directory',
        code: 'MISSING_SENDER_KEY',
      );
    }

    var expiresAt = envelope.expiresAt;
    final cap = now.add(
      envelope.isTypingSignal || envelope.isPresenceSignal ? signalTtl : maxTtl,
    );
    if (expiresAt.isAfter(cap)) expiresAt = cap;

    final inner = envelope.toJson()
      ..remove('senderUid')
      ..['expiresAt'] = expiresAt.millisecondsSinceEpoch
      ..['expires_at'] = expiresAt.toIso8601String();

    final sealed = await _encryption.seal(jsonEncode(inner), recipient.publicIdentityKey);
    await _store.put(recipient.accountId, sealed, expiresAt);
  }

  Future<String?> _ownUid(String recipientId) async {
    final resolver = _resolveOwnUid;
    if (resolver != null) {
      try {
        final uid = await resolver(recipientId);
        if (uid != null && uid.isNotEmpty) return uid;
      } catch (_) {}
    }
    try {
      final uid = (await _directory.lookupProfile(recipientId))?.accountId;
      return (uid == null || uid.isEmpty) ? null : uid;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<EphemeralRelayEnvelope>> fetchPendingMessages(String recipientId) async {
    final uid = await _ownUid(recipientId);
    if (uid == null) return const [];
    fetchCount++;

    final now = DateTime.now().toUtc();
    final me = HashUtils.normalizeUsername(recipientId);
    final result = <EphemeralRelayEnvelope>[];

    for (final record in await _store.list(uid)) {
      final opened = await _openRecord(record, now, me);
      switch (opened.outcome) {
        case _Outcome.drop:
          try {
            await _store.remove(uid, record.pushId);
          } catch (_) {}
        case _Outcome.keep:
          break;
        case _Outcome.deliver:
          final envelope = opened.envelope!;
          _pushIds[envelope.id] = record.pushId;
          result.add(envelope);
      }
    }

    result.sort((x, y) => x.timestamp.compareTo(y.timestamp));
    return result;
  }

  /// Decides each item's fate. Only permanent problems drop (delete) an item:
  /// expired, unopenable, not addressed to us, or sealed by a key that a
  /// fresh directory read proves is not the claimed sender's. Temporary
  /// problems (keys not loaded, directory unreachable) keep it for later.
  Future<_Opened> _openRecord(
    InboxRecord record,
    DateTime now,
    String me,
  ) async {
    if (record.sealed.isEmpty || record.expiresAt.isBefore(now)) {
      return const _Opened(_Outcome.drop);
    }

    final OpenedSeal opened;
    try {
      opened = await _encryption.open(record.sealed);
    } on SecurityException catch (e) {
      return _Opened(e.code == 'KEYS_NOT_LOADED' ? _Outcome.keep : _Outcome.drop);
    } catch (_) {
      return const _Opened(_Outcome.drop);
    }

    final EphemeralRelayEnvelope envelope;
    try {
      final inner = Map<String, dynamic>.from(jsonDecode(opened.plaintext) as Map);
      inner['_pushId'] = record.pushId;
      envelope = EphemeralRelayEnvelope.fromJson(inner);
    } catch (_) {
      return const _Opened(_Outcome.drop);
    }
    if (HashUtils.normalizeUsername(envelope.recipientId) != me) {
      return const _Opened(_Outcome.drop);
    }
    if (envelope.isExpired(now)) return const _Opened(_Outcome.drop);

    final verdict = await _verifySender(envelope.senderId, opened.senderPublicKey);
    if (verdict == _Outcome.deliver) return _Opened(_Outcome.deliver, envelope);
    if (verdict == _Outcome.drop) {
      debugPrint('SealedInbox: dropping item whose sender key does not match');
    }
    return _Opened(verdict);
  }

  Future<_Outcome> _verifySender(String senderId, String sealingKey) async {
    try {
      final cached = await _directory.lookupProfile(senderId);
      if (cached == null || cached.publicIdentityKey.isEmpty) return _Outcome.keep;
      if (cached.publicIdentityKey == sealingKey) return _Outcome.deliver;
      // Possibly a stale cache (sender reinstalled): ask the server.
      final fresh = await _directory.lookupProfile(senderId, fresh: true);
      if (fresh == null || fresh.publicIdentityKey.isEmpty) return _Outcome.keep;
      return fresh.publicIdentityKey == sealingKey ? _Outcome.deliver : _Outcome.drop;
    } catch (_) {
      return _Outcome.keep;
    }
  }

  @override
  Stream<List<EphemeralRelayEnvelope>> watchPendingMessages(String recipientId) {
    final key = HashUtils.normalizeUsername(recipientId);
    late StreamController<List<EphemeralRelayEnvelope>> view;
    StreamSubscription<List<EphemeralRelayEnvelope>>? viewSub;

    view = StreamController<List<EphemeralRelayEnvelope>>(
      onListen: () {
        final watch = _watches.putIfAbsent(key, () => _startWatch(recipientId, key));
        final last = watch.last;
        if (last != null) view.add(last);
        viewSub = watch.controller.stream.listen(view.add);
      },
      onCancel: () async {
        await viewSub?.cancel();
        final watch = _watches[key];
        if (watch != null && !watch.controller.hasListener) {
          _watches.remove(key);
          watch.retry?.cancel();
          await watch.changes?.cancel();
          await watch.controller.close();
        }
      },
    );
    return view.stream;
  }

  _SharedWatch _startWatch(String recipientId, String key) {
    final watch = _SharedWatch();

    Future<void> refresh() async {
      if (watch.busy) {
        watch.again = true;
        return;
      }
      watch.busy = true;
      try {
        do {
          watch.again = false;
          final items = await fetchPendingMessages(recipientId);
          watch.last = items;
          if (!watch.controller.isClosed) watch.controller.add(items);
        } while (watch.again);
      } catch (e) {
        debugPrint('SealedInbox: watch refresh failed: $e');
      } finally {
        watch.busy = false;
      }
    }

    Future<void> attach() async {
      if (watch.controller.isClosed || watch.changes != null) return;
      final uid = await _ownUid(recipientId);
      if (watch.controller.isClosed) return;
      if (uid == null) {
        // Not signed in / directory unreachable yet: try again shortly.
        watch.retry = Timer(_retryDelay, attach);
        return;
      }
      watch.changes = _store.changes(uid).listen(
        (_) => refresh(),
        onError: (Object e) {
          debugPrint('SealedInbox: inbox listener error: $e');
          watch.changes?.cancel();
          watch.changes = null;
          if (!watch.controller.isClosed) watch.retry = Timer(_retryDelay, attach);
        },
      );
      await refresh();
    }

    attach();
    return watch;
  }

  @override
  Future<bool> acknowledgeAndPurge(
    String messageId, {
    required String recipientId,
    String? pushId,
  }) async {
    final target = (pushId != null && pushId.isNotEmpty) ? pushId : _pushIds[messageId];
    if (target == null) return false;
    final uid = await _ownUid(recipientId);
    if (uid == null) return false;
    try {
      await _store.remove(uid, target);
      _pushIds.remove(messageId);
      return true;
    } catch (e) {
      debugPrint('SealedInbox: ack failed: $e');
      return false;
    }
  }

  @override
  Future<int> getPendingQueueCount(String recipientId) async {
    final uid = await _ownUid(recipientId);
    if (uid == null) return 0;
    return (await _store.list(uid)).length;
  }

  /// A client can only read its own inbox; expired items there are removed
  /// whenever it is read, and the 48h rule cap bounds everything else.
  @override
  Future<int> purgeExpiredMessages() async => 0;
}
