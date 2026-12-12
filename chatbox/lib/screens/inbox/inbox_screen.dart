import 'dart:async';
import 'package:flutter/material.dart';
import 'package:chatbox/screens/discover/discover_users_screen.dart';
import 'package:chatbox/widgets/user_profile_sheet.dart';
import 'package:chatbox/main.dart';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/core/theme/app_theme.dart';
import 'package:chatbox/models/conversation.dart';
import 'package:chatbox/models/love_connection.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/repositories/auth_repository.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/repositories/conversation_repository.dart';
import 'package:chatbox/screens/chat_screen.dart';
import 'package:chatbox/widgets/conversation_tile.dart';
import 'package:chatbox/services/server_connection_service.dart';
import 'package:chatbox/services/user_directory_service.dart';
import 'package:chatbox/core/utils/hash_utils.dart';

/// Primary Inbox Screen displaying Love Connection and multi-user conversations
class InboxScreen extends StatefulWidget {
  final User? currentUser;
  final AuthRepository? authRepository;
  final ChatRepository? chatRepository;
  final ConversationRepository? conversationRepository;
  final VoidCallback? onOpenProfile;

  const InboxScreen({
    super.key,
    this.currentUser,
    this.authRepository,
    this.chatRepository,
    this.conversationRepository,
    this.onOpenProfile,
  });

  @override
  State<InboxScreen> createState() => _InboxScreenState();
}

class _InboxScreenState extends State<InboxScreen> {
  late ConversationRepository _conversationRepo;
  late ChatRepository _chatRepository;
  late AuthRepository _authRepository;
  final TextEditingController _searchController = TextEditingController();
  StreamSubscription<List<Conversation>>? _conversationsSub;
  StreamSubscription<dynamic>? _notificationSub;
  StreamSubscription<LoveConnection?>? _loveConnectionSub;
  StreamSubscription<ServerConnectionStatus>? _connectionSub;
  ServerConnectionStatus _connectionStatus =
      ServerConnectionService.instance.currentStatus;

  List<Conversation> _allConversations = [];
  List<Conversation> _filteredConversations = [];
  List<DirectoryProfile> _remoteSearchResults = [];
  Timer? _searchDebounceTimer;
  bool _isLoading = true;
  bool _isSearchingRemote = false;
  String? _searchError;
  int _searchRequestId = 0;
  final Map<String, String?> _knownPublicKeys = {};
  String _searchQuery = '';
  User? _resolvedCurrentUser;
  String? _subscribedUserId;

  String get _activeUserId =>
      widget.currentUser?.username ??
      widget.currentUser?.id ??
      _resolvedCurrentUser?.username ??
      _resolvedCurrentUser?.id ??
      _chatRepository.database.activeUsername ??
      AppConstants.currentUserId;

  @override
  void initState() {
    super.initState();
    _resolvedCurrentUser = widget.currentUser;
    _conversationRepo =
        widget.conversationRepository ?? LocalConversationRepository();
    _chatRepository = widget.chatRepository ?? LocalChatRepository();
    _authRepository = widget.authRepository ?? DefaultAuthRepository();
    _searchController.addListener(_onSearchChanged);
    _subscribeUserStreams();
    _loadConversations();
    _ensureRelayListener();
    _connectionStatus = ServerConnectionService.instance.currentStatus;
    _connectionSub = ServerConnectionService.instance.statusStream.listen((status) {
      final becameConnected =
          !_connectionStatus.rtdbConnected && status.rtdbConnected;
      if (mounted) {
        setState(() {
          _connectionStatus = status;
        });
      } else {
        _connectionStatus = status;
      }
      if (becameConnected) {
        final activeId = _activeUserId;
        if (activeId.isNotEmpty && activeId != AppConstants.currentUserId) {
          _chatRepository.syncService.reconcile(currentUserId: activeId);
        }
      }
    });
  }

  void _subscribeUserStreams() {
    final activeId = _activeUserId;
    _subscribedUserId = activeId;

    _conversationsSub?.cancel();
    _conversationsSub = _conversationRepo
        .watchConversations(currentUserId: activeId)
        .listen((conversations) {
      if (mounted) {
        setState(() {
          _allConversations = conversations;
          _applySearchFilter();
          _isLoading = false;
        });
      }
    });

    _notificationSub?.cancel();
    _notificationSub = _chatRepository.notificationService.onNotificationDisplayed
        .listen((_) => _loadConversations());

    _loveConnectionSub?.cancel();
    if (widget.conversationRepository == null || widget.chatRepository != null) {
      final loveUserId = widget.currentUser?.id ?? _resolvedCurrentUser?.id ?? activeId;
      _loveConnectionSub = _chatRepository.loveConnectionService
          .watchLoveConnection(currentUserId: loveUserId)
          .listen((_) {
        if (mounted) {
          _loadConversations();
        }
      }, onError: (_) {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = AppScope.maybeOf(context);
    bool repoChanged = false;
    if (scope != null) {
      if (widget.chatRepository == null && _chatRepository != scope.chatRepository) {
        _chatRepository = scope.chatRepository;
        repoChanged = true;
      }
      if (widget.authRepository == null && _authRepository != scope.authRepository) {
        _authRepository = scope.authRepository;
      }
    }
    if (repoChanged) {
      _subscribeUserStreams();
    }
    _ensureRelayListener();
  }

  @override
  void didUpdateWidget(covariant InboxScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final userChanged = oldWidget.currentUser?.id != widget.currentUser?.id ||
        oldWidget.currentUser?.username != widget.currentUser?.username;
    final repoChanged = oldWidget.chatRepository != widget.chatRepository ||
        oldWidget.conversationRepository != widget.conversationRepository;

    if (userChanged || repoChanged) {
      if (widget.currentUser != null) {
        _resolvedCurrentUser = widget.currentUser;
      }
      if (widget.chatRepository != null) {
        _chatRepository = widget.chatRepository!;
      }
      if (widget.conversationRepository != null) {
        _conversationRepo = widget.conversationRepository!;
      }
      _subscribeUserStreams();
      _ensureRelayListener();
      _loadConversations();
    }
  }

  Future<void> _ensureRelayListener() async {
    try {
      String? resolvedId = widget.currentUser?.username ?? widget.currentUser?.id;
      if (resolvedId == null || resolvedId.isEmpty || resolvedId == AppConstants.currentUserId) {
        if (_resolvedCurrentUser != null && _resolvedCurrentUser!.username.isNotEmpty) {
          resolvedId = _resolvedCurrentUser!.username;
        } else {
          try {
            final user = await _authRepository.getCurrentUser();
            if (user != null && user.username.isNotEmpty) {
              _resolvedCurrentUser = user;
              resolvedId = user.username;
            }
          } catch (_) {}
        }
      }

      resolvedId ??= _chatRepository.database.activeUsername;
      if (resolvedId != null && resolvedId.isNotEmpty && resolvedId != AppConstants.currentUserId) {
        _chatRepository.startRelayListener(resolvedId);
        if (_subscribedUserId != _activeUserId && mounted) {
          _subscribeUserStreams();
          await _loadConversations();
        }
        try {
          await _chatRepository.syncService.reconcile(currentUserId: resolvedId);
        } catch (_) {}
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _searchDebounceTimer?.cancel();
    _conversationsSub?.cancel();
    _notificationSub?.cancel();
    _loveConnectionSub?.cancel();
    _connectionSub?.cancel();
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _applySearchFilter() {
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) {
      _filteredConversations = _allConversations;
    } else {
      _filteredConversations = _allConversations.where((c) {
        final nameMatch = c.partner.displayName.toLowerCase().contains(query);
        final usernameMatch = c.partner.username.toLowerCase().contains(query);
        final messageMatch = c.lastMessage?.text.toLowerCase().contains(query) ?? false;
        return nameMatch || usernameMatch || messageMatch;
      }).toList();
    }
  }

  void _onSearchChanged() {
    final query = _searchController.text.trim();
    final clean = HashUtils.rawUsername(query);
    setState(() {
      _searchQuery = query;
      _applySearchFilter();
      _searchError = null;
    });

    _searchDebounceTimer?.cancel();
    _searchRequestId++;
    final currentRequestId = _searchRequestId;

    if (clean.length >= 3) {
      setState(() {
        _isSearchingRemote = true;
      });
      _searchDebounceTimer = Timer(const Duration(milliseconds: 300), () async {
        try {
          final match = await DefaultUserDirectoryService().lookupProfile(clean);
          final results = <DirectoryProfile>[?match];
          if (_searchRequestId != currentRequestId || !mounted) return;

          for (final p in results) {
            final acc = await _chatRepository.database.getAccountByUsername(p.username);
            if (acc != null) {
              _knownPublicKeys[p.username] = acc.publicIdentityKey;
            }
          }

          if (mounted && _searchRequestId == currentRequestId) {
            final selfHandle = HashUtils.rawUsername(_activeUserId).toLowerCase();
            final filteredResults = results
                .where((p) => HashUtils.rawUsername(p.username).toLowerCase() != selfHandle)
                .toList();
            setState(() {
              _remoteSearchResults = filteredResults;
              _isSearchingRemote = false;
              _searchError = null;
            });
          }
        } catch (e) {
          if (mounted && _searchRequestId == currentRequestId) {
            setState(() {
              _isSearchingRemote = false;
              _searchError = 'Search failed, check connection';
            });
          }
        }
      });
    } else {
      setState(() {
        _remoteSearchResults = [];
        _isSearchingRemote = false;
      });
    }
  }

  Future<void> _refreshInboxAndConnection() async {
    final status = await ServerConnectionService.instance.reconnect();
    if (mounted) {
      setState(() {
        _connectionStatus = status;
      });
    }
    final activeId = _activeUserId;
    if (activeId.isNotEmpty && activeId != AppConstants.currentUserId) {
      try {
        await _chatRepository.syncService.reconcile(currentUserId: activeId);
      } catch (_) {}
    }
    await _loadConversations();
  }

  void _showConnectionDetailsDialog() {
    final status = _connectionStatus;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF242424),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Icon(
              status.isFullyConnected
                  ? Icons.cloud_done_outlined
                  : (status.rtdbConnected
                        ? Icons.cloud_queue_outlined
                        : Icons.cloud_off_outlined),
              color: status.isFullyConnected
                  ? const Color(0xFF00E676)
                  : (status.rtdbConnected ? Colors.amberAccent : Colors.redAccent),
              size: 22,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Server: ${status.statusLabel}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          status.detailMessage,
          style: const TextStyle(color: Colors.white70, fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: Colors.black,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            onPressed: () async {
              Navigator.of(ctx).pop();
              final updated = await ServerConnectionService.instance.reconnect();
              if (!mounted) return;
              setState(() => _connectionStatus = updated);
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('Server status: ${updated.statusLabel}'),
                  backgroundColor: const Color(0xFF383838),
                ),
              );
            },
            child: const Text('Reconnect', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Future<void> _loadConversations() async {
    final conversations = await _conversationRepo.getConversations(
      currentUserId: _activeUserId,
    );
    if (mounted) {
      setState(() {
        _allConversations = conversations;
        _applySearchFilter();
        _isLoading = false;
      });
    }
  }

  void _openConversation(Conversation conversation) {
    _conversationRepo.markAsRead(
      conversation.id,
      currentUserId: _activeUserId,
    );
    final partnerId = conversation.partner.username.isNotEmpty
        ? conversation.partner.username
        : conversation.partner.id;
    final effectiveUser = widget.currentUser ?? _resolvedCurrentUser;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => ChatScreen(
          partnerName: conversation.partner.displayName,
          partnerId: partnerId,
          currentUser: effectiveUser,
          repository: _chatRepository,
          authRepository: _authRepository,
          isLoveConnection: conversation.isLoveConnection,
        ),
        settings: const RouteSettings(name: '/chat'),
      ),
    ).then((_) => _loadConversations());
  }

  Future<bool> _showDeleteConfirmationDialog(Conversation conversation) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF242424),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          'Delete chat with ${conversation.partner.displayName}?',
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: 17,
          ),
        ),
        content: Text(
          conversation.isLoveConnection
              ? 'This will permanently delete your message history with ${conversation.partner.username} from this device. Your Love Connection status will remain intact unless you disconnect in Profile.'
              : 'This will permanently delete your conversation history with ${conversation.partner.username} from this device.',
          style: const TextStyle(color: Colors.white70, fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Future<void> _performDeleteConversation(Conversation conversation) async {
    final partnerId = conversation.partner.username.isNotEmpty
        ? conversation.partner.username
        : conversation.partner.id;

    await _chatRepository.clearConversation(
      partnerId,
      currentUserId: _activeUserId,
    );
    await _conversationRepo.deleteConversation(
      conversation.id,
      partnerUsername: partnerId,
      currentUserId: _activeUserId,
    );

    if (mounted) {
      setState(() {
        _allConversations = _allConversations
            .where((c) => c.id != conversation.id)
            .toList();
        _applySearchFilter();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Deleted chat with ${conversation.partner.displayName}'),
          backgroundColor: const Color(0xFF383838),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _confirmAndDeleteConversation(Conversation conversation) async {
    final confirmed = await _showDeleteConfirmationDialog(conversation);
    if (confirmed && mounted) {
      await _performDeleteConversation(conversation);
    }
  }

  Widget _buildConversationItem(Conversation conv) {
    return Dismissible(
      key: ValueKey('conv_dismiss_${_activeUserId}_${conv.id}'),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) => _showDeleteConfirmationDialog(conv),
      onDismissed: (_) => _performDeleteConversation(conv),
      background: Container(
        margin: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 5.0),
        padding: const EdgeInsets.symmetric(horizontal: 22.0),
        decoration: BoxDecoration(
          color: Colors.redAccent.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(20),
        ),
        alignment: Alignment.centerRight,
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Delete',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 13,
              ),
            ),
            SizedBox(width: 6),
            Icon(Icons.delete_outline, color: Colors.white, size: 20),
          ],
        ),
      ),
      child: ConversationTile(
        conversation: conv,
        currentUserId: _activeUserId,
        onTap: () => _openConversation(conv),
        onLongPress: () => _confirmAndDeleteConversation(conv),
        onDelete: () => _confirmAndDeleteConversation(conv),
      ),
    );
  }

  /// Opens the people directory; returns here with the chosen profile.
  Future<void> _openDiscover() async {
    final selected = await Navigator.of(context).push<DirectoryProfile>(
      MaterialPageRoute(
        builder: (_) => DiscoverUsersScreen(currentUsername: _activeUserId),
        settings: const RouteSettings(name: '/discover'),
      ),
    );
    if (selected != null && mounted) {
      await _startChatWith(selected);
    }
  }

  Future<void> _openProfileThenChat(DirectoryProfile profile) async {
    final wantsMessage = await showUserProfileSheet(
      context,
      profile: profile,
      currentUsername: _activeUserId,
    );
    if (wantsMessage && mounted) {
      await _startChatWith(profile);
    }
  }

  /// Starts (or reopens) the single conversation with a registered user.
  Future<void> _startChatWith(DirectoryProfile profile) async {
    final clean = HashUtils.rawUsername(profile.username);
    if (clean.isEmpty) return;
    if (clean == HashUtils.rawUsername(_activeUserId)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('You cannot start a conversation with yourself.'),
          backgroundColor: Color(0xFF383838),
        ),
      );
      return;
    }
    final partnerUser = User(
      id: profile.accountId.isNotEmpty ? profile.accountId : 'user_$clean',
      username: HashUtils.normalizeUsername(clean),
      displayName: displayNameForUsername(clean),
      publicIdentityKey: profile.publicIdentityKey,
      isCurrentUser: false,
    );
    try {
      final conv = await _conversationRepo.startOrGetConversation(
        partner: partnerUser,
        currentUserId: _activeUserId,
      );
      if (mounted) _openConversation(conv);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not start the conversation: $e'),
          backgroundColor: const Color(0xFF383838),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final loveConversations =
        _filteredConversations.where((c) => c.isLoveConnection).toList();
    final otherConversations =
        _filteredConversations.where((c) => !c.isLoveConnection).toList();

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            /// Floating Pill App Header
            _buildInboxHeader(),

            /// Search Bar
            _buildSearchBar(),

            const SizedBox(height: 8),

            /// Conversation List Content
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(color: Colors.white38),
                    )
                  : RefreshIndicator(
                      color: Colors.white,
                      backgroundColor: const Color(0xFF383838),
                      onRefresh: _refreshInboxAndConnection,
                      child: _searchQuery.isNotEmpty &&
                              _filteredConversations.isEmpty &&
                              _remoteSearchResults.isEmpty
                          ? _buildEmptyState()
                          : ListView(
                              padding: const EdgeInsets.only(bottom: 24),
                              children: [
                                if (_searchQuery.isNotEmpty) ...[
                                  if (HashUtils.rawUsername(_searchQuery).length < 3)
                                    const Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 22.0, vertical: 8.0),
                                      child: Text(
                                        'Type at least 3 characters to search network users',
                                        style: TextStyle(
                                          color: Colors.white38,
                                          fontSize: 12,
                                          fontStyle: FontStyle.italic,
                                        ),
                                      ),
                                    ),

                                  if (_isSearchingRemote)
                                    const Padding(
                                      padding: EdgeInsets.symmetric(vertical: 16),
                                      child: Center(
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white70,
                                              ),
                                            ),
                                            SizedBox(width: 10),
                                            Text(
                                              'Searching network users...',
                                              style: TextStyle(color: Colors.white54, fontSize: 13),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),

                                  if (_searchError != null)
                                    Container(
                                      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                      decoration: BoxDecoration(
                                        color: Colors.red.withValues(alpha: 0.15),
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(color: Colors.redAccent.withValues(alpha: 0.3)),
                                      ),
                                      child: Row(
                                        children: [
                                          const Icon(Icons.wifi_off_rounded, color: Colors.redAccent, size: 18),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              _searchError!,
                                              style: const TextStyle(color: Colors.redAccent, fontSize: 13),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),

                                  /// Local conversation search matches
                                  if (_filteredConversations.isNotEmpty) ...[
                                    _buildSectionHeader(
                                      'SEARCH RESULTS (${_filteredConversations.length})',
                                    ),
                                    ..._filteredConversations.map(_buildConversationItem),
                                    const SizedBox(height: 12),
                                  ],
                                  /// Discovered directory users from Firebase / registry
                                  if (_remoteSearchResults.isNotEmpty) ...[
                                    _buildSectionHeader(
                                      'DISCOVERED USERS (${_remoteSearchResults.length})',
                                      hasAccent: true,
                                    ),
                                    ..._remoteSearchResults.map((profile) {
                                      final cleanHandle = HashUtils.rawUsername(profile.username);
                                      final displayName = cleanHandle.isNotEmpty
                                          ? cleanHandle[0].toUpperCase() + cleanHandle.substring(1)
                                          : profile.username;
                                      final hasKnownKey = _knownPublicKeys.containsKey(profile.username);
                                      final knownKey = _knownPublicKeys[profile.username];
                                      final keyChanged = hasKnownKey &&
                                          knownKey != null &&
                                          knownKey.isNotEmpty &&
                                          knownKey != profile.publicIdentityKey;
                                      final isVerified = hasKnownKey && knownKey == profile.publicIdentityKey;

                                      return ListTile(
                                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                                        leading: CircleAvatar(
                                          backgroundColor: const Color(0xFF383838),
                                          child: Text(
                                            displayName.isNotEmpty ? displayName[0] : '?',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                        title: Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                displayName,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            if (keyChanged)
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                decoration: BoxDecoration(
                                                  color: Colors.amber.withValues(alpha: 0.2),
                                                  borderRadius: BorderRadius.circular(6),
                                                  border: Border.all(color: Colors.amberAccent),
                                                ),
                                                child: const Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    Icon(Icons.warning_amber_rounded, color: Colors.amberAccent, size: 12),
                                                    SizedBox(width: 4),
                                                    Text(
                                                      'Key Changed',
                                                      style: TextStyle(
                                                        color: Colors.amberAccent,
                                                        fontSize: 10,
                                                        fontWeight: FontWeight.bold,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              )
                                            else if (isVerified)
                                              const Icon(Icons.verified, color: Colors.blueAccent, size: 16),
                                          ],
                                        ),
                                        subtitle: Text(
                                          profile.username,
                                          style: const TextStyle(
                                            color: Colors.white54,
                                            fontSize: 13,
                                          ),
                                        ),
                                        trailing: const Icon(
                                          Icons.chat_bubble_outline,
                                          color: Colors.white70,
                                          size: 20,
                                        ),
                                        onTap: () => _openProfileThenChat(profile),
                                      );
                                    }),
                                  ],
                                ] else ...[
                                  /// Love Connection Section (Always pinned at top when not searching)
                                  _buildSectionHeader(
                                    loveConversations.isNotEmpty
                                        ? '❤️ LOVE CONNECTION'
                                        : '❤️ LOVE CONNECTION (0/1)',
                                    hasAccent: true,
                                  ),
                                  if (loveConversations.isNotEmpty)
                                    ...loveConversations.map(_buildConversationItem)
                                  else
                                    _buildEmptyLoveCard(),
                                  const SizedBox(height: 14),

                                  /// Regular Conversations Section
                                  if (otherConversations.isNotEmpty) ...[
                                    _buildSectionHeader(
                                      'CONVERSATIONS (${otherConversations.length})',
                                    ),
                                    ...otherConversations.map(_buildConversationItem),
                                  ] else if (loveConversations.isEmpty) ...[
                                    const SizedBox(height: 32),
                                    _buildNoConversationsPlaceholder(),
                                  ],
                                ],
                              ],
                            ),
                    ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _openDiscover,
        backgroundColor: Colors.white,
        foregroundColor: Colors.black,
        elevation: 3,
        shape: const CircleBorder(),
        tooltip: 'Find people',
        child: const Icon(Icons.add, size: 28),
      ),
    );
  }

  Widget _buildInboxHeader() {
    final currentUsername = widget.currentUser?.username ??
        _resolvedCurrentUser?.username ??
        _chatRepository.database.activeUsername ??
        '';
    final cleanUsername = currentUsername.replaceFirst(RegExp(r'^@+'), '').trim();
    final avatarChar = cleanUsername.isNotEmpty
        ? cleanUsername[0].toUpperCase()
        : (currentUsername.isNotEmpty ? currentUsername[0].toUpperCase() : '?');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF383838),
          borderRadius: BorderRadius.circular(24),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        child: Row(
          children: [
            /// App Logo / Name
            Row(
              children: [
                Container(
                  width: 26,
                  height: 26,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                  padding: const EdgeInsets.all(3.5),
                  child: Image.asset(
                    'assets/images/logo_icon.png',
                    fit: BoxFit.contain,
                  ),
                ),
                const SizedBox(width: 8),
                const Text(
                  'Nest',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.8,
                  ),
                ),
                if (_connectionStatus.mode != ServerConnectionMode.testing) ...[
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: _showConnectionDetailsDialog,
                    child: Container(
                      key: const ValueKey('server_connection_pill'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF222222),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _connectionStatus.isFullyConnected
                                  ? const Color(0xFF00E676)
                                  : (_connectionStatus.rtdbConnected
                                        ? Colors.amberAccent
                                        : Colors.redAccent),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            _connectionStatus.statusLabel,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(width: 8),

            /// Current User Pill with Avatar & Tap for Profile
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: GestureDetector(
                  onTap: widget.onOpenProfile,
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF222222),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircleAvatar(
                          radius: 11,
                          backgroundColor: Colors.white,
                          child: Text(
                            avatarChar,
                            style: const TextStyle(
                              color: Colors.black,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            currentUsername,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 4.0),
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF222222),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: const Color(0xFF333333)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 2.0),
        child: Row(
          children: [
            const Icon(Icons.search, color: Colors.white54, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                controller: _searchController,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                cursorColor: Colors.white,
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  hintText: 'Search conversations or @username...',
                  hintStyle: TextStyle(color: Colors.white38, fontSize: 14),
                ),
              ),
            ),
            if (_searchQuery.isNotEmpty)
              GestureDetector(
                onTap: () => _searchController.clear(),
                child: const Icon(Icons.close, color: Colors.white54, size: 18),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionHeader(String title, {bool hasAccent = false}) {
    return Padding(
      padding: const EdgeInsets.only(left: 22.0, right: 22.0, top: 12.0, bottom: 6.0),
      child: Text(
        title,
        style: TextStyle(
          color: hasAccent ? const Color(0xFFFF6B81) : AppTheme.textSecondary,
          fontSize: 12,
          fontWeight: FontWeight.bold,
          letterSpacing: 1.1,
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    final clean = HashUtils.rawUsername(_searchQuery);
    final String title;
    final String subtitle;
    final IconData icon;

    if (_searchError != null) {
      icon = Icons.wifi_off_rounded;
      title = 'Search failed, check connection';
      subtitle = 'Unable to reach the network directory. Please check your connection.';
    } else if (_isSearchingRemote) {
      icon = Icons.search;
      title = 'Searching directory...';
      subtitle = 'Looking up "$_searchQuery" across users.';
    } else if (clean.length < 3 && _searchQuery.isNotEmpty) {
      icon = Icons.text_fields_rounded;
      title = 'Keep typing...';
      subtitle = 'Type at least 3 characters to search network users.';
    } else if (_searchQuery.isNotEmpty) {
      icon = Icons.search_off;
      title = 'No user found';
      subtitle = 'No registered users found matching "$_searchQuery".';
    } else {
      icon = Icons.chat_bubble_outline;
      title = 'Your inbox is clear';
      subtitle = 'Tap the + button below to start a private conversation.';
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              color: Colors.white30,
              size: 48,
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: const TextStyle(color: Colors.white54, fontSize: 13),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyLoveCard() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            const Color(0xFFFF4D6D).withValues(alpha: 0.15),
            const Color(0xFF383838),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: const Color(0xFFFF6B81).withValues(alpha: 0.3),
        ),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFFF4D6D).withValues(alpha: 0.2),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.favorite,
              color: Color(0xFFFF6B81),
              size: 24,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Connect your Love Partner (0/1)',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 3),
                const Text(
                  'Establish a private couple connection for your shared world.',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: widget.onOpenProfile,
            style: TextButton.styleFrom(
              backgroundColor: const Color(0xFFFF4D6D),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
            ),
            child: const Text(
              'Connect',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoConversationsPlaceholder() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32.0),
        child: Column(
          children: [
            const Icon(Icons.chat_bubble_outline, color: Colors.white30, size: 40),
            const SizedBox(height: 12),
            const Text(
              'No individual chats yet',
              style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            const Text(
              'Find someone by username to start a private, end-to-end encrypted conversation.',
              style: TextStyle(color: Colors.white54, fontSize: 13),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const ValueKey('inbox_find_people_button'),
              onPressed: _openDiscover,
              icon: const Icon(Icons.person_search, size: 18),
              label: const Text('Find people'),
            ),
          ],
        ),
      ),
    );
  }

}
