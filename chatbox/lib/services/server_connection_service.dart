import 'dart:async';
import 'package:chatbox/core/config/app_environment.dart';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';

/// High-level connectivity state between the Nest app and the Firebase backend.
enum ServerConnectionMode {
  /// Isolated test / in-memory environment (`AppEnvironment.isTesting`).
  testing,

  /// Device cannot reach Firebase Realtime Database (no WiFi/data or socket down).
  offline,

  /// Firebase Realtime Database socket is reachable, OR user is in app, but
  /// Firebase Auth has no active session (e.g., `CONFIGURATION_NOT_FOUND` fallback).
  localOnly,

  /// Both RTDB transport (`.info/connected`) and Firebase Auth session are active.
  connected,
}

/// Snapshot of the app's transport and authentication connectivity to Firebase.
class ServerConnectionStatus {
  final ServerConnectionMode mode;
  final bool rtdbConnected;
  final bool firebaseAuthenticated;
  final bool authConfigurationMissing;
  final String? firebaseUid;
  final DateTime lastCheckedAt;
  final String? lastError;

  const ServerConnectionStatus({
    required this.mode,
    required this.rtdbConnected,
    required this.firebaseAuthenticated,
    this.authConfigurationMissing = false,
    this.firebaseUid,
    required this.lastCheckedAt,
    this.lastError,
  });

  bool get isFullyConnected => mode == ServerConnectionMode.connected;

  String get statusLabel {
    switch (mode) {
      case ServerConnectionMode.testing:
        return 'Test Mode';
      case ServerConnectionMode.connected:
        return 'Connected';
      case ServerConnectionMode.localOnly:
        return authConfigurationMissing ? 'Auth Required' : 'Local Only';
      case ServerConnectionMode.offline:
        return 'Offline';
    }
  }

  String get detailMessage {
    switch (mode) {
      case ServerConnectionMode.testing:
        return 'Running with local in-memory services.';
      case ServerConnectionMode.connected:
        return 'Connected to Nest relay & directory (${AppConstants.firebaseDatabaseUrl}).';
      case ServerConnectionMode.localOnly:
        if (authConfigurationMissing) {
          return 'Server reachable over network, but Firebase Email/Password Authentication is disabled on project ourplace-chat (CONFIGURATION_NOT_FOUND). Sign-ins fall back to device-local accounts until enabled.';
        }
        if (rtdbConnected) {
          return 'Firebase server is reachable over WiFi, but this session is not signed into Firebase Auth. Sign out and sign back in after enabling server auth.';
        }
        return 'Running with a local-only account; waiting for server authentication.';
      case ServerConnectionMode.offline:
        if (lastError != null && lastError!.isNotEmpty) {
          return 'Not connected to Firebase server: $lastError';
        }
        return 'Waiting for connection to Firebase Realtime Database...';
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ServerConnectionStatus &&
        other.mode == mode &&
        other.rtdbConnected == rtdbConnected &&
        other.firebaseAuthenticated == firebaseAuthenticated &&
        other.authConfigurationMissing == authConfigurationMissing &&
        other.firebaseUid == firebaseUid &&
        other.lastError == lastError;
  }

  @override
  int get hashCode => Object.hash(
        mode,
        rtdbConnected,
        firebaseAuthenticated,
        authConfigurationMissing,
        firebaseUid,
        lastError,
      );
}

/// Tracks live connectivity to Firebase Realtime Database (`.info/connected`)
/// and Firebase Authentication, exposing status streams and explicit reconnects.
class ServerConnectionService {
  static final ServerConnectionService _instance =
      ServerConnectionService._internal();

  static ServerConnectionService get instance => _instance;

  factory ServerConnectionService() => _instance;

  ServerConnectionService._internal();

  final StreamController<ServerConnectionStatus> _controller =
      StreamController<ServerConnectionStatus>.broadcast();

  StreamSubscription<DatabaseEvent>? _connectedSub;
  StreamSubscription<User?>? _authSub;
  bool _initialized = false;

  bool _rtdbConnected = false;
  bool _firebaseAuthenticated = false;
  bool _authConfigurationMissing = false;
  String? _firebaseUid;
  String? _lastError;

  ServerConnectionStatus _currentStatus = ServerConnectionStatus(
    mode: AppEnvironment.isProduction
        ? ServerConnectionMode.offline
        : ServerConnectionMode.testing,
    rtdbConnected: false,
    firebaseAuthenticated: false,
    lastCheckedAt: DateTime.now(),
  );

  ServerConnectionStatus get currentStatus {
    ensureStarted();
    return _currentStatus;
  }

  Stream<ServerConnectionStatus> get statusStream {
    ensureStarted();
    return _controller.stream;
  }

  /// Lazily binds Firebase RTDB & Auth listeners once in production builds.
  void ensureStarted() {
    if (_initialized) return;
    if (!AppEnvironment.isProduction || Firebase.apps.isEmpty) {
      _recompute();
      return;
    }

    _initialized = true;
    try {
      final fbUser = FirebaseAuth.instance.currentUser;
      _firebaseAuthenticated = fbUser != null;
      _firebaseUid = fbUser?.uid;

      _authSub = FirebaseAuth.instance.authStateChanges().listen((user) {
        _firebaseAuthenticated = user != null;
        _firebaseUid = user?.uid;
        if (user != null) {
          _authConfigurationMissing = false;
        }
        _recompute();
      });

      final rtdb = _defaultDatabase();
      _connectedSub = rtdb.ref('.info/connected').onValue.listen(
        (event) {
          _rtdbConnected = event.snapshot.value == true;
          if (_rtdbConnected) {
            _lastError = null;
          }
          _recompute();
        },
        onError: (Object error) {
          _rtdbConnected = false;
          _lastError = error.toString();
          _recompute();
        },
      );
    } catch (e) {
      _lastError = e.toString();
    }
    _recompute();
  }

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

  ServerConnectionMode? _modeOverride;

  void _recompute() {
    final ServerConnectionMode mode;
    if (_modeOverride != null) {
      mode = _modeOverride!;
    } else if (!AppEnvironment.isProduction) {
      mode = ServerConnectionMode.testing;
    } else if (_rtdbConnected && _firebaseAuthenticated) {
      mode = ServerConnectionMode.connected;
    } else if (_rtdbConnected || _authConfigurationMissing) {
      mode = ServerConnectionMode.localOnly;
    } else {
      mode = ServerConnectionMode.offline;
    }

    final next = ServerConnectionStatus(
      mode: mode,
      rtdbConnected: _rtdbConnected,
      firebaseAuthenticated: _firebaseAuthenticated,
      authConfigurationMissing: _authConfigurationMissing,
      firebaseUid: _firebaseUid,
      lastCheckedAt: DateTime.now(),
      lastError: _lastError,
    );

    _currentStatus = next;
    if (!_controller.isClosed) {
      _controller.add(next);
    }
  }

  /// Called by [LocalAuthService] when Firebase Auth rejects requests with
  /// `CONFIGURATION_NOT_FOUND` / `operation-not-allowed`.
  void markAuthConfigurationMissing() {
    _authConfigurationMissing = true;
    _firebaseAuthenticated = false;
    _firebaseUid = null;
    _recompute();
  }

  /// Clears the auth-missing flag once a Firebase Auth session succeeds.
  void clearAuthConfigurationMissing() {
    _authConfigurationMissing = false;
    try {
      if (Firebase.apps.isNotEmpty) {
        final fbUser = FirebaseAuth.instance.currentUser;
        _firebaseAuthenticated = fbUser != null;
        _firebaseUid = fbUser?.uid;
      }
    } catch (_) {}
    _recompute();
  }

  /// Forces RTDB online, probes `.info/connected`, and refreshes auth tokens.
  Future<ServerConnectionStatus> reconnect({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    ensureStarted();
    if (!AppEnvironment.isProduction || Firebase.apps.isEmpty) {
      _recompute();
      return _currentStatus;
    }

    try {
      final rtdb = _defaultDatabase();
      await rtdb.goOnline();

      try {
        final connectedEvent = await rtdb
            .ref('.info/connected')
            .onValue
            .firstWhere((e) => e.snapshot.value == true)
            .timeout(timeout);
        _rtdbConnected = connectedEvent.snapshot.value == true;
        _lastError = null;
      } catch (e) {
        // Check current cached value once cleanly on timeout.
        try {
          final snap = await rtdb.ref('.info/connected').get();
          _rtdbConnected = snap.value == true;
        } catch (_) {}
        if (!_rtdbConnected) {
          _lastError = 'Timed out reaching Firebase RTDB';
        }
      }

      try {
        final fbUser = FirebaseAuth.instance.currentUser;
        if (fbUser != null) {
          await fbUser.getIdToken(true);
          _firebaseAuthenticated = true;
          _firebaseUid = fbUser.uid;
          _authConfigurationMissing = false;
        } else {
          _firebaseAuthenticated = false;
          _firebaseUid = null;
        }
      } catch (e) {
        _lastError = e.toString();
      }
    } catch (e) {
      _rtdbConnected = false;
      _lastError = e.toString();
    }

    _recompute();
    return _currentStatus;
  }

  @visibleForTesting
  void updateForTest({
    ServerConnectionMode? mode,
    bool? rtdbConnected,
    bool? firebaseAuthenticated,
    bool? authConfigurationMissing,
    String? firebaseUid,
    String? lastError,
  }) {
    _modeOverride = mode;
    if (rtdbConnected != null) _rtdbConnected = rtdbConnected;
    if (firebaseAuthenticated != null) {
      _firebaseAuthenticated = firebaseAuthenticated;
    }
    if (authConfigurationMissing != null) {
      _authConfigurationMissing = authConfigurationMissing;
    }
    if (firebaseUid != null) _firebaseUid = firebaseUid;
    _lastError = lastError;
    _recompute();
  }

  @visibleForTesting
  void resetForTest() {
    _connectedSub?.cancel();
    _connectedSub = null;
    _authSub?.cancel();
    _authSub = null;
    _initialized = false;
    _modeOverride = null;
    _rtdbConnected = false;
    _firebaseAuthenticated = false;
    _authConfigurationMissing = false;
    _firebaseUid = null;
    _lastError = null;
    _recompute();
  }
}
