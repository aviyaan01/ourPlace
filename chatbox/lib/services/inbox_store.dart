import 'dart:async';

import 'package:chatbox/core/constants/app_constants.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';

/// One stored inbox item. The server only ever holds [sealed] (an opaque
/// sealed-sender blob) and [expiresAt]; [pushId] is the database key.
class InboxRecord {
  final String pushId;
  final String sealed;
  final DateTime expiresAt;

  const InboxRecord({
    required this.pushId,
    required this.sealed,
    required this.expiresAt,
  });
}

/// Per-recipient mailbox of sealed blobs, keyed by the recipient's uid.
abstract class InboxStore {
  /// Store a sealed blob for [uid]; returns the new push id.
  Future<String> put(String uid, String sealed, DateTime expiresAt);

  /// All records currently stored for [uid], oldest first. Records the store
  /// cannot parse come back with an empty [InboxRecord.sealed] so the caller
  /// can remove them.
  Future<List<InboxRecord>> list(String uid);

  /// Fires whenever a record is added to [uid]'s inbox.
  Stream<void> changes(String uid);

  /// Delete one record.
  Future<void> remove(String uid, String pushId);
}

InboxRecord _recordFrom(String pushId, Object? value) {
  if (value is Map && value['c'] is String && value['x'] is num) {
    return InboxRecord(
      pushId: pushId,
      sealed: value['c'] as String,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        (value['x'] as num).toInt(),
        isUtc: true,
      ),
    );
  }
  // Unparseable or legacy record: surface it so the owner deletes it.
  return InboxRecord(
    pushId: pushId,
    sealed: '',
    expiresAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

/// Hermetic in-memory [InboxStore] for tests and offline runs.
class InMemoryInboxStore implements InboxStore {
  final Map<String, Map<String, Map<String, Object?>>> _boxes = {};
  final Map<String, StreamController<void>> _controllers = {};
  int _counter = 0;

  StreamController<void> _controllerFor(String uid) =>
      _controllers.putIfAbsent(uid, () => StreamController<void>.broadcast());

  @override
  Future<String> put(String uid, String sealed, DateTime expiresAt) async {
    final pushId = 'p${(_counter++).toString().padLeft(8, '0')}';
    _boxes.putIfAbsent(uid, () => {})[pushId] = {
      'c': sealed,
      'x': expiresAt.millisecondsSinceEpoch,
    };
    _controllerFor(uid).add(null);
    return pushId;
  }

  /// Writes an arbitrary record, e.g. a legacy or malformed one.
  @visibleForTesting
  String putRaw(String uid, Map<String, Object?> record) {
    final pushId = 'p${(_counter++).toString().padLeft(8, '0')}';
    _boxes.putIfAbsent(uid, () => {})[pushId] = record;
    _controllerFor(uid).add(null);
    return pushId;
  }

  /// Exactly what the server would hold for [uid], keyed by push id.
  @visibleForTesting
  Map<String, Map<String, Object?>> rawRecords(String uid) =>
      Map.unmodifiable(_boxes[uid] ?? const {});

  @override
  Future<List<InboxRecord>> list(String uid) async {
    final box = _boxes[uid] ?? const {};
    final keys = box.keys.toList()..sort();
    return [for (final k in keys) _recordFrom(k, box[k])];
  }

  @override
  Stream<void> changes(String uid) => _controllerFor(uid).stream;

  @override
  Future<void> remove(String uid, String pushId) async {
    _boxes[uid]?.remove(pushId);
  }
}

/// Production [InboxStore] on Firebase Realtime Database at
/// `/inbox/{uid}/{pushId} = { c, x }`.
class FirebaseInboxStore implements InboxStore {
  final FirebaseDatabase _database;

  FirebaseInboxStore({FirebaseDatabase? database})
      : _database = database ?? _defaultDatabase();

  static FirebaseDatabase _defaultDatabase() {
    try {
      return FirebaseDatabase.instanceFor(
        app: Firebase.app(),
        databaseURL: AppConstants.firebaseDatabaseUrl,
      );
    } catch (_) {
      return FirebaseDatabase.instance;
    }
  }

  DatabaseReference _box(String uid) => _database.ref('inbox').child(uid);

  @override
  Future<String> put(String uid, String sealed, DateTime expiresAt) async {
    final ref = _box(uid).push();
    await ref.set({'c': sealed, 'x': expiresAt.millisecondsSinceEpoch});
    return ref.key!;
  }

  @override
  Future<List<InboxRecord>> list(String uid) async {
    final snap = await _box(uid).get();
    final value = snap.value;
    if (value is! Map) return const [];
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return [for (final k in keys) _recordFrom(k, value[k])];
  }

  @override
  Stream<void> changes(String uid) => _box(uid).onChildAdded.map((_) {});

  @override
  Future<void> remove(String uid, String pushId) => _box(uid).child(pushId).remove();
}
