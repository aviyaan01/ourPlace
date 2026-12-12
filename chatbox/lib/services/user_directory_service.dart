import 'dart:async';
import 'package:chatbox/core/config/app_environment.dart';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';

/// The only data the directory holds about a user: who they are and the
/// public key to encrypt to. No last-seen time, no push token.
class DirectoryProfile {
  final String accountId;
  final String username;
  final String publicIdentityKey;

  const DirectoryProfile({
    required this.accountId,
    required this.username,
    required this.publicIdentityKey,
  });

  Map<String, dynamic> toJson() => {
        'accountId': accountId,
        'username': username,
        'publicIdentityKey': publicIdentityKey,
      };

  factory DirectoryProfile.fromJson(Map<String, dynamic> json) => DirectoryProfile(
        accountId: json['accountId'] as String? ?? json['uid'] as String? ?? '',
        username: json['username'] as String? ?? '',
        publicIdentityKey: json['publicIdentityKey'] as String? ?? '',
      );

  DirectoryProfile copyWith({
    String? accountId,
    String? username,
    String? publicIdentityKey,
  }) {
    return DirectoryProfile(
      accountId: accountId ?? this.accountId,
      username: username ?? this.username,
      publicIdentityKey: publicIdentityKey ?? this.publicIdentityKey,
    );
  }
}

/// Username -> public key registry. Lookup is by exact username only: there
/// is deliberately no way to list or prefix-search users.
abstract class UserDirectoryService {
  /// Publish or update this user's public identity.
  Future<void> publishProfile(DirectoryProfile profile);

  /// Look up a user's public identity by exact username. With [fresh], skip
  /// any local cache and read the server copy.
  Future<DirectoryProfile?> lookupProfile(String username, {bool fresh = false});

  /// Look up the account uid claimed for an exact username.
  Future<String?> lookupUidByUsername(String username);
}

/// In-memory cache entry for individual user profiles (TTL 60 seconds)
class _ProfileCacheEntry {
  final DirectoryProfile profile;
  final DateTime timestamp;

  _ProfileCacheEntry(this.profile, this.timestamp);

  bool get isExpired =>
      DateTime.now().difference(timestamp) > const Duration(seconds: 60);
}

/// In-memory implementation for tests and isolated offline execution
class InMemoryUserDirectoryService implements UserDirectoryService {
  final Map<String, DirectoryProfile> _directory = {};

  InMemoryUserDirectoryService([Map<String, DirectoryProfile>? initial]) {
    if (initial != null) {
      for (final profile in initial.values) {
        publishProfile(profile);
      }
    }
  }

  @override
  Future<void> publishProfile(DirectoryProfile profile) async {
    _directory[HashUtils.rawUsername(profile.username)] = profile;
  }

  @override
  Future<DirectoryProfile?> lookupProfile(String username, {bool fresh = false}) async {
    return _directory[HashUtils.rawUsername(username)];
  }

  @override
  Future<String?> lookupUidByUsername(String username) async {
    return _directory[HashUtils.rawUsername(username)]?.accountId;
  }
}

/// Production implementation on Firebase Realtime Database:
/// `/directory/@name = {accountId, username, publicIdentityKey}` and
/// `/usernames/name = uid`. Both are read one child at a time.
class FirebaseUserDirectoryService implements UserDirectoryService {
  final FirebaseDatabase _database;
  final FirebaseAuth _auth;

  final Map<String, _ProfileCacheEntry> _profileCache = {};
  final Map<String, String> _uidCache = {};

  static const int _maxCacheEntries = 100;

  FirebaseUserDirectoryService({
    FirebaseDatabase? database,
    FirebaseAuth? auth,
  })  : _database = database ?? _defaultDatabase(),
        _auth = auth ?? _defaultAuth();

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

  static FirebaseAuth _defaultAuth() {
    try {
      return FirebaseAuth.instanceFor(app: Firebase.app());
    } catch (_) {
      return FirebaseAuth.instance;
    }
  }

  void _trimCache<K, V>(Map<K, V> cache) {
    if (cache.length > _maxCacheEntries) {
      final keysToRemove = cache.keys.take(cache.length - _maxCacheEntries).toList();
      for (final key in keysToRemove) {
        cache.remove(key);
      }
    }
  }

  String _sanitizeKey(String username) {
    return HashUtils.normalizeUsername(username).replaceAll(RegExp(r'[^a-zA-Z0-9_@]'), '_');
  }

  DatabaseReference _dirRef(String username) {
    return _database.ref('directory').child(_sanitizeKey(username));
  }

  @override
  Future<void> publishProfile(DirectoryProfile profile) async {
    final currentUid = _auth.currentUser?.uid;
    final normalized = HashUtils.normalizeUsername(profile.username);
    final effective = (currentUid != null && currentUid.isNotEmpty)
        ? profile.copyWith(accountId: currentUid, username: normalized)
        : profile.copyWith(username: normalized);

    await _dirRef(effective.username).set(effective.toJson());

    final raw = HashUtils.rawUsername(effective.username);
    _profileCache[raw] = _ProfileCacheEntry(effective, DateTime.now());
    _uidCache[raw] = effective.accountId;
  }

  @override
  Future<DirectoryProfile?> lookupProfile(String username, {bool fresh = false}) async {
    final raw = HashUtils.rawUsername(username);
    if (raw.isEmpty) return null;

    final cached = _profileCache[raw];
    if (!fresh && cached != null && !cached.isExpired) return cached.profile;

    try {
      final snapshot = await _dirRef(username).get();
      if (snapshot.exists && snapshot.value is Map) {
        final profile = DirectoryProfile.fromJson(
          Map<String, dynamic>.from(snapshot.value as Map),
        );
        _profileCache[raw] = _ProfileCacheEntry(profile, DateTime.now());
        _trimCache(_profileCache);
        return profile;
      }
      return null;
    } catch (e) {
      debugPrint('FirebaseUserDirectoryService: lookupProfile error: $e');
      return null;
    }
  }

  @override
  Future<String?> lookupUidByUsername(String username) async {
    final clean = HashUtils.rawUsername(username);
    if (clean.isEmpty) return null;

    final cached = _uidCache[clean];
    if (cached != null && cached.isNotEmpty) return cached;

    try {
      final snap = await _database.ref('usernames').child(clean).get();
      if (snap.exists && snap.value != null) {
        final uid = snap.value.toString();
        _uidCache[clean] = uid;
        return uid;
      }
    } catch (e) {
      debugPrint('FirebaseUserDirectoryService: lookupUidByUsername error: $e');
    }
    return null;
  }
}

/// Chooses [FirebaseUserDirectoryService] in production and
/// [InMemoryUserDirectoryService] in test mode.
class DefaultUserDirectoryService implements UserDirectoryService {
  static final DefaultUserDirectoryService _instance = DefaultUserDirectoryService._internal();
  factory DefaultUserDirectoryService() => _instance;
  DefaultUserDirectoryService._internal();

  UserDirectoryService? _delegate;

  UserDirectoryService get delegate {
    if (_delegate != null) return _delegate!;
    if (AppEnvironment.isProduction) {
      _delegate = FirebaseUserDirectoryService();
    } else {
      _delegate = InMemoryUserDirectoryService();
    }
    return _delegate!;
  }

  @visibleForTesting
  void setDelegate(UserDirectoryService service) {
    _delegate = service;
  }

  @override
  Future<void> publishProfile(DirectoryProfile profile) => delegate.publishProfile(profile);

  @override
  Future<DirectoryProfile?> lookupProfile(String username, {bool fresh = false}) =>
      delegate.lookupProfile(username, fresh: fresh);

  @override
  Future<String?> lookupUidByUsername(String username) => delegate.lookupUidByUsername(username);
}
