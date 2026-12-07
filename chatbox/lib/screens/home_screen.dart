import 'package:flutter/material.dart';
import 'package:chatbox/main.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/repositories/auth_repository.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/repositories/conversation_repository.dart';
import 'package:chatbox/screens/inbox/inbox_screen.dart';
import 'package:chatbox/screens/profile/profile_screen.dart';

import 'package:chatbox/services/app_lock_service.dart';

/// Top-level Home Screen hosting the primary Inbox and profile navigation.
///
/// Stateful so that relay listening and the initial sync run once per signed-in
/// user, not on every rebuild (rebuilds happen on keyboard, theme, lock-state
/// and route changes and must never trigger network or auth work).
class HomeScreen extends StatefulWidget {
  final User? currentUser;
  final AuthRepository? authRepository;
  final ChatRepository? chatRepository;
  final ConversationRepository? conversationRepository;
  final AppLockService? appLockService;

  const HomeScreen({
    super.key,
    this.currentUser,
    this.authRepository,
    this.chatRepository,
    this.conversationRepository,
    this.appLockService,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String? _syncedUser;

  ChatRepository _chatRepo(BuildContext context) =>
      widget.chatRepository ?? AppScope.maybeOf(context)?.chatRepository ?? LocalChatRepository();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _startSyncOnce();
  }

  @override
  void didUpdateWidget(HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _startSyncOnce();
  }

  void _startSyncOnce() {
    final activeUser = widget.currentUser?.username;
    if (activeUser == null || activeUser.isEmpty || activeUser == _syncedUser) return;
    _syncedUser = activeUser;
    final repo = _chatRepo(context);
    // startRelayListener is idempotent per user; AuthGate may have started it.
    repo.startRelayListener(activeUser);
    repo.syncService.reconcile(currentUserId: activeUser);
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.maybeOf(context);
    final currentUser = widget.currentUser;
    final effectiveChatRepo = _chatRepo(context);
    final effectiveAuthRepo = widget.authRepository ?? scope?.authRepository ?? DefaultAuthRepository();
    final effectiveLockService = widget.appLockService ?? scope?.appLockService ?? DefaultAppLockService();

    return InboxScreen(
      currentUser: currentUser,
      authRepository: effectiveAuthRepo,
      chatRepository: effectiveChatRepo,
      conversationRepository: widget.conversationRepository,
      onOpenProfile: () {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (context) => ProfileScreen(
              currentUser: currentUser,
              authRepository: effectiveAuthRepo,
              appLockService: effectiveLockService,
              realtimeService: effectiveChatRepo.realtimeService,
              notificationService: effectiveChatRepo.notificationService,
              loveConnectionService: effectiveChatRepo.loveConnectionService,
              conversationSharingService:
                  effectiveChatRepo.conversationSharingService,
              chatRepository: effectiveChatRepo,
            ),
            settings: const RouteSettings(name: '/profile'),
          ),
        ).then((_) {
          final repo = widget.conversationRepository ?? LocalConversationRepository();
          repo.refreshConversations(
            currentUserId: currentUser?.username ?? currentUser?.id,
          );
        });
      },
    );
  }
}
