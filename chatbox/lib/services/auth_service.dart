import 'dart:async';
import 'dart:math';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/core/errors/app_exception.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/core/utils/recovery_key_utils.dart';
import 'package:chatbox/database/local_database.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/models/user_account.dart';
import 'package:chatbox/services/access_throttling_service.dart';
import 'package:chatbox/services/encryption_service.dart';
import 'package:chatbox/services/secure_storage_service.dart';
import 'package:chatbox/services/server_connection_service.dart';
import 'package:chatbox/services/user_directory_service.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart' hide User;
import 'package:firebase_auth/firebase_auth.dart' as firebase_auth show User;
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';

/// Abstract service contract for anonymous identity authentication (Phase 6 & 9)
abstract class AuthService {
  Future<User?> getCurrentUser();
  Future<User> register({
    required String username,
    required String password,
    String? recoveryKey,
  });
  Future<User> login({required String username, required String password});
  Future<void> signOut();
  Future<bool> isUsernameAvailable(String username);
  Future<bool> resetPasswordWithRecoveryKey({
    required String username,
    required String recoveryPhrase,
    required String newPassword,
  });
  Future<bool> setRecoveryKey({
    required String username,
    required String recoveryPhrase,
  });
  Duration getRemainingLoginCooldown(String username);
  String? get lastRegisteredRecoveryKey;
  Stream<User?> get authStateChanges;
}

/// Local-first anonymous authentication service backed by Drift / SQLite
class LocalAuthService implements AuthService {
  static final LocalAuthService _instance = LocalAuthService._internal();

  factory LocalAuthService({
    LocalDatabase? database,
    AccessThrottlingService? throttlingService,
    EncryptionService? encryptionService,
    SecureStorageService? secureStorage,
    UserDirectoryService? directoryService,
    bool resetSession = false,
  }) {
    if (database != null) {
      _instance._database = database;
    }
    if (throttlingService != null) {
      _instance._throttlingService = throttlingService;
    }
    if (encryptionService != null) {
      _instance._encryptionService = encryptionService;
    }
    if (secureStorage != null) {
      _instance._secureStorage = secureStorage;
    }
    if (directoryService != null) {
      _instance._directoryService = directoryService;
    }
    if (resetSession) {
      _instance.resetDefaultSession();
    }
    return _instance;
  }

  LocalAuthService._internal();

  void resetDefaultSession() {
    _currentUser = User(
      id: 'current_user',
      username: '@alex',
      displayName: 'Alex',
      isCurrentUser: true,
    );
  }

  LocalDatabase? _database;
  LocalDatabase get _db => _database ?? LocalDatabase();

  AccessThrottlingService _throttlingService = AccessThrottlingService();
  EncryptionService _encryptionService = StandardE2EEEncryptionService.instance;
  SecureStorageService _secureStorage = DefaultSecureStorageService();
  UserDirectoryService? _directoryService;
  UserDirectoryService get _directory =>
      _directoryService ?? DefaultUserDirectoryService();

  String? _lastRegisteredRecoveryKey;

  @override
  String? get lastRegisteredRecoveryKey => _lastRegisteredRecoveryKey;

  User? _currentUser;
  final StreamController<User?> _authStateController =
      StreamController<User?>.broadcast();

  /// In-flight session restore, shared by every caller so concurrent
  /// listeners (AuthGate, screens, services) never restore twice.
  Future<User?>? _restoreFuture;

  /// Watches the Firebase session while a user is signed in, so a session
  /// revoked server-side (password reset elsewhere, account disabled, token
  /// revocation) signs the user out instead of failing silently.
  StreamSubscription<firebase_auth.User?>? _firebaseSessionSub;
  bool _signingOut = false;

  @override
  Future<User?> getCurrentUser() {
    if (_currentUser != null) return Future.value(_currentUser);
    return _restoreFuture ??= _restoreSession().whenComplete(() {
      _restoreFuture = null;
    });
  }

  /// Restores the persisted session. Only the username of the active session
  /// is persisted (in secure storage); passwords are never stored. With
  /// Firebase configured, the Firebase Auth session (persisted by the SDK)
  /// must still belong to the same account, otherwise the session is invalid.
  Future<User?> _restoreSession() async {
    final savedUsername = await _secureStorage.read('active_session_username');
    if (savedUsername == null || savedUsername.isEmpty) return null;

    final account = await _db.getAccountByUsername(savedUsername);
    if (account == null) {
      await _secureStorage.delete('active_session_username');
      return null;
    }

    if (Firebase.apps.isNotEmpty && _isFirebaseBacked(account)) {
      final restored = await _restoredFirebaseUid();
      if (restored.known && restored.uid != account.accountId) {
        debugPrint('LocalAuthService: persisted session has no matching Firebase session; signing out');
        await _secureStorage.delete('active_session_username');
        await _db.logSecurityEvent(
          'session_invalid',
          'Stored session for ${account.username} no longer has a valid server session',
          severity: 'warning',
        );
        return null;
      }
    }

    await _encryptionService.initializeUserKeys(account.accountId);
    _currentUser = account.toUser(isCurrentUser: true);
    _watchFirebaseSession(account);
    _authStateController.add(_currentUser);
    return _currentUser;
  }

  /// Accounts created while Firebase was unavailable use a local `acc_` id
  /// and have no Firebase identity to validate against.
  static bool _isFirebaseBacked(UserAccount account) =>
      !account.accountId.startsWith('acc_');

  /// The Firebase SDK restores its own persisted session asynchronously at
  /// startup; its first authStateChanges event is the restored state.
  ///
  /// `known == false` means the state could not be determined (timeout or
  /// platform error); the session is then kept rather than forcing a login
  /// on a transient hiccup. The live watcher still signs out on revocation.
  Future<({bool known, String? uid})> _restoredFirebaseUid() async {
    try {
      final current = FirebaseAuth.instance.currentUser;
      if (current != null) return (known: true, uid: current.uid);
      final restored = await FirebaseAuth.instance
          .authStateChanges()
          .first
          .timeout(const Duration(seconds: 10));
      return (known: true, uid: restored?.uid);
    } catch (e) {
      debugPrint('LocalAuthService: Firebase session restore notice: $e');
      return (known: false, uid: null);
    }
  }

  void _watchFirebaseSession(UserAccount account) {
    _firebaseSessionSub?.cancel();
    _firebaseSessionSub = null;
    if (Firebase.apps.isEmpty || !_isFirebaseBacked(account)) return;
    try {
      _firebaseSessionSub = FirebaseAuth.instance.authStateChanges().listen((fbUser) {
        if (_signingOut || _currentUser == null) return;
        if (fbUser == null || fbUser.uid != account.accountId) {
          // Guard against stale buffered events when currentUser already matches
          if (FirebaseAuth.instance.currentUser?.uid == account.accountId) {
            return;
          }
          debugPrint('LocalAuthService: Firebase session ended or changed; signing out');
          _db
              .logSecurityEvent(
                'session_revoked',
                'Server session for ${account.username} ended; signed out locally',
                severity: 'warning',
              )
              .ignore();
          signOut().ignore();
        }
      });
    } catch (e) {
      debugPrint('LocalAuthService: Firebase session watch notice: $e');
    }
  }

  @override
  Stream<User?> get authStateChanges async* {
    final user = _currentUser ?? await getCurrentUser();
    yield user;
    yield* _authStateController.stream;
  }

  static String toSyntheticEmail(String username) {
    final clean = HashUtils.normalizeUsername(username).replaceAll('@', '');
    return '$clean@nest.invalid';
  }

  static bool _isFirebaseAuthNotConfigured(FirebaseAuthException ex) {
    final msg = (ex.message ?? '').toUpperCase();
    final code = ex.code.toLowerCase();
    return code == 'operation-not-allowed' ||
        msg.contains('CONFIGURATION_NOT_FOUND');
  }

  static String _registrationErrorMessage(String code) {
    switch (code) {
      case 'weak-password':
        return 'That password is too weak. Please choose a stronger one.';
      case 'network-request-failed':
        return 'No connection. Connect to the internet to create an account.';
      case 'too-many-requests':
        return 'Too many attempts. Please wait a few minutes and try again.';
      case 'operation-not-allowed':
        return 'Email/Password sign-in is disabled in Firebase Authentication.';
      case 'invalid-email':
        return 'Username contains invalid characters for registration.';
      default:
        return 'Could not create your account ($code). Please try again.';
    }
  }

  @override
  Future<bool> isUsernameAvailable(String username) async {
    final validationError = HashUtils.validateUsername(username);
    if (validationError != null) return false;
    final normalized = HashUtils.normalizeUsername(username);
    final clean = normalized.replaceAll('@', '');

    // 1. Check local SQLite storage
    final localTaken = await _db.isUsernameTaken(normalized);
    if (localTaken) return false;

    // 2. Only check remote RTDB/directory when already authenticated or in mock/test mode.
    // Do NOT trigger anonymous sign-in here, as it races with email/password registration.
    final firebaseReady = Firebase.apps.isNotEmpty;
    final hasFirebaseSession = firebaseReady && FirebaseAuth.instance.currentUser != null;

    if (hasFirebaseSession) {
      try {
        final rtdb = FirebaseDatabase.instanceFor(
          app: Firebase.app(),
          databaseURL: AppConstants.firebaseDatabaseUrl,
        );
        final snap = await rtdb.ref('usernames').child(clean).get();
        if (snap.exists && snap.value != null) {
          return false;
        }
      } catch (e) {
        debugPrint('LocalAuthService: isUsernameAvailable /usernames check notice: $e');
      }
    }

    if (!firebaseReady || hasFirebaseSession) {
      try {
        final remoteProfile = await _directory.lookupProfile(normalized);
        if (remoteProfile != null) {
          return false;
        }
      } catch (_) {}
    }

    return true;
  }

  @override
  Duration getRemainingLoginCooldown(String username) {
    return _throttlingService.getRemainingCooldown(username);
  }

  @override
  Future<User> register({
    required String username,
    required String password,
    String? recoveryKey,
  }) async {
    // 1. Validate username format
    final usernameError = HashUtils.validateUsername(username);
    if (usernameError != null) {
      throw AuthException(usernameError, code: 'INVALID_USERNAME');
    }

    // 2. Validate password format
    final passwordError = HashUtils.validatePassword(password);
    if (passwordError != null) {
      throw AuthException(passwordError, code: 'INVALID_PASSWORD');
    }

    final normalized = HashUtils.normalizeUsername(username);

    // 3. Check username uniqueness locally and remotely
    final isAvailable = await isUsernameAvailable(normalized);
    if (!isAvailable) {
      throw AuthException(
        'Username $normalized is already taken',
        code: 'USERNAME_TAKEN',
      );
    }

    // 4. Firebase Auth Registration with synthetic email (Zero PII)
    String? firebaseUid;
    firebase_auth.User? firebaseUser;
    final clean = normalized.replaceAll('@', '');
    final syntheticEmail = toSyntheticEmail(clean);
    // When Firebase is configured, an account that exists only on this device
    // cannot publish its key, claim its username or pass the relay rules, so
    // registration must not silently degrade to local-only.
    final remoteRequired = Firebase.apps.isNotEmpty;

    if (remoteRequired) {
      try {
        final cred = await FirebaseAuth.instance.createUserWithEmailAndPassword(
          email: syntheticEmail,
          password: password,
        );
        firebaseUser = cred.user;
        firebaseUid = firebaseUser?.uid;
      } on FirebaseAuthException catch (authEx) {
        if (authEx.code == 'email-already-in-use') {
          throw AuthException('Username $normalized is already registered', code: 'USERNAME_TAKEN');
        }
        if (_isFirebaseAuthNotConfigured(authEx)) {
          debugPrint('LocalAuthService: Firebase Auth not configured on project ($authEx); falling back to local-first account');
          firebaseUser = null;
          firebaseUid = null;
        } else {
          debugPrint('LocalAuthService: Firebase createUser failed: $authEx');
          throw AuthException(
            _registrationErrorMessage(authEx.code),
            code: 'REGISTRATION_FAILED',
          );
        }
      } catch (e) {
        if (e.toString().toUpperCase().contains('CONFIGURATION_NOT_FOUND')) {
          debugPrint('LocalAuthService: Firebase Auth not configured ($e); falling back to local-first account');
          firebaseUser = null;
          firebaseUid = null;
        } else {
          debugPrint('LocalAuthService: Firebase createUser failed: $e');
          throw const AuthException(
            'Could not create your account. Check your connection and try again.',
            code: 'REGISTRATION_FAILED',
          );
        }
      }
      if (firebaseUid != null && firebaseUid.isNotEmpty) {
        ServerConnectionService.instance.clearAuthConfigurationMissing();
        // Ensure Firebase ID token is minted before RTDB writes evaluate auth.uid / auth.token.email
        try {
          await firebaseUser?.getIdToken(true);
        } catch (_) {}
      } else {
        ServerConnectionService.instance.markAuthConfigurationMissing();
      }
    }

    final randomSuffix = Random.secure().nextInt(90000) + 10000;
    final accountId = (firebaseUid != null && firebaseUid.isNotEmpty)
        ? firebaseUid
        : 'acc_${DateTime.now().millisecondsSinceEpoch}_$randomSuffix';

    // 5. Generate and hash 12-word recovery key
    final phrase = recoveryKey ?? RecoveryKeyUtils.generateMnemonic();
    _lastRegisteredRecoveryKey = phrase;
    final recoverySalt = HashUtils.generateSalt();
    final recoveryHash = RecoveryKeyUtils.hashRecoveryKey(phrase, recoverySalt);

    // 5b. Generate and store E2EE X25519 identity keypair in hardware secure storage
    await _encryptionService.initializeUserKeys(accountId);
    final publicIdentityKey = await _encryptionService.getPublicIdentityKey();

    // 6. Atomic claim in /usernames and write /users/$uid/profile when authenticated with Firebase.
    if (firebaseUid != null && firebaseUid.isNotEmpty) {
      final rtdb = FirebaseDatabase.instanceFor(
        app: Firebase.app(),
        databaseURL: AppConstants.firebaseDatabaseUrl,
      );
      try {
        // Atomic claim under /usernames/$clean = accountId (rules reject a
        // second claim, which is how a lost race on the same name surfaces).
        await rtdb.ref('usernames').child(clean).set(accountId);

        // Write profile under /users/$accountId/profile
        await rtdb.ref('users').child(accountId).child('profile').set({
          'username': normalized,
          'publicIdentityKey': publicIdentityKey,
          'createdAt': ServerValue.timestamp,
        });
      } catch (e) {
        debugPrint('LocalAuthService: Remote username claim / profile write notice: $e');
        // Only roll back if another account genuinely owns this username in /usernames
        bool claimedByOther = false;
        try {
          final existingClaim = await rtdb.ref('usernames').child(clean).get();
          if (existingClaim.exists &&
              existingClaim.value != null &&
              existingClaim.value.toString() != accountId) {
            claimedByOther = true;
          }
        } catch (_) {}

        if (claimedByOther) {
          try {
            await firebaseUser?.delete();
          } catch (_) {}
          try {
            await _encryptionService.clearKeys();
          } catch (_) {}
          _lastRegisteredRecoveryKey = null;
          throw AuthException(
            'Username $normalized is already taken. Please choose another.',
            code: 'USERNAME_TAKEN',
          );
        }
      }

      // Server-side verifier for remote recovery reset (best-effort so registration
      // still succeeds if /recovery rules have not been published to RTDB yet).
      try {
        await _publishRecoveryVerifier(accountId, recoveryHash, recoverySalt);
      } catch (e) {
        debugPrint('LocalAuthService: Remote recovery verifier notice (non-fatal): $e');
      }
    }

    // 7. Create secure UserAccount locally
    final account = UserAccount.create(
      accountId: accountId,
      username: normalized,
      plaintextPassword: password,
      publicIdentityKey: publicIdentityKey,
      recoveryKeyHash: recoveryHash,
      recoveryKeySalt: recoverySalt,
    );

    // 7b. Persist locally
    await _db.saveAccount(account);
    await _db.logSecurityEvent(
      'account_created',
      'New account registered: $normalized with E2EE identity key',
      severity: 'info',
    );

    // Also publish to Directory service bridge
    try {
      await _directory.publishProfile(
        DirectoryProfile(
          accountId: accountId,
          username: normalized,
          publicIdentityKey: publicIdentityKey,
          lastSeen: DateTime.now().toUtc(),
        ),
      );
    } catch (_) {}

    // 8. Establish authenticated session
    _currentUser = account.toUser(isCurrentUser: true);
    await _secureStorage.write('active_session_username', normalized);
    _watchFirebaseSession(account);
    _authStateController.add(_currentUser);

    return _currentUser!;
  }

  @override
  Future<User> login({
    required String username,
    required String password,
  }) async {
    final normalized = HashUtils.normalizeUsername(username);
    final clean = normalized.replaceAll('@', '');
    final syntheticEmail = toSyntheticEmail(clean);

    // 1. Check rate limiting & exponential backoff
    if (!_throttlingService.canAttemptLogin(normalized)) {
      final cooldown = _throttlingService.getRemainingCooldown(normalized);
      await _db.logSecurityEvent(
        'login_throttled',
        'Login blocked due to rate limit for $normalized (${cooldown.inSeconds}s left)',
        severity: 'warning',
      );
      throw AuthException(
        'Too many failed attempts. Please wait ${cooldown.inSeconds} seconds.',
        code: 'RATE_LIMITED',
      );
    }

    // 2. Authenticate with Firebase Auth if available
    String? firebaseUid;
    bool upgradedFromLocal = false;
    if (Firebase.apps.isNotEmpty) {
      try {
        final cred = await FirebaseAuth.instance.signInWithEmailAndPassword(
          email: syntheticEmail,
          password: password,
        );
        firebaseUid = cred.user?.uid;
        if (firebaseUid != null && firebaseUid.isNotEmpty) {
          ServerConnectionService.instance.clearAuthConfigurationMissing();
        }
        try {
          await cred.user?.getIdToken(true);
        } catch (_) {}
      } on FirebaseAuthException catch (authEx) {
        switch (authEx.code) {
          case 'user-not-found':
          case 'wrong-password':
          case 'invalid-credential':
          case 'invalid-email':
            // Check if a local-only account (acc_...) exists from an offline/legacy registration
            final localAcc = await _db.getAccountByUsername(normalized);
            if (localAcc != null &&
                !_isFirebaseBacked(localAcc) &&
                localAcc.verifyPassword(password)) {
              // If Firebase Auth is now enabled on the project, upgrade the
              // local-only account to a real Firebase Auth UID preserving E2EE keys.
              try {
                final created = await FirebaseAuth.instance
                    .createUserWithEmailAndPassword(
                  email: syntheticEmail,
                  password: password,
                );
                final newUid = created.user?.uid;
                if (newUid != null && newUid.isNotEmpty) {
                  try {
                    await created.user?.getIdToken(true);
                  } catch (_) {}
                  firebaseUid = newUid;
                  upgradedFromLocal = true;
                  ServerConnectionService.instance.clearAuthConfigurationMissing();
                  debugPrint(
                    'LocalAuthService: Upgraded local account $normalized (${localAcc.accountId} -> $newUid)',
                  );
                }
              } on FirebaseAuthException catch (upgradeEx) {
                if (_isFirebaseAuthNotConfigured(upgradeEx)) {
                  ServerConnectionService.instance.markAuthConfigurationMissing();
                }
                debugPrint(
                  'LocalAuthService: Local account $normalized staying local-only ($upgradeEx)',
                );
              } catch (upgradeErr) {
                if (upgradeErr
                    .toString()
                    .toUpperCase()
                    .contains('CONFIGURATION_NOT_FOUND')) {
                  ServerConnectionService.instance.markAuthConfigurationMissing();
                }
                debugPrint('LocalAuthService: Signing in local-only account $normalized');
              }
              break;
            }
            _throttlingService.recordFailedLogin(normalized);
            throw const AuthException(
              'Incorrect username or password',
              code: 'INVALID_CREDENTIALS',
            );
          case 'user-disabled':
            throw const AuthException(
              'This account has been disabled.',
              code: 'ACCOUNT_DISABLED',
            );
          case 'too-many-requests':
            throw const AuthException(
              'Too many attempts. Please wait a few minutes and try again.',
              code: 'RATE_LIMITED',
            );
          case 'network-request-failed':
            // Offline: fall through to the local verifier so the user can
            // read their on-device history. Only works for an account that
            // already exists locally.
            debugPrint('LocalAuthService: Firebase signIn offline, using local verifier');
            break;
          default:
            if (_isFirebaseAuthNotConfigured(authEx)) {
              ServerConnectionService.instance.markAuthConfigurationMissing();
              debugPrint('LocalAuthService: Firebase Auth not configured ($authEx); falling back to local verifier');
              break;
            }
            debugPrint('LocalAuthService: Firebase signIn failed: $authEx');
            throw AuthException(
              'Could not sign in right now (${authEx.code}). Please try again.',
              code: 'LOGIN_FAILED',
            );
        }
      } catch (e) {
        if (e is AuthException) rethrow;
        if (e.toString().toUpperCase().contains('CONFIGURATION_NOT_FOUND')) {
          ServerConnectionService.instance.markAuthConfigurationMissing();
        }
        // Platform/transport errors outside FirebaseAuthException: treat as offline.
        debugPrint('LocalAuthService: Firebase login notice: $e');
      }
    }

    // 3. Retrieve account by username from local SQLite
    UserAccount? account = await _db.getAccountByUsername(normalized);
    if (upgradedFromLocal && account != null && firebaseUid != null) {
      final oldId = account.accountId;
      final existingPriv = await _secureStorage.read('e2ee_priv_key_$oldId');
      final existingPub = await _secureStorage.read('e2ee_pub_key_$oldId');
      if (existingPriv != null && existingPub != null) {
        await _secureStorage.write('e2ee_priv_key_$firebaseUid', existingPriv);
        await _secureStorage.write('e2ee_pub_key_$firebaseUid', existingPub);
      }
      account = account.copyWith(accountId: firebaseUid);
      await _db.replaceAccountId(oldId, account);
    }

    // If account not found locally but Firebase login succeeded (e.g. secondary phone / reinstall)
    if (account == null && firebaseUid != null) {
      String remotePubKey = '';
      try {
        final rtdb = FirebaseDatabase.instanceFor(
          app: Firebase.app(),
          databaseURL: AppConstants.firebaseDatabaseUrl,
        );
        final profileSnap =
            await rtdb.ref('users').child(firebaseUid).child('profile').get();
        if (profileSnap.exists && profileSnap.value is Map) {
          final profileMap = Map<String, dynamic>.from(profileSnap.value as Map);
          remotePubKey = profileMap['publicIdentityKey'] as String? ?? '';
        }
      } catch (remoteError) {
        debugPrint(
            'LocalAuthService: Remote profile restoration notice: $remoteError');
      }

      // Firebase Auth already verified this user's password, so restore local account
      // even if the remote /users profile node was missing or unreachable.
      account = UserAccount.create(
        accountId: firebaseUid,
        username: normalized,
        plaintextPassword: password,
        publicIdentityKey: remotePubKey,
      );
      await _db.saveAccount(account);
    }

    if (account == null) {
      _throttlingService.recordFailedLogin(normalized);
      await _db.logSecurityEvent(
        'login_failed',
        'Failed login attempt for unknown username: $normalized',
        severity: 'warning',
      );
      throw const AuthException(
        'Incorrect username or password',
        code: 'INVALID_CREDENTIALS',
      );
    }

    // 4. Verify candidate password against salted hash verifier
    var isValid = account.verifyPassword(password);
    if (!isValid && firebaseUid != null && firebaseUid == account.accountId) {
      // Firebase accepted this password, so it was changed elsewhere (e.g. a
      // recovery-key reset on another phone). Firebase is the source of
      // truth; refresh the stale on-device verifier instead of locking out.
      final newSalt = HashUtils.generateSalt();
      account = account.copyWith(
        passwordHash: HashUtils.hashPassword(password, newSalt),
        salt: newSalt,
      );
      await _db.saveAccount(account);
      await _db.logSecurityEvent(
        'password_synced_from_server',
        'On-device password for $normalized updated after server-verified login',
        severity: 'warning',
      );
      isValid = true;
    }
    if (!isValid) {
      _throttlingService.recordFailedLogin(normalized);
      await _db.logSecurityEvent(
        'login_failed',
        'Incorrect password entered for: $normalized',
        severity: 'warning',
      );
      throw const AuthException(
        'Incorrect username or password',
        code: 'INVALID_CREDENTIALS',
      );
    }

    // 5. Clear throttling on successful login
    _throttlingService.recordSuccessfulLogin(normalized);

    // 5b. Load E2EE keys for authenticated session
    await _encryptionService.initializeUserKeys(account.accountId);

    // 5b-ii. Keep the stored account in sync with the keypair actually held on
    // this device (e.g. first login on a new phone generates a fresh keypair).
    // Otherwise the local record, /users profile and /directory disagree and
    // partners encrypt to a key this device cannot decrypt.
    final devicePubKey = await _encryptionService.getPublicIdentityKey();
    if (devicePubKey.isNotEmpty && account.publicIdentityKey != devicePubKey) {
      account = account.copyWith(publicIdentityKey: devicePubKey);
      await _db.saveAccount(account);
      await _db.logSecurityEvent(
        'identity_key_rotated',
        'Identity key for $normalized updated to match this device',
        severity: 'warning',
      );
    }

    // 5b-iii. Legacy accounts may never have claimed /usernames/{name}. The
    // directory rules now require that claim, so create it if missing (the
    // rules only allow it for the Firebase user owning the matching email).
    if (firebaseUid != null) {
      try {
        final rtdb = FirebaseDatabase.instanceFor(
          app: Firebase.app(),
          databaseURL: AppConstants.firebaseDatabaseUrl,
        );
        final claimRef = rtdb.ref('usernames').child(clean);
        final claimSnap = await claimRef.get();
        if (!claimSnap.exists) {
          await claimRef.set(firebaseUid);
        }
        // Also ensure /users/$firebaseUid/profile exists
        final profileRef = rtdb.ref('users').child(firebaseUid).child('profile');
        final profileSnap = await profileRef.get();
        if (!profileSnap.exists ||
            (profileSnap.value is Map &&
                (profileSnap.value as Map)['publicIdentityKey'] != devicePubKey)) {
          await profileRef.set({
            'username': normalized,
            'publicIdentityKey': devicePubKey,
            'createdAt': ServerValue.timestamp,
          });
        }
      } catch (e) {
        debugPrint('LocalAuthService: /usernames or /profile sync on login notice: $e');
      }

      // Accounts created before server-side recovery existed have no
      // /recovery verifier yet; upload the one stored on this device.
      final hash = account.recoveryKeyHash;
      final salt = account.recoveryKeySalt;
      if (hash != null && hash.isNotEmpty && salt != null && salt.isNotEmpty) {
        try {
          final rtdb = FirebaseDatabase.instanceFor(
            app: Firebase.app(),
            databaseURL: AppConstants.firebaseDatabaseUrl,
          );
          final existing = await rtdb.ref('recovery').child(firebaseUid).child('hash').get();
          if (existing.value != hash) {
            await _publishRecoveryVerifier(firebaseUid, hash, salt);
          }
        } catch (e) {
          debugPrint('LocalAuthService: recovery verifier sync notice: $e');
        }
      }
    }

    // 5c. Update remote presence / directory
    try {
      final pubKey = devicePubKey;
      await _directory.publishProfile(
        DirectoryProfile(
          accountId: account.accountId,
          username: normalized,
          publicIdentityKey: pubKey,
          lastSeen: DateTime.now().toUtc(),
        ),
      );
    } catch (_) {}

    await _db.logSecurityEvent(
      'login_success',
      'Successful authentication for: $normalized',
      severity: 'info',
    );

    // 6. Establish authenticated session
    _currentUser = account.toUser(isCurrentUser: true);
    await _secureStorage.write('active_session_username', normalized);
    // Watch for server-side revocation only when a Firebase session exists;
    // an offline login (network failure) has none to watch yet.
    if (firebaseUid != null) {
      _watchFirebaseSession(account);
    }
    _authStateController.add(_currentUser);

    return _currentUser!;
  }

  @override
  Future<bool> resetPasswordWithRecoveryKey({
    required String username,
    required String recoveryPhrase,
    required String newPassword,
  }) async {
    final passwordError = HashUtils.validatePassword(newPassword);
    if (passwordError != null) {
      throw AuthException(passwordError, code: 'INVALID_PASSWORD');
    }

    final phraseError = RecoveryKeyUtils.validateMnemonic(recoveryPhrase);
    if (phraseError != null) {
      throw AuthException(phraseError, code: 'INVALID_RECOVERY_KEY');
    }

    final normalized = HashUtils.normalizeUsername(username);

    // With Firebase configured, the server is the source of truth: the
    // Firebase password must change too, or the next online login fails.
    if (Firebase.apps.isNotEmpty) {
      await _resetRemotePassword(
        username: normalized,
        recoveryPhrase: recoveryPhrase,
        newPassword: newPassword,
      );

      // Update the on-device verifier as well, if this phone has the account.
      // On a new phone there is none; login restores it from the profile.
      final localUpdated = await _db.resetPasswordWithRecoveryKey(
        username: normalized,
        recoveryPhrase: recoveryPhrase,
        newPlaintextPassword: newPassword,
      );
      if (!localUpdated && await _db.getAccountByUsername(normalized) != null) {
        await _db.logSecurityEvent(
          'recovery_reset_local_mismatch',
          'Server reset succeeded but the on-device recovery key for $normalized did not match',
          severity: 'warning',
        );
      }

      _throttlingService.reset(normalized);
      return true;
    }

    final success = await _db.resetPasswordWithRecoveryKey(
      username: normalized,
      recoveryPhrase: recoveryPhrase,
      newPlaintextPassword: newPassword,
    );

    if (!success) {
      throw const AuthException(
        'Invalid recovery phrase for this account',
        code: 'INVALID_RECOVERY_KEY',
      );
    }

    _throttlingService.reset(normalized);
    return true;
  }

  Future<void> _resetRemotePassword({
    required String username,
    required String recoveryPhrase,
    required String newPassword,
  }) async {
    try {
      await FirebaseFunctions.instance
          .httpsCallable('resetPasswordWithRecoveryKey')
          .call<dynamic>({
        'username': username,
        'recoveryPhrase': RecoveryKeyUtils.normalizeMnemonic(recoveryPhrase),
        'newPassword': newPassword,
      });
    } on FirebaseFunctionsException catch (e) {
      debugPrint('LocalAuthService: remote recovery reset failed: ${e.code}');
      switch (e.code) {
        case 'permission-denied':
        case 'invalid-argument':
          throw const AuthException(
            'Invalid recovery phrase for this account',
            code: 'INVALID_RECOVERY_KEY',
          );
        case 'resource-exhausted':
          throw const AuthException(
            'Too many reset attempts. Please try again in an hour.',
            code: 'RATE_LIMITED',
          );
        default:
          throw const AuthException(
            'Could not reset your password right now. Check your connection and try again.',
            code: 'RESET_FAILED',
          );
      }
    } catch (e) {
      debugPrint('LocalAuthService: remote recovery reset failed: $e');
      throw const AuthException(
        'Could not reset your password right now. Check your connection and try again.',
        code: 'RESET_FAILED',
      );
    }
  }

  /// Writes the recovery-key verifier to /recovery/{uid}. Only the PBKDF2 hash
  /// and salt are stored; the phrase never leaves the device here.
  Future<void> _publishRecoveryVerifier(String uid, String hash, String salt) async {
    final rtdb = FirebaseDatabase.instanceFor(
      app: Firebase.app(),
      databaseURL: AppConstants.firebaseDatabaseUrl,
    );
    await rtdb.ref('recovery').child(uid).set({'hash': hash, 'salt': salt});
  }

  @override
  Future<bool> setRecoveryKey({
    required String username,
    required String recoveryPhrase,
  }) async {
    final phraseError = RecoveryKeyUtils.validateMnemonic(recoveryPhrase);
    if (phraseError != null) {
      throw AuthException(phraseError, code: 'INVALID_RECOVERY_KEY');
    }

    final normalized = HashUtils.normalizeUsername(username);
    final salt = HashUtils.generateSalt();
    final hash = RecoveryKeyUtils.hashRecoveryKey(recoveryPhrase, salt);

    // Keep the server verifier in step, otherwise the old phrase would still
    // reset the Firebase password and the new one would not.
    if (Firebase.apps.isNotEmpty) {
      final account = await _db.getAccountByUsername(normalized);
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (account == null || uid == null || uid != account.accountId) {
        throw const AuthException(
          'Sign in online to change your recovery key.',
          code: 'NOT_SIGNED_IN',
        );
      }
      try {
        await _publishRecoveryVerifier(uid, hash, salt);
      } catch (e) {
        debugPrint('LocalAuthService: recovery verifier upload failed: $e');
        throw const AuthException(
          'Could not save your new recovery key. Check your connection and try again.',
          code: 'RECOVERY_KEY_SYNC_FAILED',
        );
      }
    }

    return await _db.setAccountRecoveryKey(
      normalized,
      recoveryKeyHash: hash,
      recoveryKeySalt: salt,
    );
  }

  @override
  Future<void> signOut() async {
    if (_signingOut) return;
    _signingOut = true;
    try {
      await _signOutInternal();
    } finally {
      _signingOut = false;
    }
  }

  Future<void> _signOutInternal() async {
    await _firebaseSessionSub?.cancel();
    _firebaseSessionSub = null;
    await _secureStorage.delete('active_session_username');
    try {
      if (Firebase.apps.isNotEmpty) {
        await FirebaseAuth.instance.signOut();
      }
    } catch (_) {}
    if (_currentUser != null) {
      await _db.logSecurityEvent(
        'sign_out',
        'User signed out: ${_currentUser?.username}',
        severity: 'info',
      );
    }
    // Keep the identity keypair in secure storage; only unload it from memory.
    await _encryptionService.unloadKeys();
    _lastRegisteredRecoveryKey = null;
    _currentUser = null;
    _authStateController.add(null);
  }
}

