import 'dart:async';
import 'package:flutter/material.dart';
import 'package:chatbox/main.dart';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/core/utils/id_utils.dart';
import 'package:chatbox/models/media_attachment.dart';
import 'package:chatbox/models/message.dart';
import 'package:chatbox/models/user.dart';
import 'package:chatbox/models/user_presence.dart';
import 'package:chatbox/repositories/auth_repository.dart';
import 'package:chatbox/repositories/chat_repository.dart';
import 'package:chatbox/screens/media/private_media_viewer_screen.dart';
import 'package:chatbox/widgets/chat_header.dart';
import 'package:chatbox/widgets/date_divider.dart';
import 'package:chatbox/widgets/floating_hearts_overlay.dart';
import 'package:chatbox/widgets/message_bubble.dart';
import 'package:chatbox/widgets/message_reaction_picker.dart';
import 'package:chatbox/widgets/chat_input_field.dart';
import 'package:chatbox/widgets/love_code_sheet.dart';
import 'package:chatbox/core/theme/app_theme.dart';
import 'package:chatbox/widgets/top_notification_banner.dart';
import 'package:chatbox/screens/couple/couple_milestones_screen.dart';
import 'package:chatbox/screens/memories/shared_memories_screen.dart';

/// Main Chat Screen Widget (Phase 6 - Supporting Anonymous User Context & Sign Out)
class ChatScreen extends StatefulWidget {
  final String partnerName;
  final String partnerId;
  final User? currentUser;
  final ChatRepository? repository;
  final AuthRepository? authRepository;
  final bool isLoveConnection;

  const ChatScreen({
    super.key,
    required this.partnerName,
    required this.partnerId,
    this.currentUser,
    this.repository,
    this.authRepository,
    this.isLoveConnection = false,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  late final TextEditingController _messageController;
  late final ScrollController _scrollController;
  late final ChatRepository _chatRepository;

  List<ChatMessage> _messages = [];
  bool _isLoading = true;
  String? _loadError;

  // Phase 13: Real-Time state & subscriptions
  bool _isPartnerTyping = false;
  UserPresence? _partnerPresence;
  StreamSubscription<bool>? _typingSubscription;
  StreamSubscription<UserPresence>? _presenceSubscription;
  StreamSubscription<List<ChatMessage>>? _messageSubscription;
  StreamSubscription<String>? _luvBurstSubscription;

  // Phase 15: Media Messaging state
  MediaAttachment? _pendingAttachment;
  List<int>? _pendingAttachmentBytes;
  bool _isRecordingVoice = false;
  int _recordingSeconds = 0;
  Timer? _recordingTimer;

  String get _currentUserId =>
      widget.currentUser?.username ??
      widget.currentUser?.id ??
      AppConstants.currentUserId;
  String get _currentUsername => widget.currentUser?.username ?? 'You';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _chatRepository = widget.repository ?? LocalChatRepository();
    _messageController = TextEditingController();
    _scrollController = ScrollController();
    _loadMessagesFromRepository();
    _initRealtimeSubscriptions();
    final activeId = _currentUsername != 'You' ? _currentUsername : _currentUserId;
    _chatRepository.startRelayListener(activeId);
    _chatRepository.syncService.reconcile(currentUserId: activeId);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scopeRepo = AppScope.maybeOf(context)?.chatRepository;
    if (widget.repository == null && scopeRepo != null && _chatRepository != scopeRepo) {
      _chatRepository = scopeRepo;
      _messageSubscription?.cancel();
      _typingSubscription?.cancel();
      _presenceSubscription?.cancel();
      _luvBurstSubscription?.cancel();
      _initRealtimeSubscriptions();
    }
  }

  /// The message list is reversed, so offset 0 is the newest message. Only
  /// auto-scroll when the user hasn't scrolled up to read older history.
  void _scrollToLatestIfNearBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final offset = _scrollController.offset;
      if (offset > 0 && offset < 300) {
        _scrollController.animateTo(
          0.0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _initRealtimeSubscriptions() {
    // 1. Reactive messages stream from local SQLite
    _messageSubscription = _chatRepository
        .watchMessages(widget.partnerId, currentUserId: _currentUserId)
        .listen((updatedList) {
      debugPrint('UI STREAM EMIT: received ${updatedList.length} messages for ${widget.partnerId}');
      if (mounted) {
        setState(() {
          _messages = updatedList;
          _isLoading = false;
          _loadError = null;
        });
        // A new message arrived or was sent while the chat is open: keep it
        // in view if the user is already at (or near) the latest message.
        _scrollToLatestIfNearBottom();
      }
    });

    // 2. Typing indicator stream
    _typingSubscription = _chatRepository.realtimeService
        .watchTyping(
          currentUserId: _currentUserId,
          partnerId: widget.partnerId,
        )
        .listen((isTyping) {
      if (mounted) {
        setState(() {
          _isPartnerTyping = isTyping;
        });
      }
    });

    // 3. Presence stream
    _presenceSubscription = _chatRepository.realtimeService
        .watchPresence(
          currentUserId: _currentUserId,
          partnerId: widget.partnerId,
        )
        .listen((presence) {
      if (mounted) {
        setState(() {
          _partnerPresence = presence;
        });
      }
    });

    // 4. Update own presence to online
    _chatRepository.realtimeService.updatePresence(
      currentUserId: _currentUserId,
      partnerId: widget.partnerId,
      isOnline: true,
    );

    // 5. Phase 18: Luv burst stream
    _luvBurstSubscription = _chatRepository.coupleFeaturesService.luvBurstStream.listen((sender) {
      if (mounted) {
        FloatingHeartsOverlay.burst(context);
        InAppNotificationOverlay.show(
          context,
          title: 'Nest Love Alert',
          body: '❤️ $sender sent you luv!',
          isLoveSignal: true,
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '❤️ $sender sent you luv!',
              style: const TextStyle(
                color: AppTheme.notificationTextPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
            duration: const Duration(seconds: 2),
            backgroundColor: AppTheme.notificationSurface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(
                color: AppTheme.notificationLovePink,
                width: 1.2,
              ),
            ),
          ),
        );
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _chatRepository.realtimeService.pause();
    } else if (state == AppLifecycleState.resumed) {
      _chatRepository.realtimeService.resume();
      final activeId = _currentUsername != 'You' ? _currentUsername : _currentUserId;
      _chatRepository.startRelayListener(activeId);
      _chatRepository.syncService.reconcile(currentUserId: activeId);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _typingSubscription?.cancel();
    _presenceSubscription?.cancel();
    _messageSubscription?.cancel();
    _luvBurstSubscription?.cancel();
    _recordingTimer?.cancel();
    _chatRepository.realtimeService.stopWatchingPartner(
      currentUserId: _currentUserId,
      partnerId: widget.partnerId,
    );
    _chatRepository.realtimeService.sendTyping(
      currentUserId: _currentUserId,
      partnerId: widget.partnerId,
      isTyping: false,
    );
    _chatRepository.realtimeService.updatePresence(
      currentUserId: _currentUserId,
      partnerId: widget.partnerId,
      isOnline: false,
    );
    _chatRepository.realtimeService.pause();
    _messageController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// Load persisted messages via ChatRepository. History lives in the local
  /// database, so it survives navigation, backgrounding and restarts.
  Future<void> _loadMessagesFromRepository() async {
    try {
      final storedMessages = await _chatRepository.getMessages(
        widget.partnerId,
        currentUserId: _currentUserId,
      );
      if (mounted) {
        setState(() {
          _messages = storedMessages;
          _isLoading = false;
          _loadError = null;
        });
      }
      // Phase 12: Mark conversation as read and emit read receipts
      await _chatRepository.markConversationAsRead(
        widget.partnerId,
        currentUserId: _currentUserId,
      );
    } catch (e) {
      debugPrint('ChatScreen: failed to load messages: $e');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _loadError = 'Couldn\'t load messages. Tap to retry.';
        });
      }
    }
  }

  /// Send message: update UI, delegate persistence and dispatch to ChatRepository
  Future<void> _sendMessage() async {
    final text = _messageController.text.trim();
    final att = _pendingAttachment;
    final attBytes = _pendingAttachmentBytes;

    if (text.isEmpty && att == null) return;

    final normSender = HashUtils.normalizeUsername(_currentUserId);
    final normRecipient = HashUtils.normalizeUsername(widget.partnerId);

    final newMessage = ChatMessage(
      id: IdUtils.newId('msg'),
      senderId: normSender,
      recipientId: normRecipient,
      text: text,
      timestamp: DateTime.now(),
      type: att?.type ?? MessageType.text,
      status: MessageStatus.sending,
      mediaAttachment: att,
    );

    // Optimistic UI update
    setState(() {
      _messages.insert(0, newMessage);
      _pendingAttachment = null;
      _pendingAttachmentBytes = null;
    });

    _messageController.clear();

    // Auto-scroll to bottom
    if (_scrollController.hasClients && _scrollController.offset > 0) {
      _scrollController.animateTo(
        0.0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }

    // Immediately clear typing state
    _chatRepository.realtimeService.sendTyping(
      currentUserId: _currentUserId,
      partnerId: widget.partnerId,
      isTyping: false,
    );

    // Save and dispatch through ChatRepository
    try {
      if (att != null && attBytes != null) {
        await _chatRepository.sendMediaMessage(newMessage, attBytes);
      } else {
        await _chatRepository.sendMessage(newMessage);
      }
    } catch (e) {
      debugPrint('SEND: chat_screen caught send error: $e');
      if (!mounted) return;
      setState(() {
        final idx = _messages.indexWhere((m) => m.id == newMessage.id);
        if (idx != -1) {
          _messages[idx] = _messages[idx].copyWithStatus(MessageStatus.failed);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Message not sent: $e'),
          backgroundColor: const Color(0xFF383838),
          action: SnackBarAction(
            label: 'Retry',
            textColor: Colors.white,
            onPressed: () => _retryMessage(newMessage),
          ),
        ),
      );
    }
  }

  Future<void> _retryMessage(ChatMessage message) async {
    final ok = await _chatRepository.retryMessage(
      message.id,
      currentUserId: _currentUserId,
    );
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Still could not send. Check your connection and try again.'),
          backgroundColor: Color(0xFF383838),
        ),
      );
    }
  }

  void _onInputChanged(String text) {
    _chatRepository.realtimeService.sendTyping(
      currentUserId: _currentUserId,
      partnerId: widget.partnerId,
      isTyping: text.trim().isNotEmpty,
    );
  }

  void _openAttachmentOptions() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFF4A4A4A),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 16),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined, color: AppTheme.rose),
                title: const Text('Send Romantic Sunset Photo', style: TextStyle(color: Colors.white)),
                subtitle: const Text('Encrypted', style: TextStyle(color: Color(0xFFAAAAAA), fontSize: 12)),
                onTap: () async {
                  Navigator.of(ctx).pop();
                  final sampleBytes = await _chatRepository.mediaStorageService
                      .generateSampleMediaBytes(MessageType.image);
                  setState(() {
                    _pendingAttachment = MediaAttachment(
                      id: IdUtils.newId('img'),
                      type: MessageType.image,
                      fileName: 'Sunset_Memory_${DateTime.now().hour}${DateTime.now().minute}.png',
                      mimeType: 'image/png',
                      fileSizeBytes: sampleBytes.length,
                    );
                    _pendingAttachmentBytes = sampleBytes;
                  });
                },
              ),
              ListTile(
                leading: const Icon(Icons.mic_none_rounded, color: Colors.amberAccent),
                title: const Text('Record Voice Note', style: TextStyle(color: Colors.white)),
                subtitle: const Text('Hold to record', style: TextStyle(color: Color(0xFFAAAAAA), fontSize: 12)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _startVoiceRecording();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _startVoiceRecording() {
    setState(() {
      _isRecordingVoice = true;
      _recordingSeconds = 0;
    });
    _recordingTimer?.cancel();
    _recordingTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (mounted) {
        setState(() {
          _recordingSeconds++;
        });
      }
    });
  }

  void _cancelVoiceRecording() {
    _recordingTimer?.cancel();
    setState(() {
      _isRecordingVoice = false;
      _recordingSeconds = 0;
    });
  }

  Future<void> _sendVoiceRecording() async {
    final duration = _recordingSeconds > 0 ? _recordingSeconds : 3;
    _cancelVoiceRecording();
    final sampleAudio = await _chatRepository.mediaStorageService
        .generateSampleMediaBytes(MessageType.audio);

    final att = MediaAttachment(
      id: IdUtils.newId('audio'),
      type: MessageType.audio,
      fileName: 'Voice_Note_${DateTime.now().hour}${DateTime.now().minute}.m4a',
      mimeType: 'audio/m4a',
      fileSizeBytes: sampleAudio.length,
      durationMs: duration * 1000,
    );

    final newMsg = ChatMessage(
      id: IdUtils.newId('msg'),
      senderId: _currentUserId,
      recipientId: widget.partnerId,
      text: '',
      timestamp: DateTime.now(),
      type: MessageType.audio,
      status: MessageStatus.sending,
      mediaAttachment: att,
    );

    setState(() {
      _messages.insert(0, newMsg);
    });

    if (_scrollController.hasClients && _scrollController.offset > 0) {
      _scrollController.animateTo(
        0.0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }

    try {
      await _chatRepository.sendMediaMessage(newMsg, sampleAudio);
    } catch (_) {}
  }

  void _openMediaViewer(ChatMessage message) {
    if (message.mediaAttachment == null && message.type == MessageType.text) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PrivateMediaViewerScreen(
          message: message,
          storageService: _chatRepository.mediaStorageService,
        ),
      ),
    );
  }

  /// Handle "Send luv" quick action with floating hearts (Phase 18)
  void _sendLuv() {
    FloatingHeartsOverlay.burst(context);
    _chatRepository.coupleFeaturesService.sendLuvBurst(
      partnerUsername: widget.partnerName,
      currentUsername: _currentUsername,
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text(
          '💕 Love sent!',
          style: TextStyle(
            color: AppTheme.notificationTextPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
        duration: const Duration(seconds: 2),
        backgroundColor: AppTheme.notificationSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(
            color: AppTheme.notificationLovePink,
            width: 1.2,
          ),
        ),
      ),
    );
  }

  void _handleMessageReaction(ChatMessage message) async {
    final emoji = await MessageReactionPicker.show(context);
    if (!mounted) return;
    if (emoji != null) {
      await _chatRepository.coupleFeaturesService.toggleReaction(
        messageId: message.id,
        partnerUsername: widget.partnerName,
        currentUsername: _currentUsername,
        emoji: emoji,
      );
      if (!mounted) return;
      final updated = await _chatRepository.getMessages(
        widget.partnerId,
        currentUserId: _currentUserId,
      );
      if (mounted) {
        setState(() {
          _messages = updated;
        });
      }
    }
  }

  void _openMemories() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SharedMemoriesScreen(
          partnerUsername: widget.partnerName,
          chatRepository: _chatRepository,
        ),
      ),
    );
  }

  void _openCoupleSpace() async {
    final conn = await _chatRepository.loveConnectionService.getLoveConnection(
      currentUserId: _currentUserId,
    );
    if (!mounted) return;
    if (conn == null || !conn.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Connect your partner first'),
          backgroundColor: Color(0xFF383838),
        ),
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CoupleMilestonesScreen(
          loveConnection: conn,
          chatRepository: _chatRepository,
          currentUsername: _currentUsername,
        ),
      ),
    );
  }

  Future<void> _handleShareConversation() async {
    try {
      final conn = await _chatRepository.loveConnectionService.getLoveConnection(
        currentUserId: _currentUserId,
      );
      if (!mounted) return;

      if (conn == null || !conn.isConnected) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Connect your partner first'),
            backgroundColor: Color(0xFF383838),
          ),
        );
        return;
      }

      await LoveCodeSheet.show(
        context,
        conversationPartner: widget.partnerName,
        currentUserId: _currentUserId,
        currentUsername: _currentUsername,
        lovePartnerUsername: conn.partnerUsername,
        sharingService: _chatRepository.conversationSharingService,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Couldn\'t share'),
          backgroundColor: const Color(0xFF2E1A1A),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isLovePartner = widget.isLoveConnection;

    return FloatingHeartsOverlay(
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Column(
          children: [
            /// Floating Pill-Shaped Header
            ChatHeader(
              partnerName: widget.partnerName,
              currentUsername: _currentUsername,
              isTyping: _isPartnerTyping,
              presenceText: _partnerPresence?.statusText,
              onSendLuv: _sendLuv,
              onShareConversation: isLovePartner ? _handleShareConversation : null,
              onOpenMemories: _openMemories,
              onOpenCoupleSpace: isLovePartner ? _openCoupleSpace : null,
              onSignOut: widget.authRepository != null
                  ? () async {
                      AppScope.maybeOf(context)?.appLockService.lockApp();
                      await widget.authRepository!.signOut();
                    }
                  : null,
            ),

            /// Chat Messages Area
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(
                        color: Colors.white38,
                      ),
                    )
                  : _loadError != null
                      ? _ChatStatusMessage(
                          icon: Icons.error_outline,
                          message: _loadError!,
                          actionLabel: 'Retry',
                          onAction: () {
                            setState(() => _isLoading = true);
                            _loadMessagesFromRepository();
                          },
                        )
                      : _messages.isEmpty
                          ? _ChatStatusMessage(
                              icon: Icons.lock_outline,
                              message:
                                  'No messages yet',
                            )
                          : GestureDetector(
                      onTap: () => FocusScope.of(context).unfocus(),
                      behavior: HitTestBehavior.translucent,
                      child: _ChatMessageArea(
                        messages: _messages,
                        scrollController: _scrollController,
                        currentUserId: _currentUserId,
                        onMediaTap: _openMediaViewer,
                        onMessageReaction: _handleMessageReaction,
                        onRetryMessage: _retryMessage,
                      ),
                    ),
            ),

          /// Bottom Input Bar
          ChatInputField(
            controller: _messageController,
            onChanged: _onInputChanged,
            onSendPressed: _sendMessage,
            onAttachmentPressed: _openAttachmentOptions,
            onVoiceRecordPressed: _startVoiceRecording,
            isRecording: _isRecordingVoice,
            recordingDurationSeconds: _recordingSeconds,
            onCancelRecording: _cancelVoiceRecording,
            onSendRecording: _sendVoiceRecording,
            pendingAttachment: _pendingAttachment,
            onRemovePendingAttachment: () {
              setState(() {
                _pendingAttachment = null;
                _pendingAttachmentBytes = null;
              });
            },
          ),
        ],
      ),
    ),
  );
}
}

/// Centered empty / error state for the chat body.
class _ChatStatusMessage extends StatelessWidget {
  final IconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  const _ChatStatusMessage({
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white24, size: 40),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white54, fontSize: 14, height: 1.4),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 12),
              TextButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Chat message area with reverse scrolling, date grouping, and status tracking
class _ChatMessageArea extends StatelessWidget {
  final List<ChatMessage> messages;
  final ScrollController scrollController;
  final String currentUserId;
  final Function(ChatMessage)? onMediaTap;
  final Function(ChatMessage)? onMessageReaction;
  final Function(ChatMessage)? onRetryMessage;

  const _ChatMessageArea({
    required this.messages,
    required this.scrollController,
    this.currentUserId = AppConstants.currentUserId,
    this.onMediaTap,
    this.onMessageReaction,
    this.onRetryMessage,
  });

  bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      controller: scrollController,
      reverse: true,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      itemCount: messages.length,
      itemBuilder: (context, index) {
        final message = messages[index];

        final isOldestOverall = index == messages.length - 1;
        final hasPrecedingMessage = index + 1 < messages.length;
        final isFirstMessageOfDay = isOldestOverall ||
            (hasPrecedingMessage &&
                !_isSameDay(
                    message.timestamp, messages[index + 1].timestamp));

        bool showTimestamp = true;
        if (!isFirstMessageOfDay && hasPrecedingMessage) {
          final prevMessage = messages[index + 1];
          final sameSender = prevMessage.senderId == message.senderId;
          final timeDiff = message.timestamp
              .difference(prevMessage.timestamp)
              .inMinutes
              .abs();
          if (sameSender && timeDiff < 2) {
            showTimestamp = false;
          }
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isFirstMessageOfDay) DateDivider(dateTime: message.timestamp),
            Padding(
              padding: EdgeInsets.only(
                bottom: showTimestamp ? 6.0 : 3.0,
                top: 2.0,
              ),
              child: MessageBubble(
                message: message,
                isSent: message.isSentBy(currentUserId),
                showTimestamp: showTimestamp,
                onMediaTap: onMediaTap != null ? () => onMediaTap!(message) : null,
                onLongPress: onMessageReaction != null ? () => onMessageReaction!(message) : null,
                onReactionTap: onMessageReaction != null ? () => onMessageReaction!(message) : null,
                onRetryTap: message.status == MessageStatus.failed && onRetryMessage != null
                    ? () => onRetryMessage!(message)
                    : null,
              ),
            ),
          ],
        );
      },
    );
  }
}
