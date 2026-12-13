import 'package:flutter/material.dart';
import 'package:chatbox/main.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/repositories/auth_repository.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/repositories/conversation_repository.dart';
import 'package:chatbox/core/theme/app_theme.dart';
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

  int _tab = 0;
  bool _meVisited = false;

  void _selectTab(int i, ConversationRepository? convRepo, User? user) {
    if (i == _tab) return;
    setState(() {
      _tab = i;
      if (i == 1) _meVisited = true;
    });
    if (i == 0) {
      (convRepo ?? LocalConversationRepository()).refreshConversations(
        currentUserId: user?.username ?? user?.id,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.maybeOf(context);
    final currentUser = widget.currentUser;
    final effectiveChatRepo = _chatRepo(context);
    final effectiveAuthRepo = widget.authRepository ?? scope?.authRepository ?? DefaultAuthRepository();
    final effectiveLockService = widget.appLockService ?? scope?.appLockService ?? DefaultAppLockService();

    return Scaffold(
      backgroundColor: AppTheme.background,
      body: IndexedStack(
        index: _tab,
        children: [
          InboxScreen(
            currentUser: currentUser,
            authRepository: effectiveAuthRepo,
            chatRepository: effectiveChatRepo,
            conversationRepository: widget.conversationRepository,
            onOpenProfile: () =>
                _selectTab(1, widget.conversationRepository, currentUser),
          ),
          if (_meVisited)
            ProfileScreen(
              embedded: true,
              currentUser: currentUser,
              authRepository: effectiveAuthRepo,
              appLockService: effectiveLockService,
              realtimeService: effectiveChatRepo.realtimeService,
              notificationService: effectiveChatRepo.notificationService,
              loveConnectionService: effectiveChatRepo.loveConnectionService,
              conversationSharingService:
                  effectiveChatRepo.conversationSharingService,
              chatRepository: effectiveChatRepo,
            )
          else
            const SizedBox.shrink(),
        ],
      ),
      bottomNavigationBar: DecoratedBox(
        decoration: const BoxDecoration(
          color: AppTheme.background,
          border: Border(top: BorderSide(color: AppTheme.divider, width: 0.5)),
        ),
        child: SafeArea(
          top: false,
          child: Row(
            children: [
              _NavItem(
                icon: Icons.chat_bubble_outline_rounded,
                label: 'Chats',
                selected: _tab == 0,
                onTap: () => _selectTab(0, widget.conversationRepository, currentUser),
              ),
              _NavItem(
                icon: Icons.person_outline_rounded,
                label: 'Me',
                selected: _tab == 1,
                onTap: () => _selectTab(1, widget.conversationRepository, currentUser),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _NavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = selected ? Colors.white : Colors.white54;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 56,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: color, size: 24),
              const SizedBox(height: 2),
              Text(label, style: TextStyle(color: color, fontSize: 11)),
            ],
          ),
        ),
      ),
    );
  }
}
