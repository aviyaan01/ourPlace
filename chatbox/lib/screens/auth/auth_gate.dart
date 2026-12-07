import 'dart:async';
import 'package:flutter/material.dart';
import 'package:chatbox/main.dart';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/repositories/auth_repository.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/services/app_lock_service.dart';
import 'package:chatbox/screens/auth/app_lock_screen.dart';
import 'package:chatbox/screens/auth/auth_screen.dart';
import 'package:chatbox/screens/home_screen.dart';

/// Entryway gate that coordinates account session and local device lock state.
/// Employs explicit ValueKeys and route unmounting guards to prevent
/// Flutter InheritedElement deactivation assertions ('_dependents.isEmpty').
class AuthGate extends StatefulWidget {
  final AuthRepository? authRepository;
  final ChatRepository? chatRepository;
  final AppLockService? appLockService;

  /// Background time after which the passcode lock re-engages.
  final Duration lockGracePeriod;

  const AuthGate({
    super.key,
    this.authRepository,
    this.chatRepository,
    this.appLockService,
    this.lockGracePeriod = AppConstants.appLockGracePeriod,
  });

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> with WidgetsBindingObserver {
  late AuthRepository _authRepository;
  late AppLockService _appLockService;
  late ChatRepository _chatRepository;
  late Stream<User?> _authStream;
  StreamSubscription<bool>? _lockStateSub;
  bool? _isPasscodeConfigured;
  String? _lastUserId;
  DateTime? _backgroundedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _resolveDependencies();
    _authStream = _authRepository.authStateChanges;
    _refreshPasscodeStatus();
    _subscribeLockState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final appScope = AppScope.maybeOf(context);
    if (appScope != null) {
      if (widget.authRepository == null &&
          _authRepository != appScope.authRepository) {
        _authRepository = appScope.authRepository;
        _authStream = _authRepository.authStateChanges;
      }
      if (widget.chatRepository == null) {
        _chatRepository = appScope.chatRepository;
      }
      if (widget.appLockService == null) {
        if (_appLockService != appScope.appLockService) {
          _appLockService = appScope.appLockService;
          _subscribeLockState();
        }
      }
    }
  }

  @override
  void didUpdateWidget(AuthGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.authRepository != oldWidget.authRepository ||
        widget.chatRepository != oldWidget.chatRepository ||
        widget.appLockService != oldWidget.appLockService) {
      final prevAuthRepo = _authRepository;
      _resolveDependencies();
      if (_authRepository != prevAuthRepo) {
        _authStream = _authRepository.authStateChanges;
      }
      _subscribeLockState();
    }
  }

  void _resolveDependencies() {
    _authRepository = widget.authRepository ?? DefaultAuthRepository();
    _appLockService = widget.appLockService ?? DefaultAppLockService();
    _chatRepository = widget.chatRepository ?? LocalChatRepository();
  }

  void _subscribeLockState() {
    _lockStateSub?.cancel();
    _lockStateSub = _appLockService.lockStateChanges.listen((isUnlocked) {
      if (mounted) {
        setState(() {});
        _refreshPasscodeStatus();
        if (!isUnlocked) {
          _closeRoutesIfLockEnabled();
        }
      }
    });
  }

  /// When the lock engages, close pushed screens so nothing private stays
  /// visible behind the lock screen. Turning the optional lock OFF also
  /// emits a "locked" event (clearPasscode); that must not close the
  /// settings screen the user is on, so check the lock is actually enabled.
  Future<void> _closeRoutesIfLockEnabled() async {
    final enabled = await _appLockService.isPasscodeConfigured();
    if (!enabled || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    });
  }

  Future<void> _refreshPasscodeStatus() async {
    final configured = await _appLockService.isPasscodeConfigured();
    if (mounted) {
      setState(() {
        _isPasscodeConfigured = configured;
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        // Remember when we left; do NOT lock yet. Locking on every pause made
        // switching apps, minimizing or a system dialog demand the passcode.
        // Native biometric dialogs also pause the app, so ignore those.
        if (!_appLockService.isAuthenticatingBiometrics) {
          _backgroundedAt ??= DateTime.now();
        }
        break;
      case AppLifecycleState.resumed:
        final leftAt = _backgroundedAt;
        _backgroundedAt = null;
        if (leftAt != null &&
            _appLockService.isAppUnlocked &&
            DateTime.now().difference(leftAt) >= widget.lockGracePeriod) {
          _appLockService.lockApp();
        }
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lockStateSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: _authStream,
      builder: (context, authSnapshot) {
        if (authSnapshot.connectionState == ConnectionState.waiting) {
          return const Scaffold(
            key: ValueKey('gate_loading_scaffold'),
            backgroundColor: Colors.black,
            body: Center(
              child: CircularProgressIndicator(color: Colors.white38),
            ),
          );
        }

        final user = authSnapshot.data;

        // Clean up pushed routes and lock device state upon user sign out
        if (_lastUserId != null && user == null) {
          _appLockService.lockApp();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && Navigator.of(context).canPop()) {
              Navigator.of(context).popUntil((route) => route.isFirst);
            }
          });
        }

        if (user?.id != _lastUserId) {
          _lastUserId = user?.id;
          if (user != null) {
            final activeUser = user.username.isNotEmpty
                ? user.username
                : user.id;
            _chatRepository.startRelayListener(activeUser);
            _chatRepository.syncService.reconcile(currentUserId: activeUser);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _refreshPasscodeStatus();
            });
          }
        }

        /// 1. Unauthenticated -> Show login / account creation screen
        if (user == null) {
          return AuthScreen(
            key: const ValueKey('gate_auth_screen'),
            authRepository: _authRepository,
          );
        }

        /// 2. Authenticated user -> Check device lock state
        if (_isPasscodeConfigured == null) {
          return const Scaffold(
            key: ValueKey('gate_passcode_checking_scaffold'),
            backgroundColor: Colors.black,
            body: Center(
              child: CircularProgressIndicator(color: Colors.white38),
            ),
          );
        }

        /// 2A. App lock is optional (off by default). It is ON exactly when a
        /// passcode has been set up in Profile → Security & App Lock.
        /// 2B. Lock on and the app is locked -> Show dedicated AppLockScreen
        if (_isPasscodeConfigured! && !_appLockService.isAppUnlocked) {
          return AppLockScreen(
            key: const ValueKey('gate_app_lock_screen'),
            appLockService: _appLockService,
            onUnlocked: () {
              if (mounted) setState(() {});
            },
            onSignOutRequested: () async {
              _chatRepository.stopRelayListener();
              if (Navigator.of(context).canPop()) {
                Navigator.of(context).popUntil((route) => route.isFirst);
              }
              await _appLockService.clearPasscode();
              await _authRepository.signOut();
            },
          );
        }

        /// 2C. Unlocked and authenticated -> Show primary HomeScreen (Inbox)
        return HomeScreen(
          key: ValueKey('gate_home_screen_${user.id}'),
          currentUser: user,
          authRepository: _authRepository,
          chatRepository: _chatRepository,
          appLockService: _appLockService,
        );
      },
    );
  }
}
