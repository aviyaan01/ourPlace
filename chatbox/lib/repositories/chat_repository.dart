import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:chatbox/core/config/app_environment.dart';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/core/errors/app_exception.dart';
import 'package:chatbox/core/utils/crypto_key_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:chatbox/database/local_database.dart';
import 'package:chatbox/models/media_attachment.dart';
import 'package:chatbox/models/message.dart';
import 'package:chatbox/repositories/conversation_repository.dart';
import 'package:chatbox/services/chat_service.dart';
import 'package:chatbox/services/conversation_sharing_service.dart';
import 'package:chatbox/services/couple_features_service.dart';
import 'package:chatbox/services/encryption_service.dart';
import 'package:chatbox/services/love_connection_service.dart';
import 'package:chatbox/services/media_encryption_service.dart';
import 'package:chatbox/services/media_relay_service.dart';
import 'package:chatbox/services/media_storage_service.dart';
import 'package:chatbox/services/notification_service.dart';
import 'package:chatbox/services/realtime_service.dart';
import 'package:chatbox/services/sync_service.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/services/user_directory_service.dart';

/// Abstract contract for chat messaging operations
abstract class ChatRepository {
  Future<List<ChatMessage>> getMessages(String partnerId, {String? currentUserId});
  Future<List<ChatMessage>> getMessagesPaginated(
    String partnerId, {
    String? currentUserId,
    required int offset,
    required int limit,
  });
  Stream<List<ChatMessage>> watchMessages(String partnerId, {String? currentUserId});
  Future<void> sendMessage(ChatMessage message);
  Future<ChatMessage> processIncomingMessage(ChatMessage rawMessage);
  Future<List<ChatMessage>> syncPendingRelayMessages(String currentUserId);
  Stream<ChatMessage> listenToIncomingRelayMessages(String currentUserId);
  Future<bool> updateMessageStatus(String messageId, MessageStatus status);
  Future<bool> deleteMessage(String messageId);
  Future<List<ChatMessage>> searchMessages(String partnerId, String query, {String? currentUserId});
  Future<void> clearConversation(String partnerId, {String? currentUserId});
  Future<int> getMessageCount(String partnerId, {String? currentUserId});
  Future<void> seedInitialMessages(List<ChatMessage> initialMessages);

  // Phase 12 Message Synchronization additions
  Future<bool> retryMessage(String messageId, {required String currentUserId});
  Future<int> markConversationAsRead(String partnerId, {required String currentUserId});
  Future<void> reconcile({required String currentUserId});
  SyncService get syncService;

  // Phase 13 Real-Time Features additions
  RealtimeService get realtimeService;

  // Phase 14 Push Notifications additions
  NotificationService get notificationService;

  // Phase 15 Media Messaging additions
  MediaRelayService get mediaRelayService;
  MediaStorageService get mediaStorageService;
  MediaEncryptionService get mediaEncryptionService;
  Future<void> sendMediaMessage(ChatMessage message, List<int> mediaBytes);

  // Phase 16 Love Connection additions
  LoveConnectionService get loveConnectionService;

  // Phase 17 One-Time Love Code & Conversation Sharing additions
  ConversationSharingService get conversationSharingService;

  // Phase 18 Couple-Specific Features additions
  CoupleFeaturesService get coupleFeaturesService;

  // Active Relay Inbound Listener controls
  void startRelayListener(String currentUserId);
  void stopRelayListener();

  // Local database reference
  LocalDatabase get database;
}

/// Primary implementation coordinating local SQLite storage, E2EE, and chat transport
class LocalChatRepository implements ChatRepository {
  final LocalDatabase _database;
  final ChatService _chatService;
  final EncryptionService? _encryptionService;
  final SyncService _syncService;
  final RealtimeService _realtimeService;
  final NotificationService _notificationService;
  final MediaRelayService _mediaRelayService;
  final MediaStorageService _mediaStorageService;
  final MediaEncryptionService _mediaEncryptionService;
  final LoveConnectionService _loveConnectionService;
  final ConversationSharingService _conversationSharingService;
  final CoupleFeaturesService _coupleFeaturesService;
  String? _activeUserId;

  LocalChatRepository._({
    required LocalDatabase database,
    required ChatService chatService,
    required EncryptionService? encryptionService,
    required SyncService syncService,
    required RealtimeService realtimeService,
    required NotificationService notificationService,
    required MediaRelayService mediaRelayService,
    required MediaStorageService mediaStorageService,
    required MediaEncryptionService mediaEncryptionService,
    required LoveConnectionService loveConnectionService,
    required ConversationSharingService conversationSharingService,
    required CoupleFeaturesService coupleFeaturesService,
  })  : _database = database,
        _chatService = chatService,
        _encryptionService = encryptionService,
        _syncService = syncService,
        _realtimeService = realtimeService,
        _notificationService = notificationService,
        _mediaRelayService = mediaRelayService,
        _mediaStorageService = mediaStorageService,
        _mediaEncryptionService = mediaEncryptionService,
        _loveConnectionService = loveConnectionService,
        _conversationSharingService = conversationSharingService,
        _coupleFeaturesService = coupleFeaturesService;

  /// Builds the repository so that every collaborator shares the SAME instances.
  /// In particular the sync service must receive the love-connection, sharing and
  /// couple-features services this repository exposes; otherwise inbound control
  /// envelopes are acknowledged and silently dropped.
  ///
  /// In production, E2EE is always enabled (defaulting to the shared identity-key
  /// service used by authentication) so payloads never leave the device in plaintext.
  factory LocalChatRepository({
    LocalDatabase? database,
    ChatService? chatService,
    EncryptionService? encryptionService,
    SyncService? syncService,
    RealtimeService? realtimeService,
    NotificationService? notificationService,
    MediaRelayService? mediaRelayService,
    MediaStorageService? mediaStorageService,
    MediaEncryptionService? mediaEncryptionService,
    LoveConnectionService? loveConnectionService,
    ConversationSharingService? conversationSharingService,
    CoupleFeaturesService? coupleFeaturesService,
    ConversationRepository? conversationRepository,
  }) {
    final db = database ?? LocalDatabase();
    final chat = chatService ?? ChatService();
    final enc = encryptionService ??
        (AppEnvironment.isProduction ? StandardE2EEEncryptionService.instance : null);
    final notifications = notificationService ?? DefaultNotificationService();
    final mediaRelay = mediaRelayService ?? DefaultMediaRelayService();
    final mediaStorage = mediaStorageService ?? DefaultMediaStorageService();
    final mediaEnc = mediaEncryptionService ?? StandardMediaEncryptionService();
    final loveConn = loveConnectionService ??
        DefaultLoveConnectionService(
          database: db,
          relayService: chat.relayService,
          conversationRepository:
              conversationRepository ?? LocalConversationRepository(database: database),
        );
    final sharing = conversationSharingService ??
        DefaultConversationSharingService(
          relayService: chat.relayService,
          encryptionService: enc,
          localDatabase: db,
          loveConnectionService: loveConn,
        );
    final couple = coupleFeaturesService ??
        DefaultCoupleFeaturesService(
          localDatabase: db,
          relayService: chat.relayService,
          encryptionService: enc,
        );
    final sync = syncService ??
        DefaultSyncService(
          database: db,
          chatService: chat,
          encryptionService: enc,
          notificationService: notifications,
          mediaRelayService: mediaRelay,
          mediaStorageService: mediaStorage,
          mediaEncryptionService: mediaEnc,
          loveConnectionService: loveConn,
          conversationSharingService: sharing,
          coupleFeaturesService: couple,
        );
    final realtime = realtimeService ?? DefaultRealtimeService(chatService: chat);

    return LocalChatRepository._(
      database: db,
      chatService: chat,
      encryptionService: enc,
      syncService: sync,
      realtimeService: realtime,
      notificationService: notifications,
      mediaRelayService: mediaRelay,
      mediaStorageService: mediaStorage,
      mediaEncryptionService: mediaEnc,
      loveConnectionService: loveConn,
      conversationSharingService: sharing,
      coupleFeaturesService: couple,
    );
  }

  @override
  CoupleFeaturesService get coupleFeaturesService => _coupleFeaturesService;

  @override
  ConversationSharingService get conversationSharingService => _conversationSharingService;

  @override
  LoveConnectionService get loveConnectionService => _loveConnectionService;

  @override
  SyncService get syncService => _syncService;

  @override
  RealtimeService get realtimeService => _realtimeService;

  @override
  NotificationService get notificationService => _notificationService;

  @override
  MediaRelayService get mediaRelayService => _mediaRelayService;

  @override
  MediaStorageService get mediaStorageService => _mediaStorageService;

  @override
  MediaEncryptionService get mediaEncryptionService => _mediaEncryptionService;

  @override
  void startRelayListener(String currentUserId) {
    if (currentUserId.isNotEmpty && currentUserId != AppConstants.currentUserId) {
      _activeUserId = currentUserId;
      _database.activeUsername = currentUserId;
    }
    _syncService.startRelayListener(currentUserId: currentUserId);
  }

  @override
  void stopRelayListener() {
    _syncService.stopRelayListener();
  }

  /// Exposed local database reference for account and session coordination
  @override
  LocalDatabase get database => _database;

  String _resolveCurrentUserId(String? candidate) {
    if (candidate != null &&
        candidate.isNotEmpty &&
        candidate != AppConstants.currentUserId) {
      return candidate;
    }
    if (_activeUserId != null &&
        _activeUserId!.isNotEmpty &&
        _activeUserId != AppConstants.currentUserId) {
      return _activeUserId!;
    }
    if (_database.activeUsername != null &&
        _database.activeUsername!.isNotEmpty &&
        _database.activeUsername != AppConstants.currentUserId) {
      return _database.activeUsername!;
    }
    return candidate ?? _activeUserId ?? _database.activeUsername ?? AppConstants.currentUserId;
  }

  /// Resolves the X25519 public identity key for a target recipient.
  /// Priority:
  /// 1. Global Firebase User Directory lookup (authoritative owner-written key)
  /// 2. Local user account (for offline / multi-account test fallback)
  /// 3. Active Love Connection partner public key
  Future<String?> resolveRecipientPublicKey(String recipientUsername) async {
    // 1. Global directory: authoritative because only the account owner can
    //    write it (enforced by RTDB rules). Checking this first prevents stale
    //    keys left in local SQLite if the partner logged in on a new device.
    try {
      final profile = await DefaultUserDirectoryService().lookupProfile(recipientUsername);
      if (profile != null && profile.publicIdentityKey.isNotEmpty) {
        return profile.publicIdentityKey;
      }
    } catch (_) {}

    // 2. Local accounts registered on this device (offline / hermetic test fallback)
    final localAccount = await _database.getAccountByUsername(recipientUsername);
    if (localAccount?.publicIdentityKey != null &&
        localAccount!.publicIdentityKey!.isNotEmpty) {
      return localAccount.publicIdentityKey;
    }

    // 3. Fallback: key captured during the Love Connection handshake
    try {
      final loveConn = await _loveConnectionService.getLoveConnection();
      if (loveConn != null &&
          loveConn.partnerPublicKey != null &&
          loveConn.partnerPublicKey!.isNotEmpty &&
          HashUtils.normalizeUsername(loveConn.partnerUsername) ==
              HashUtils.normalizeUsername(recipientUsername)) {
        return loveConn.partnerPublicKey;
      }
    } catch (_) {}

    return null;
  }


  @override
  Future<List<ChatMessage>> getMessages(String partnerId, {String? currentUserId}) {
    final uid = _resolveCurrentUserId(currentUserId);
    return _database.getMessagesForPartner(partnerId, currentUserId: uid);
  }

  @override
  Future<List<ChatMessage>> getMessagesPaginated(
    String partnerId, {
    String? currentUserId,
    required int offset,
    required int limit,
  }) {
    final uid = _resolveCurrentUserId(currentUserId);
    return _database.getMessagesForPartnerPaginated(
      partnerId,
      currentUserId: uid,
      offset: offset,
      limit: limit,
    );
  }

  @override
  Stream<List<ChatMessage>> watchMessages(String partnerId, {String? currentUserId}) {
    final uid = _resolveCurrentUserId(currentUserId);
    return _database.watchMessagesForPartner(partnerId, currentUserId: uid);
  }

  @override
  Future<void> sendMessage(ChatMessage message) async {
    final normSender = HashUtils.normalizeUsername(message.senderId);
    final normRecipient = HashUtils.normalizeUsername(message.recipientId);
    final normalized = message.copyWith(
      senderId: normSender,
      recipientId: normRecipient,
    );

    _activeUserId = normSender;
    _database.activeUsername = normSender;

    // 1. Immediately persist locally in cleartext with initial 'sending' state
    final initial = normalized.copyWithStatus(MessageStatus.sending);
    await _database.saveMessage(initial);
    debugPrint('DB INSERT: messageId=${initial.id}, status=${initial.status.name}, sender=$normSender, recipient=$normRecipient');

    // 2. Encrypt plaintext for transport via Phase 10 E2EE
    ChatMessage outboundMessage = initial;
    final enc = _encryptionService;
    if (enc != null) {
      final recipientKey = await resolveRecipientPublicKey(initial.recipientId);
      if (recipientKey == null || recipientKey.isEmpty) {
        await _database.updateMessageStatus(message.id, MessageStatus.failed);
        debugPrint('ENCRYPT: Failed to resolve recipient public key for ${initial.recipientId}');
        throw SecurityException(
          'Cannot send message: Recipient public identity key is missing for ${initial.recipientId}. Complete key exchange or check user directory before transmitting.',
        );
      }
      debugPrint('ENCRYPT: Resolved recipientKey=$recipientKey for ${initial.recipientId}');
      final String payload;
      if (initial.mediaAttachment != null) {
        payload = jsonEncode({
          'text': initial.text,
          'mediaAttachment': initial.mediaAttachment!.toJson(),
        });
      } else {
        payload = initial.text;
      }
      final ciphertext = await enc.encryptPayload(
        payload,
        recipientKey,
      );
      outboundMessage = initial.copyWith(text: ciphertext);
    }

    // 3. Dispatch to temporary relay (Phase 11 Ephemeral Queue)
    final targetPath = '/relays/$normRecipient/${outboundMessage.id}';
    try {
      if (!_syncService.isOnline) {
        debugPrint('SEND: path=$targetPath, offline queueing, marked failed for retry');
        await _database.updateMessageStatus(message.id, MessageStatus.failed);
        return;
      }
      debugPrint('SEND: Attempting push to $targetPath');
      await _chatService.sendMessage(outboundMessage);
      debugPrint('SEND: path=$targetPath, success, messageId=${outboundMessage.id}');
      // 4. Update local state to sent
      await _database.updateMessageStatusIfProgressing(message.id, MessageStatus.sent);
    } catch (e) {
      debugPrint('SEND: path=$targetPath, failure, error=$e');
      await _database.updateMessageStatus(message.id, MessageStatus.failed);
      rethrow;
    } finally {
      try {
        LocalConversationRepository.instance
            .refreshConversations(currentUserId: normSender);
      } catch (_) {}
    }
  }

  @override
  Future<void> sendMediaMessage(ChatMessage message, List<int> mediaBytes) async {
    final att = message.mediaAttachment;
    if (att == null) {
      return sendMessage(message);
    }

    // 1. Save plaintext media to local sandboxed storage
    final localPath = await _mediaStorageService.saveToSandbox(
      fileName: att.fileName,
      bytes: mediaBytes,
      type: att.type,
    );

    // 2. Encrypt the blob client-side before it leaves the device. A fresh
    //    random AES-256-GCM key is used per attachment; the key, nonce and MAC
    //    travel inside the attachment descriptor, which is itself carried in the
    //    E2EE message payload, so the cloud only ever stores ciphertext.
    List<int> uploadBytes = mediaBytes;
    String? mediaKey;
    String? mediaNonce;
    String? mediaMac;
    if (_encryptionService != null) {
      final key = CryptoKeyUtils.generateNonce(32);
      final box = await CryptoKeyUtils.encryptAesGcmBytes(
        bytes: mediaBytes,
        secretKey: SecretKey(key),
      );
      uploadBytes = box.cipherText;
      mediaKey = '$kInlineMediaKeyPrefix${base64Encode(key)}';
      mediaNonce = base64Encode(box.nonce);
      mediaMac = base64Encode(box.mac.bytes);
    }

    // 3. Upload media blob to ephemeral relay
    final blobId = 'blob_${message.id}_${DateTime.now().millisecondsSinceEpoch}';
    final remoteUrl = await _mediaRelayService.uploadEncryptedBlob(blobId, uploadBytes);

    // 4. Update attachment descriptor with localPath, remoteUrl and key material
    final resolvedAttachment = att.copyWith(
      localPath: localPath,
      remoteUrl: remoteUrl,
      encryptedMediaKey: mediaKey,
      nonce: mediaNonce,
      mac: mediaMac,
    );

    final resolvedMessage = message.copyWith(
      mediaAttachment: resolvedAttachment,
      type: att.type,
    );

    // 4. Dispatch through regular E2EE sendMessage flow
    await sendMessage(resolvedMessage);
  }

  @override
  Future<ChatMessage> processIncomingMessage(ChatMessage rawMessage) async {
    ChatMessage decryptedMessage = rawMessage;
    final enc = _encryptionService;
    if (enc != null) {
      try {
        final senderAccount =
            await _database.getAccountByUsername(rawMessage.senderId);
        String senderKey = senderAccount?.publicIdentityKey ?? '';

        // If local database has not stored sender key yet, check LoveConnection or Directory
        if (senderKey.isEmpty) {
          senderKey = (await resolveRecipientPublicKey(rawMessage.senderId)) ?? '';
        }

        // Never trust the key embedded in the payload (sender-chosen).
        if (senderKey.isEmpty) {
          throw SecurityException(
            'No verified public key for ${rawMessage.senderId}',
            code: 'MISSING_SENDER_KEY',
          );
        }

        final cleartext = await enc.decryptPayload(
          rawMessage.text,
          senderKey,
        );
        try {
          final decoded = jsonDecode(cleartext);
          if (decoded is Map<String, dynamic> && decoded.containsKey('mediaAttachment')) {
            final mediaMap = decoded['mediaAttachment'] as Map<String, dynamic>;
            final att = MediaAttachment.fromJson(mediaMap);
            final text = decoded['text'] as String? ?? '';
            decryptedMessage = rawMessage.copyWith(
              text: text,
              type: att.type,
              mediaAttachment: att,
            );
          } else {
            decryptedMessage = rawMessage.copyWith(text: cleartext);
          }
        } catch (_) {
          decryptedMessage = rawMessage.copyWith(text: cleartext);
        }
      } catch (e) {
        // Never persist the raw ciphertext as if it were the message text:
        // it would show garbage in the chat and leak the envelope into the
        // conversation history. Let the caller retry or quarantine instead.
        throw SecurityException(
          'Could not decrypt message ${rawMessage.id}: $e',
          code: 'DECRYPT_FAILED',
        );
      }
    }

    await _database.saveMessage(decryptedMessage);
    return decryptedMessage;
  }

  @override
  Future<List<ChatMessage>> syncPendingRelayMessages(
      String currentUserId) async {
    return _syncService.processInboundEnvelopes(currentUserId: currentUserId);
  }

  @override
  Stream<ChatMessage> listenToIncomingRelayMessages(
      String currentUserId) async* {
    // Delegate to the sync pipeline instead of running a second, competing
    // one: the old inline loop raced the sync listener on the same envelopes
    // and ACKed love/share/reaction signals without ever handling them.
    await for (final envelopes
        in _chatService.watchPendingRelayEnvelopes(currentUserId)) {
      if (envelopes.isEmpty) continue;
      final processed =
          await _syncService.processInboundEnvelopes(currentUserId: currentUserId);
      for (final message in processed) {
        yield message;
      }
    }
  }

  @override
  Future<bool> retryMessage(String messageId, {required String currentUserId}) {
    return _syncService.retryMessage(messageId, currentUserId: currentUserId);
  }

  @override
  Future<int> markConversationAsRead(String partnerId, {required String currentUserId}) {
    return _syncService.markConversationAsRead(partnerId, currentUserId: currentUserId);
  }

  @override
  Future<void> reconcile({required String currentUserId}) {
    return _syncService.reconcile(currentUserId: currentUserId);
  }

  @override
  Future<bool> updateMessageStatus(String messageId, MessageStatus status) {
    return _database.updateMessageStatus(messageId, status);
  }

  @override
  Future<bool> deleteMessage(String messageId) async {
    final localDeleted = await _database.deleteMessage(messageId);
    await _chatService.deleteMessage(messageId: messageId);
    return localDeleted;
  }

  @override
  Future<List<ChatMessage>> searchMessages(String partnerId, String query, {String? currentUserId}) {
    final uid = _resolveCurrentUserId(currentUserId);
    return _database.searchMessages(partnerId: partnerId, query: query, currentUserId: uid);
  }

  @override
  Future<void> clearConversation(String partnerId, {String? currentUserId}) {
    final uid = _resolveCurrentUserId(currentUserId);
    return _database.clearMessagesForPartner(partnerId, currentUserId: uid);
  }

  @override
  Future<int> getMessageCount(String partnerId, {String? currentUserId}) {
    final uid = _resolveCurrentUserId(currentUserId);
    return _database.getMessageCountForPartner(partnerId, currentUserId: uid);
  }

  @override
  Future<void> seedInitialMessages(List<ChatMessage> initialMessages) {
    return _database.saveMessages(initialMessages);
  }
}

