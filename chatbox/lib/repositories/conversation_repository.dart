import 'dart:async';
import 'package:chatbox/core/constants/app_constants.dart';
import 'package:chatbox/database/local_database.dart';
import 'package:chatbox/models/conversation.dart';
import 'package:chatbox/models/user.dart';

/// Abstract contract for managing conversations in the Inbox
abstract class ConversationRepository {
  Future<List<Conversation>> getConversations({String? currentUserId});
  Future<Conversation?> getLoveConnectionConversation({String? currentUserId});
  Stream<List<Conversation>> watchConversations({String? currentUserId});
  Future<void> markAsRead(String conversationId, {String? currentUserId});
  Future<Conversation> startOrGetConversation({
    required User partner,
    bool isLoveConnection = false,
    String? currentUserId,
  });
  Future<void> demoteLoveConnection({
    String? partnerUsername,
    String? currentUserId,
  });
  Future<void> deleteConversation(
    String conversationId, {
    String? partnerUsername,
    String? currentUserId,
  });
  Future<void> refreshConversations({String? currentUserId});
}

/// Local-first implementation backed by local storage and in-memory synchronization
class LocalConversationRepository implements ConversationRepository {
  static final LocalConversationRepository _instance =
      LocalConversationRepository._internal();

  static LocalConversationRepository get instance => _instance;

  factory LocalConversationRepository({LocalDatabase? database}) {
    if (database != null) {
      _instance._database = database;
    }
    return _instance;
  }

  LocalConversationRepository._internal();

  LocalDatabase? _database;
  LocalDatabase get database => _database ?? LocalDatabase();

  final Map<String, List<Conversation>> _cachedConversationsByUser = {};
  final Map<String, StreamController<List<Conversation>>> _userStreamControllers = {};

  void resetForTesting() {
    _cachedConversationsByUser.clear();
  }

  String _userCacheKey(String? currentUserId) {
    final raw = (currentUserId ?? '').trim();
    if (raw.isEmpty || raw == AppConstants.currentUserId) {
      return AppConstants.currentUserId;
    }
    final clean = raw.replaceFirst(RegExp(r'^@+'), '').toLowerCase();
    return clean.isEmpty ? AppConstants.currentUserId : '@$clean';
  }

  String _cleanUsername(String raw) =>
      raw.trim().replaceFirst(RegExp(r'^@+'), '').toLowerCase();

  StreamController<List<Conversation>> _controllerFor(String userKey) {
    return _userStreamControllers.putIfAbsent(
      userKey,
      () => StreamController<List<Conversation>>.broadcast(),
    );
  }

  void _emitUserConversations(String userKey) {
    final list = _cachedConversationsByUser[userKey] ?? const [];
    _controllerFor(userKey).add(List.unmodifiable(list));
  }

  /// Every user's inbox starts empty and is built only from real data: the
  /// messages stored on this device, conversations the user explicitly
  /// started, and an active Love Connection. There is no demo content.
  List<Conversation> _ensureUserList(String userKey) {
    return _cachedConversationsByUser.putIfAbsent(userKey, () => <Conversation>[]);
  }

  @override
  Future<List<Conversation>> getConversations({String? currentUserId}) async {
    final effectiveUserId = (currentUserId == null || currentUserId.trim().isEmpty)
        ? AppConstants.currentUserId
        : currentUserId.trim();
    final userKey = _userCacheKey(effectiveUserId);
    final userList = _ensureUserList(userKey);
    final cleanSelf = _cleanUsername(userKey);

    try {
      // 1. Sync active Love Connection for this specific user only
      String? activeLovePartnerClean;
      String? activeLoveConnId;
      if (userKey != AppConstants.currentUserId) {
        final loveConn = await database.getLoveConnection(userId: effectiveUserId);
        if (loveConn != null && loveConn.isConnected) {
          activeLovePartnerClean = _cleanUsername(loveConn.partnerUsername);
          activeLoveConnId = loveConn.id;
        }

        // Demote any stale Love Connection flags if no longer connected
        for (int i = 0; i < userList.length; i++) {
          final convPartnerClean = _cleanUsername(userList[i].partner.username);
          final shouldBeLove =
              activeLovePartnerClean != null && convPartnerClean == activeLovePartnerClean;
          if (userList[i].isLoveConnection != shouldBeLove) {
            userList[i] = userList[i].copyWith(isLoveConnection: shouldBeLove);
          }
        }

        // Ensure connected Love Partner appears in the user's inbox (unless deleted with no newer messages)
        if (activeLovePartnerClean != null &&
            activeLovePartnerClean.isNotEmpty &&
            activeLovePartnerClean != cleanSelf) {
          final formattedLoveUsername = '@$activeLovePartnerClean';
          final loveLatestMsg = await database.getLatestMessageForPartner(
            formattedLoveUsername,
            currentUserId: effectiveUserId,
          );
          final deletedAt = await database.getDeletedConversationTimestamp(
            formattedLoveUsername,
            currentUserId: effectiveUserId,
          );
          final isHiddenByDelete = deletedAt != null &&
              (loveLatestMsg == null || !loveLatestMsg.timestamp.isAfter(deletedAt));

          if (!isHiddenByDelete) {
            if (deletedAt != null &&
                loveLatestMsg != null &&
                loveLatestMsg.timestamp.isAfter(deletedAt)) {
              await database.clearConversationDeleted(
                formattedLoveUsername,
                currentUserId: effectiveUserId,
              );
            }
            final loveUnread = await database.getUnreadCountForPartner(
              formattedLoveUsername,
              currentUserId: effectiveUserId,
            );
            final existingLoveIdx = userList.indexWhere(
              (c) => _cleanUsername(c.partner.username) == activeLovePartnerClean,
            );
            if (existingLoveIdx != -1) {
              userList[existingLoveIdx] = userList[existingLoveIdx].copyWith(
                isLoveConnection: true,
                lastMessage: loveLatestMsg,
                lastMessageAt: loveLatestMsg?.timestamp,
                unreadCount: loveUnread,
              );
            } else {
              final displayName = activeLovePartnerClean.length > 1
                  ? activeLovePartnerClean[0].toUpperCase() +
                      activeLovePartnerClean.substring(1)
                  : activeLovePartnerClean.toUpperCase();
              userList.insert(
                0,
                Conversation(
                  id: Conversation.idFor(cleanSelf, activeLovePartnerClean),
                  partner: User(
                    id: 'user_$activeLovePartnerClean',
                    username: formattedLoveUsername,
                    displayName: displayName,
                    loveConnectionId: activeLoveConnId,
                    isCurrentUser: false,
                  ),
                  lastMessage: loveLatestMsg,
                  lastMessageAt: loveLatestMsg?.timestamp,
                  unreadCount: loveUnread,
                  isLoveConnection: true,
                ),
              );
            }
          }
        }
      }

      // 2. Dynamically discover all chat partners who have exchanged messages with this user in SQLite
      final partners = await database.getDistinctChatPartners(
        currentUserId: effectiveUserId,
      );
      for (final partnerUsername in partners) {
        final cleanPartner = _cleanUsername(partnerUsername);
        if (cleanPartner.isEmpty ||
            (userKey != AppConstants.currentUserId && cleanPartner == cleanSelf)) {
          continue;
        }

        final latestMsg = await database.getLatestMessageForPartner(
          partnerUsername,
          currentUserId: effectiveUserId,
        );
        final deletedAt = await database.getDeletedConversationTimestamp(
          partnerUsername,
          currentUserId: effectiveUserId,
        );
        if (deletedAt != null) {
          if (latestMsg == null || !latestMsg.timestamp.isAfter(deletedAt)) {
            continue;
          }
          await database.clearConversationDeleted(
            partnerUsername,
            currentUserId: effectiveUserId,
          );
        }

        final existingIdx = userList.indexWhere(
          (c) => _cleanUsername(c.partner.username) == cleanPartner,
        );
        final unreadCount = await database.getUnreadCountForPartner(
          partnerUsername,
          currentUserId: effectiveUserId,
        );

        if (existingIdx != -1) {
          if (latestMsg != null) {
            userList[existingIdx] = userList[existingIdx].copyWith(
              lastMessage: latestMsg,
              lastMessageAt: latestMsg.timestamp,
              unreadCount: unreadCount,
            );
          }
        } else {
          final displayName = cleanPartner.length > 1
              ? cleanPartner[0].toUpperCase() + cleanPartner.substring(1)
              : cleanPartner.toUpperCase();
          final formattedUsername = '@$cleanPartner';
          final newConv = Conversation(
            id: Conversation.idFor(cleanSelf, cleanPartner),
            partner: User(
              id: 'user_$cleanPartner',
              username: formattedUsername,
              displayName: displayName,
              loveConnectionId:
                  cleanPartner == activeLovePartnerClean ? activeLoveConnId : null,
              isCurrentUser: false,
            ),
            lastMessage: latestMsg,
            lastMessageAt: latestMsg?.timestamp,
            unreadCount: unreadCount,
            isLoveConnection: cleanPartner == activeLovePartnerClean,
          );
          userList.add(newConv);
        }
      }
    } catch (_) {}

    // Sort: Love Connection first, then most recent activity
    userList.sort((a, b) {
      if (a.isLoveConnection != b.isLoveConnection) {
        return a.isLoveConnection ? -1 : 1;
      }
      final aTime = a.lastMessage?.timestamp ?? a.lastMessageAt;
      final bTime = b.lastMessage?.timestamp ?? b.lastMessageAt;
      if (aTime != null && bTime != null) {
        return bTime.compareTo(aTime);
      }
      if (aTime != null) return -1;
      if (bTime != null) return 1;
      return 0;
    });

    return List.unmodifiable(userList);
  }

  @override
  Future<void> refreshConversations({String? currentUserId}) async {
    final userKey = _userCacheKey(currentUserId);
    final list = await getConversations(currentUserId: currentUserId);
    _controllerFor(userKey).add(list);
  }

  @override
  Future<Conversation?> getLoveConnectionConversation({
    String? currentUserId,
  }) async {
    final list = await getConversations(currentUserId: currentUserId);
    try {
      return list.firstWhere((c) => c.isLoveConnection);
    } catch (_) {
      return null;
    }
  }

  @override
  Stream<List<Conversation>> watchConversations({String? currentUserId}) async* {
    final userKey = _userCacheKey(currentUserId);
    final list = await getConversations(currentUserId: currentUserId);
    yield list;
    yield* _controllerFor(userKey).stream;
  }

  @override
  Future<void> markAsRead(String conversationId, {String? currentUserId}) async {
    if (currentUserId != null && currentUserId.trim().isNotEmpty) {
      final userKey = _userCacheKey(currentUserId);
      final userList = _ensureUserList(userKey);
      final index = userList.indexWhere(
        (c) => c.id == conversationId || c.partner.id == conversationId,
      );
      if (index != -1) {
        userList[index] = userList[index].copyWith(unreadCount: 0);
        _emitUserConversations(userKey);
      }
      return;
    }

    if (_cachedConversationsByUser.isEmpty) {
      _ensureUserList(AppConstants.currentUserId);
    }
    for (final entry in _cachedConversationsByUser.entries) {
      final index = entry.value.indexWhere(
        (c) => c.id == conversationId || c.partner.id == conversationId,
      );
      if (index != -1) {
        entry.value[index] = entry.value[index].copyWith(unreadCount: 0);
        _emitUserConversations(entry.key);
      }
    }
  }

  @override
  Future<void> demoteLoveConnection({
    String? partnerUsername,
    String? currentUserId,
  }) async {
    final targets = (currentUserId != null && currentUserId.trim().isNotEmpty)
        ? [_userCacheKey(currentUserId)]
        : (_cachedConversationsByUser.isEmpty
            ? [AppConstants.currentUserId]
            : _cachedConversationsByUser.keys.toList());

    for (final userKey in targets) {
      final userList = _ensureUserList(userKey);
      bool changed = false;
      for (int i = 0; i < userList.length; i++) {
        if (userList[i].isLoveConnection) {
          if (partnerUsername == null ||
              _cleanUsername(userList[i].partner.username) ==
                  _cleanUsername(partnerUsername)) {
            userList[i] = userList[i].copyWith(isLoveConnection: false);
            changed = true;
          }
        }
      }
      if (changed) {
        _emitUserConversations(userKey);
      }
    }
  }

  @override
  Future<Conversation> startOrGetConversation({
    required User partner,
    bool isLoveConnection = false,
    String? currentUserId,
  }) async {
    final effectiveUserId = (currentUserId == null || currentUserId.trim().isEmpty)
        ? AppConstants.currentUserId
        : currentUserId.trim();
    final userKey = _userCacheKey(effectiveUserId);
    final userList = _ensureUserList(userKey);
    final cleanPartner = _cleanUsername(partner.username);

    if (cleanPartner.isEmpty) {
      throw ArgumentError('A conversation needs a partner username');
    }
    if (userKey != AppConstants.currentUserId && cleanPartner == _cleanUsername(userKey)) {
      throw ArgumentError('You cannot start a conversation with yourself');
    }

    try {
      await database.clearConversationDeleted(
        partner.username,
        currentUserId: effectiveUserId,
      );
      if (userKey != AppConstants.currentUserId) {
        await database.markConversationStarted(
          partner.username,
          currentUserId: effectiveUserId,
        );
      }
    } catch (_) {}

    final existingIndex = userList.indexWhere(
      (c) => _cleanUsername(c.partner.username) == cleanPartner,
    );

    if (existingIndex != -1) {
      if (isLoveConnection && !userList[existingIndex].isLoveConnection) {
        final updated = userList[existingIndex].copyWith(
          isLoveConnection: true,
          partner: partner,
        );
        userList.removeAt(existingIndex);
        userList.insert(0, updated);
        _emitUserConversations(userKey);
        return updated;
      }
      return userList[existingIndex];
    }

    final newConversation = Conversation(
      id: Conversation.idFor(_cleanUsername(userKey), cleanPartner),
      partner: partner,
      isLoveConnection: isLoveConnection,
      lastMessage: null,
      lastMessageAt: null,
      unreadCount: 0,
    );

    if (isLoveConnection) {
      userList.insert(0, newConversation);
    } else {
      final insertIdx = userList.isNotEmpty && userList.first.isLoveConnection ? 1 : 0;
      userList.insert(insertIdx, newConversation);
    }
    _emitUserConversations(userKey);
    return newConversation;
  }

  @override
  Future<void> deleteConversation(
    String conversationId, {
    String? partnerUsername,
    String? currentUserId,
  }) async {
    final effectiveUserId = (currentUserId == null || currentUserId.trim().isEmpty)
        ? AppConstants.currentUserId
        : currentUserId.trim();
    final userKey = _userCacheKey(effectiveUserId);
    final userList = _ensureUserList(userKey);

    final matchIndex = userList.indexWhere(
      (c) =>
          c.id == conversationId ||
          (partnerUsername != null &&
              _cleanUsername(c.partner.username) == _cleanUsername(partnerUsername)),
    );

    String? resolvedPartner = partnerUsername;
    if (matchIndex != -1) {
      resolvedPartner ??= userList[matchIndex].partner.username;
      userList.removeAt(matchIndex);
    }

    if (resolvedPartner != null && resolvedPartner.trim().isNotEmpty) {
      try {
        await database.clearMessagesForPartner(
          resolvedPartner,
          currentUserId: effectiveUserId,
        );
        await database.markConversationDeleted(
          resolvedPartner,
          currentUserId: effectiveUserId,
        );
      } catch (_) {}
    }

    _emitUserConversations(userKey);
  }
}
