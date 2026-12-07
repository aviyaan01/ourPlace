import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:chatbox/database/app_database.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/models/love_connection.dart';
import 'package:chatbox/models/love_note.dart';
import 'package:chatbox/models/media_attachment.dart';
import 'package:chatbox/models/message.dart';
import 'package:chatbox/models/security_log.dart';
import 'package:chatbox/models/user_account.dart';

/// Local database service for persisting chat messages, anonymous accounts, and security logs using Drift / SQLite
class LocalDatabase {
  /// Singleton instance
  static final LocalDatabase _instance = LocalDatabase._internal();

  factory LocalDatabase({AppDatabase? database}) {
    if (database != null) {
      if (_instance._db != database) {
        _instance._auxTablesDb = null;
        _instance.activeUsername = null;
      }
      _instance._db = database;
    }
    return _instance;
  }

  LocalDatabase._internal();

  AppDatabase? _db;

  /// Cache of active logged-in user to resolve queries when callers omit currentUserId
  String? activeUsername;

  /// Internal getter for the Drift database instance
  AppDatabase get db {
    if (_db == null) {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        _db = AppDatabase(NativeDatabase.memory());
      } else {
        _db = AppDatabase();
      }
    }
    return _db!;
  }

  /// Initialize the database
  Future<void> initialize() async {
    // Accessing db ensures initialization
    final _ = db;
  }

  // ==================== MESSAGE CONVERSIONS & CRUD ====================

  /// Convert a Drift database Message row to domain ChatMessage
  ChatMessage _rowToMessage(Message row) {
    return ChatMessage(
      id: row.id,
      senderId: row.senderId,
      recipientId: row.recipientId,
      text: row.messageText,
      timestamp: row.timestamp,
      type: MessageType.values.firstWhere(
        (e) => e.name == row.type,
        orElse: () => MessageType.text,
      ),
      status: MessageStatus.values.firstWhere(
        (e) => e.name == row.status,
        orElse: () => MessageStatus.sent,
      ),
      mediaAttachment: row.mediaData != null && row.mediaData!.isNotEmpty
          ? MediaAttachment.fromJsonString(row.mediaData!)
          : null,
      reactions: row.reactions != null && row.reactions!.isNotEmpty
          ? (jsonDecode(row.reactions!) as Map).map(
              (k, v) => MapEntry(k.toString(), v.toString()),
            )
          : null,
    );
  }

  /// Convert domain ChatMessage to Drift MessagesCompanion for insert/update
  MessagesCompanion _messageToCompanion(ChatMessage message) {
    return MessagesCompanion(
      id: Value(message.id),
      senderId: Value(message.senderId),
      recipientId: Value(message.recipientId),
      messageText: Value(message.text),
      timestamp: Value(message.timestamp),
      type: Value(message.type.name),
      status: Value(message.status.name),
      mediaData: Value(message.mediaAttachment?.toJsonString()),
      reactions: Value(message.reactions != null && message.reactions!.isNotEmpty
          ? jsonEncode(message.reactions!)
          : null),
    );
  }

  /// Save a single message to local database (insert or update on conflict)
  Future<void> saveMessage(ChatMessage message) async {
    await db.into(db.messages).insertOnConflictUpdate(
          _messageToCompanion(message),
        );
  }

  /// Batch save messages (e.g., initial seed or sync)
  Future<void> saveMessages(List<ChatMessage> messages) async {
    await db.batch((batch) {
      batch.insertAllOnConflictUpdate(
        db.messages,
        messages.map(_messageToCompanion).toList(),
      );
    });
  }

  /// Ensure auxiliary per-user conversation tracking tables exist
  AppDatabase? _auxTablesDb;

  Future<void> _ensureAuxTables() async {
    final currentDb = db;
    if (_auxTablesDb == currentDb) return;
    await currentDb.customStatement('''
      CREATE TABLE IF NOT EXISTS imported_conversations (
        owner_user_id TEXT NOT NULL,
        partner_username TEXT NOT NULL,
        PRIMARY KEY (owner_user_id, partner_username)
      )
    ''');
    await currentDb.customStatement('''
      CREATE TABLE IF NOT EXISTS deleted_conversations (
        owner_user_id TEXT NOT NULL,
        partner_username TEXT NOT NULL,
        deleted_at INTEGER NOT NULL,
        PRIMARY KEY (owner_user_id, partner_username)
      )
    ''');
    // Conversations the user opened from discovery before any message was
    // exchanged. Persisted so an empty chat the user started survives restarts.
    await currentDb.customStatement('''
      CREATE TABLE IF NOT EXISTS started_conversations (
        owner_user_id TEXT NOT NULL,
        partner_username TEXT NOT NULL,
        started_at INTEGER NOT NULL,
        PRIMARY KEY (owner_user_id, partner_username)
      )
    ''');
    _auxTablesDb = currentDb;
  }

  String _normalizeKey(String raw) {
    final clean = raw.trim().replaceFirst(RegExp(r'^@+'), '').toLowerCase();
    return clean;
  }

  Future<Set<String>> _resolveCurrentUserAliases(String currentUserId) async {
    final trimmed = currentUserId.trim();
    final isDefaultMode = trimmed.isEmpty || trimmed == 'current_user';
    final effectiveCurrent = isDefaultMode
        ? (activeUsername ?? 'current_user')
        : trimmed;

    final cleanCurrent = _normalizeKey(effectiveCurrent);
    final aliases = <String>{
      if (effectiveCurrent.isNotEmpty) effectiveCurrent.toLowerCase(),
      if (cleanCurrent.isNotEmpty) cleanCurrent,
      if (cleanCurrent.isNotEmpty) '@$cleanCurrent',
    };

    if (isDefaultMode || effectiveCurrent == 'current_user') {
      aliases.add('current_user');
      aliases.add('@current_user');
    }

    if (isDefaultMode && activeUsername != null && activeUsername!.isNotEmpty) {
      final activeClean = _normalizeKey(activeUsername!);
      aliases.add(activeUsername!.toLowerCase());
      if (activeClean.isNotEmpty) {
        aliases.add(activeClean);
        aliases.add('@$activeClean');
      }
    }

    try {
      final acc = await getAccountByUsername(effectiveCurrent) ??
          await getAccountById(effectiveCurrent);
      if (acc != null) {
        final accClean = _normalizeKey(acc.username);
        aliases.add(acc.accountId.toLowerCase());
        aliases.add(acc.username.toLowerCase());
        if (accClean.isNotEmpty) {
          aliases.add(accClean);
          aliases.add('@$accClean');
        }
      }
    } catch (_) {}

    return aliases;
  }

  Future<bool> _hasImportedConversation(
    String currentUserId,
    String partnerId,
  ) async {
    try {
      await _ensureAuxTables();
      final userAliases = await _resolveCurrentUserAliases(currentUserId);
      final partnerClean = _normalizeKey(partnerId);
      if (userAliases.isEmpty || partnerClean.isEmpty) return false;

      final rows = await db.customSelect(
        'SELECT owner_user_id FROM imported_conversations WHERE partner_username = ?',
        variables: [Variable.withString(partnerClean)],
      ).get();

      for (final row in rows) {
        final owner = row.read<String>('owner_user_id').toLowerCase();
        final ownerClean = _normalizeKey(owner);
        if (userAliases.contains(owner) || userAliases.contains(ownerClean)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// Mark a conversation as deleted for [currentUserId] at the current timestamp
  Future<void> markConversationDeleted(
    String partnerId, {
    required String currentUserId,
  }) async {
    await _ensureAuxTables();
    final ownerKey = _normalizeKey(currentUserId);
    final partnerKey = _normalizeKey(partnerId);
    if (ownerKey.isEmpty || partnerKey.isEmpty) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db.customStatement(
      'INSERT OR REPLACE INTO deleted_conversations (owner_user_id, partner_username, deleted_at) VALUES (?, ?, ?)',
      [ownerKey, partnerKey, nowMs],
    );
    await db.customStatement(
      'DELETE FROM started_conversations WHERE owner_user_id = ? AND partner_username = ?',
      [ownerKey, partnerKey],
    );
  }

  /// Record that [currentUserId] opened a conversation with [partnerId], so it
  /// stays in their inbox (empty) until the first message is exchanged.
  Future<void> markConversationStarted(
    String partnerId, {
    required String currentUserId,
  }) async {
    await _ensureAuxTables();
    final ownerKey = _normalizeKey(currentUserId);
    final partnerKey = _normalizeKey(partnerId);
    if (ownerKey.isEmpty || partnerKey.isEmpty || ownerKey == partnerKey) return;
    await db.customStatement(
      'INSERT OR IGNORE INTO started_conversations (owner_user_id, partner_username, started_at) VALUES (?, ?, ?)',
      [ownerKey, partnerKey, DateTime.now().millisecondsSinceEpoch],
    );
  }

  /// Clear any deleted marker for [currentUserId] and [partnerId] (e.g., when restarting chat)
  Future<void> clearConversationDeleted(
    String partnerId, {
    required String currentUserId,
  }) async {
    await _ensureAuxTables();
    final ownerKey = _normalizeKey(currentUserId);
    final partnerKey = _normalizeKey(partnerId);
    if (ownerKey.isEmpty || partnerKey.isEmpty) return;

    await db.customStatement(
      'DELETE FROM deleted_conversations WHERE owner_user_id = ? AND partner_username = ?',
      [ownerKey, partnerKey],
    );
  }

  /// Retrieve the deletion timestamp if [currentUserId] previously deleted the chat with [partnerId]
  Future<DateTime?> getDeletedConversationTimestamp(
    String partnerId, {
    required String currentUserId,
  }) async {
    await _ensureAuxTables();
    final userAliases = await _resolveCurrentUserAliases(currentUserId);
    final partnerKey = _normalizeKey(partnerId);
    if (userAliases.isEmpty || partnerKey.isEmpty) return null;

    final rows = await db.customSelect(
      'SELECT owner_user_id, deleted_at FROM deleted_conversations WHERE partner_username = ?',
      variables: [Variable.withString(partnerKey)],
    ).get();

    int? latestMs;
    for (final row in rows) {
      final owner = row.read<String>('owner_user_id').toLowerCase();
      final ownerClean = _normalizeKey(owner);
      if (userAliases.contains(owner) || userAliases.contains(ownerClean)) {
        final ms = row.read<int>('deleted_at');
        if (latestMs == null || ms > latestMs) {
          latestMs = ms;
        }
      }
    }
    return latestMs != null ? DateTime.fromMillisecondsSinceEpoch(latestMs) : null;
  }

  /// Ingest shared conversation messages from partner with deduplication (Phase 17)
  ///
  /// Uses [insertAllOnConflictUpdate] so that re-importing messages or partial overlaps
  /// will update existing message rows rather than creating duplicates or throwing errors.
  /// Returns the number of messages processed.
  Future<int> importSharedMessages(
    List<ChatMessage> messages, {
    String? ownerUserId,
    String? partnerUsername,
  }) async {
    if (messages.isEmpty) return 0;
    await db.batch((batch) {
      batch.insertAllOnConflictUpdate(
        db.messages,
        messages.map(_messageToCompanion).toList(),
      );
    });

    if (ownerUserId != null &&
        ownerUserId.trim().isNotEmpty &&
        partnerUsername != null &&
        partnerUsername.trim().isNotEmpty) {
      await _ensureAuxTables();
      final ownerKey = _normalizeKey(ownerUserId);
      final partnerKey = _normalizeKey(partnerUsername);
      if (ownerKey.isNotEmpty && partnerKey.isNotEmpty) {
        await db.customStatement(
          'INSERT OR IGNORE INTO imported_conversations (owner_user_id, partner_username) VALUES (?, ?)',
          [ownerKey, partnerKey],
        );
        await clearConversationDeleted(partnerUsername, currentUserId: ownerUserId);
      }
    }
    return messages.length;
  }


  /// Construct expression that matches messages belonging to this 1-on-1 thread
  /// between [partnerId] and the current user ([currentUserId] or [activeUsername]).
  Expression<bool> _conversationFilter(
    $MessagesTable tbl,
    String partnerId,
    String currentUserId,
  ) {
    final isDefaultMode =
        currentUserId.isEmpty || currentUserId == 'current_user';
    final effectiveCurrent = !isDefaultMode
        ? currentUserId
        : (activeUsername ?? currentUserId);

    final cleanPartner = partnerId.replaceAll('@', '');
    final lowerPartner = cleanPartner.toLowerCase();
    final atPartner = '@$cleanPartner';
    final atLowerPartner = '@$lowerPartner';

    final cleanCurrent = effectiveCurrent.replaceAll('@', '');
    final lowerCurrent = cleanCurrent.toLowerCase();
    final atCurrent = '@$cleanCurrent';
    final atLowerCurrent = '@$lowerCurrent';

    final partnerAliases = {
      partnerId,
      partnerId.toLowerCase(),
      cleanPartner,
      lowerPartner,
      atPartner,
      atLowerPartner,
    };
    final currentAliases = {
      effectiveCurrent,
      effectiveCurrent.toLowerCase(),
      cleanCurrent,
      lowerCurrent,
      atCurrent,
      atLowerCurrent,
      if (isDefaultMode || effectiveCurrent == 'current_user') 'current_user',
      if (isDefaultMode || effectiveCurrent == 'current_user') '@current_user',
      if (isDefaultMode && activeUsername != null) activeUsername!,
      if (isDefaultMode && activeUsername != null) activeUsername!.toLowerCase(),
      if (isDefaultMode &&
          activeUsername != null &&
          activeUsername!.startsWith('@'))
        activeUsername!.substring(1).toLowerCase(),
      if (isDefaultMode &&
          activeUsername != null &&
          !activeUsername!.startsWith('@'))
        '@${activeUsername!.toLowerCase()}',
    };

    Expression<bool>? partnerInvolved;
    for (final p in partnerAliases) {
      final exp = tbl.senderId.equals(p) | tbl.recipientId.equals(p);
      partnerInvolved = partnerInvolved == null ? exp : (partnerInvolved | exp);
    }

    Expression<bool>? currentInvolved;
    for (final c in currentAliases) {
      final exp = tbl.senderId.equals(c) | tbl.recipientId.equals(c);
      currentInvolved = currentInvolved == null ? exp : (currentInvolved | exp);
    }

    return (partnerInvolved ?? const Constant(true)) &
        (currentInvolved ?? const Constant(true));
  }

  /// Retrieve messages for a partner, newest first (matching reverse list).
  /// Paginated with default page size of 50.
  /// Accounts for direct 1-on-1 messages as well as imported shared conversations.
  Future<List<ChatMessage>> getMessagesForPartner(
    String partnerId, {
    required String currentUserId,
    int limit = 50,
    int offset = 0,
  }) async {
    final clean = partnerId.replaceAll('@', '');
    final lowerClean = clean.toLowerCase();
    final atPartner = '@$clean';
    final atLower = '@$lowerClean';
    final partnerAliases = {partnerId, partnerId.toLowerCase(), clean, lowerClean, atPartner, atLower};

    final query = db.select(db.messages)
      ..where((tbl) => _conversationFilter(tbl, partnerId, currentUserId))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)])
      ..limit(limit, offset: offset);

    var rows = await query.get();
    if (rows.isEmpty &&
        offset == 0 &&
        await _hasImportedConversation(currentUserId, partnerId)) {
      // Fallback for imported shared conversations authorized for currentUserId
      final fallbackQuery = db.select(db.messages)
        ..where((tbl) =>
            tbl.senderId.isIn(partnerAliases) |
            tbl.recipientId.isIn(partnerAliases))
        ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)])
        ..limit(limit, offset: offset);
      rows = await fallbackQuery.get();
    }
    return rows.map(_rowToMessage).toList();
  }

  /// Retrieve messages with pagination, accounting for direct and imported conversations
  Future<List<ChatMessage>> getMessagesForPartnerPaginated(
    String partnerId, {
    required String currentUserId,
    required int offset,
    required int limit,
  }) async {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';

    final query = db.select(db.messages)
      ..where((tbl) => _conversationFilter(tbl, partnerId, currentUserId))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)])
      ..limit(limit, offset: offset);

    var rows = await query.get();
    if (rows.isEmpty &&
        offset == 0 &&
        await _hasImportedConversation(currentUserId, partnerId)) {
      final fallbackQuery = db.select(db.messages)
        ..where((tbl) =>
            tbl.senderId.equals(partnerId) |
            tbl.recipientId.equals(partnerId) |
            tbl.senderId.equals(clean) |
            tbl.recipientId.equals(clean) |
            tbl.senderId.equals(atPartner) |
            tbl.recipientId.equals(atPartner))
        ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)])
        ..limit(limit, offset: offset);
      rows = await fallbackQuery.get();
    }
    return rows.map(_rowToMessage).toList();
  }

  /// Retrieve distinct usernames of all partners that have exchanged messages with [currentUserId]
  /// (or were explicitly imported for [currentUserId]).
  Future<List<String>> getDistinctChatPartners({
    required String currentUserId,
  }) async {
    final currentAliases = await _resolveCurrentUserAliases(currentUserId);
    final query = db.select(db.messages)
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)]);

    final rows = await query.get();
    final Map<String, String> partnersByClean = {};

    for (final row in rows) {
      final s = row.senderId.trim();
      final r = row.recipientId.trim();
      final sLower = s.toLowerCase();
      final rLower = r.toLowerCase();
      final sClean = _normalizeKey(s);
      final rClean = _normalizeKey(r);

      final sIsMe = currentAliases.contains(sLower) ||
          (sClean.isNotEmpty && currentAliases.contains(sClean));
      final rIsMe = currentAliases.contains(rLower) ||
          (rClean.isNotEmpty && currentAliases.contains(rClean));

      // Only inspect messages where the current user is an actual participant
      if (!sIsMe && !rIsMe) {
        continue;
      }

      if (!sIsMe && s.isNotEmpty && sClean.isNotEmpty) {
        partnersByClean.putIfAbsent(sClean, () => '@$sClean');
      }
      if (!rIsMe && r.isNotEmpty && rClean.isNotEmpty) {
        partnersByClean.putIfAbsent(rClean, () => '@$rClean');
      }
    }

    // Include conversations explicitly imported via shared bundles for this user
    try {
      await _ensureAuxTables();
      final importedRows = await db.customSelect(
        'SELECT owner_user_id, partner_username FROM imported_conversations',
      ).get();
      final startedRows = await db.customSelect(
        'SELECT owner_user_id, partner_username FROM started_conversations',
      ).get();
      for (final row in [...importedRows, ...startedRows]) {
        final owner = row.read<String>('owner_user_id').toLowerCase();
        final ownerClean = _normalizeKey(owner);
        if (currentAliases.contains(owner) || currentAliases.contains(ownerClean)) {
          final partnerClean = _normalizeKey(row.read<String>('partner_username'));
          if (partnerClean.isNotEmpty && !currentAliases.contains(partnerClean)) {
            partnersByClean.putIfAbsent(partnerClean, () => '@$partnerClean');
          }
        }
      }
    } catch (e) {
      debugPrint('LocalDatabase: imported/started conversation lookup failed: $e');
    }

    return partnersByClean.values.toList();
  }

  /// Retrieve the single latest message for a partner (direct or imported)
  Future<ChatMessage?> getLatestMessageForPartner(
    String partnerId, {
    required String currentUserId,
  }) async {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';

    final query = db.select(db.messages)
      ..where((tbl) => _conversationFilter(tbl, partnerId, currentUserId))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)])
      ..limit(1);

    final rows = await query.get();
    if (rows.isNotEmpty) {
      return _rowToMessage(rows.first);
    }

    // Fallback for imported shared conversations authorized for currentUserId
    if (await _hasImportedConversation(currentUserId, partnerId)) {
      final fallbackQuery = db.select(db.messages)
        ..where((tbl) =>
            tbl.senderId.equals(partnerId) |
            tbl.recipientId.equals(partnerId) |
            tbl.senderId.equals(clean) |
            tbl.recipientId.equals(clean) |
            tbl.senderId.equals(atPartner) |
            tbl.recipientId.equals(atPartner))
        ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)])
        ..limit(1);

      final fallbackRows = await fallbackQuery.get();
      if (fallbackRows.isNotEmpty) {
        return _rowToMessage(fallbackRows.first);
      }
    }
    return null;
  }

  /// Get the number of unread incoming messages from a partner
  Future<int> getUnreadCountForPartner(
    String partnerId, {
    required String currentUserId,
  }) async {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';
    final partnerAliases = {partnerId, clean, atPartner};

    final query = db.select(db.messages)
      ..where((tbl) {
        Expression<bool>? senderMatches;
        for (final p in partnerAliases) {
          final exp = tbl.senderId.equals(p);
          senderMatches = senderMatches == null ? exp : (senderMatches | exp);
        }
        return _conversationFilter(tbl, partnerId, currentUserId) &
            (senderMatches ?? const Constant(true)) &
            tbl.status.equals(MessageStatus.read.name).not();
      });

    final rows = await query.get();
    return rows.length;
  }

  /// Reactive stream of messages for a partner (direct or imported)
  Stream<List<ChatMessage>> watchMessagesForPartner(
    String partnerId, {
    required String currentUserId,
  }) {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';

    final query = db.select(db.messages)
      ..where((tbl) => _conversationFilter(tbl, partnerId, currentUserId))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)]);

    return query.watch().asyncMap((rows) async {
      if (rows.isNotEmpty) {
        return rows.map(_rowToMessage).toList();
      }
      if (await _hasImportedConversation(currentUserId, partnerId)) {
        final fallbackQuery = db.select(db.messages)
          ..where((tbl) =>
              tbl.senderId.equals(partnerId) |
              tbl.recipientId.equals(partnerId) |
              tbl.senderId.equals(clean) |
              tbl.recipientId.equals(clean) |
              tbl.senderId.equals(atPartner) |
              tbl.recipientId.equals(atPartner))
          ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)]);
        final fallbackRows = await fallbackQuery.get();
        return fallbackRows.map(_rowToMessage).toList();
      }
      return <ChatMessage>[];
    });
  }

  /// Search messages by content (direct or imported)
  Future<List<ChatMessage>> searchMessages({
    required String partnerId,
    required String query,
    required String currentUserId,
  }) async {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';

    final q = db.select(db.messages)
      ..where((tbl) =>
          _conversationFilter(tbl, partnerId, currentUserId) &
          tbl.messageText.contains(query))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)]);

    var rows = await q.get();
    if (rows.isEmpty &&
        await _hasImportedConversation(currentUserId, partnerId)) {
      final fallbackQ = db.select(db.messages)
        ..where((tbl) =>
            (tbl.senderId.equals(partnerId) |
                tbl.recipientId.equals(partnerId) |
                tbl.senderId.equals(clean) |
                tbl.recipientId.equals(clean) |
                tbl.senderId.equals(atPartner) |
                tbl.recipientId.equals(atPartner)) &
            tbl.messageText.contains(query))
        ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)]);
      rows = await fallbackQ.get();
    }
    return rows.map(_rowToMessage).toList();
  }

  /// Delete a message from local database
  Future<bool> deleteMessage(String messageId) async {
    final count = await (db.delete(db.messages)
          ..where((tbl) => tbl.id.equals(messageId)))
        .go();
    return count > 0;
  }

  /// Update an existing message
  Future<bool> updateMessage(ChatMessage message) async {
    return await db.update(db.messages).replace(_messageToCompanion(message));
  }

  /// Update status of an individual message
  Future<bool> updateMessageStatus(
    String messageId,
    MessageStatus status,
  ) async {
    final count = await (db.update(db.messages)
          ..where((tbl) => tbl.id.equals(messageId)))
        .write(MessagesCompanion(status: Value(status.name)));
    return count > 0;
  }

  /// Retrieve a message by its unique ID
  Future<ChatMessage?> getMessageById(String messageId) async {
    final row = await (db.select(db.messages)
          ..where((tbl) => tbl.id.equals(messageId)))
        .getSingleOrNull();
    return row != null ? _rowToMessage(row) : null;
  }

  /// Update message status strictly if moving forward in the lifecycle (Phase 12)
  Future<bool> updateMessageStatusIfProgressing(
    String messageId,
    MessageStatus newStatus,
  ) async {
    final message = await getMessageById(messageId);
    if (message == null) return false;
    if (!message.canTransitionTo(newStatus)) return false;

    return updateMessageStatus(messageId, newStatus);
  }

  /// Retrieve all unsent / failed messages pending offline transmission
  Future<List<ChatMessage>> getUnsentMessages({
    String? partnerId,
    required String currentUserId,
  }) async {
    final effectiveCurrent = (currentUserId.isNotEmpty && currentUserId != 'current_user')
        ? currentUserId
        : (activeUsername ?? currentUserId);
    final cleanCurrent = effectiveCurrent.startsWith('@')
        ? effectiveCurrent.substring(1)
        : effectiveCurrent;
    final atCurrent = '@$cleanCurrent';
    final currentAliases = {
      effectiveCurrent,
      cleanCurrent,
      atCurrent,
      'current_user',
      ?activeUsername,
      if (activeUsername != null && activeUsername!.startsWith('@'))
        activeUsername!.substring(1),
      if (activeUsername != null && !activeUsername!.startsWith('@'))
        '@${activeUsername!}',
    };

    final query = db.select(db.messages)
      ..where((tbl) {
        Expression<bool>? senderCheck;
        for (final c in currentAliases) {
          final exp = tbl.senderId.equals(c);
          senderCheck = senderCheck == null ? exp : (senderCheck | exp);
        }
        final statusCheck = tbl.status.equals(MessageStatus.sending.name) |
            tbl.status.equals(MessageStatus.failed.name);
        if (partnerId != null && partnerId.isNotEmpty) {
          final cleanPartner = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
          final atPartner = '@$cleanPartner';
          final partnerAliases = {partnerId, cleanPartner, atPartner};
          Expression<bool>? recipientCheck;
          for (final p in partnerAliases) {
            final exp = tbl.recipientId.equals(p);
            recipientCheck = recipientCheck == null ? exp : (recipientCheck | exp);
          }
          return (senderCheck ?? const Constant(true)) &
              statusCheck &
              (recipientCheck ?? const Constant(true));
        }
        return (senderCheck ?? const Constant(true)) & statusCheck;
      })
      ..orderBy([(tbl) => OrderingTerm.asc(tbl.timestamp)]);

    final rows = await query.get();
    return rows.map(_rowToMessage).toList();
  }

  /// Mark all unread incoming messages from partner as read (Phase 12)
  Future<int> markConversationAsRead(
    String partnerId, {
    required String currentUserId,
  }) async {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';
    final isImported = await _hasImportedConversation(currentUserId, partnerId);

    final count = await (db.update(db.messages)
          ..where((tbl) {
            final senderMatch = tbl.senderId.equals(partnerId) |
                tbl.senderId.equals(clean) |
                tbl.senderId.equals(atPartner);
            final base = senderMatch & tbl.status.equals(MessageStatus.read.name).not();
            return isImported
                ? base
                : (base & _conversationFilter(tbl, partnerId, currentUserId));
          }))
        .write(MessagesCompanion(status: Value(MessageStatus.read.name)));
    return count;
  }

  /// Clear all messages for a partner (direct or imported)
  Future<void> clearMessagesForPartner(
    String partnerId, {
    required String currentUserId,
  }) async {
    final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
    final atPartner = '@$clean';

    final count = await (db.delete(db.messages)
          ..where((tbl) => _conversationFilter(tbl, partnerId, currentUserId)))
        .go();

    final isImported = await _hasImportedConversation(currentUserId, partnerId);
    if (count == 0 && isImported) {
      await (db.delete(db.messages)
            ..where((tbl) =>
                tbl.senderId.equals(partnerId) |
                tbl.recipientId.equals(partnerId) |
                tbl.senderId.equals(clean) |
                tbl.recipientId.equals(clean) |
                tbl.senderId.equals(atPartner) |
                tbl.recipientId.equals(atPartner)))
          .go();
    }

    if (isImported) {
      await _ensureAuxTables();
      final userAliases = await _resolveCurrentUserAliases(currentUserId);
      final partnerKey = _normalizeKey(partnerId);
      final rows = await db.customSelect(
        'SELECT owner_user_id FROM imported_conversations WHERE partner_username = ?',
        variables: [Variable.withString(partnerKey)],
      ).get();
      for (final row in rows) {
        final owner = row.read<String>('owner_user_id').toLowerCase();
        final ownerClean = _normalizeKey(owner);
        if (userAliases.contains(owner) || userAliases.contains(ownerClean)) {
          await db.customStatement(
            'DELETE FROM imported_conversations WHERE owner_user_id = ? AND partner_username = ?',
            [row.read<String>('owner_user_id'), partnerKey],
          );
        }
      }
    }
  }

  /// Get total message count for a partner (direct or imported)
  Future<int> getMessageCountForPartner(
    String partnerId, {
    required String currentUserId,
  }) async {
    final countExp = db.messages.id.count();
    final query = db.selectOnly(db.messages)
      ..addColumns([countExp])
      ..where(_conversationFilter(db.messages, partnerId, currentUserId));

    final result = await query.map((row) => row.read(countExp)).getSingle();
    final count = result ?? 0;
    if (count > 0) return count;

    if (await _hasImportedConversation(currentUserId, partnerId)) {
      // Fallback for imported shared conversations
      final clean = partnerId.startsWith('@') ? partnerId.substring(1) : partnerId;
      final atPartner = '@$clean';
      final fallbackQuery = db.selectOnly(db.messages)
        ..addColumns([countExp])
        ..where(db.messages.senderId.equals(partnerId) |
            db.messages.recipientId.equals(partnerId) |
            db.messages.senderId.equals(clean) |
            db.messages.recipientId.equals(clean) |
            db.messages.senderId.equals(atPartner) |
            db.messages.recipientId.equals(atPartner));

      final fallbackResult = await fallbackQuery.map((row) => row.read(countExp)).getSingle();
      return fallbackResult ?? 0;
    }
    return 0;
  }

  // ==================== USER ACCOUNT CONVERSIONS & CRUD ====================

  /// Convert Drift DbUserAccount row to domain UserAccount
  UserAccount _rowToAccount(DbUserAccount row) {
    return UserAccount(
      accountId: row.accountId,
      username: row.username,
      passwordHash: row.passwordHash,
      salt: row.salt,
      createdAt: row.createdAt,
      publicIdentityKey: row.publicIdentityKey,
      recoveryKeyHash: row.recoveryKeyHash,
      recoveryKeySalt: row.recoveryKeySalt,
    );
  }

  /// Convert domain UserAccount to Drift UserAccountsCompanion
  UserAccountsCompanion _accountToCompanion(UserAccount account) {
    return UserAccountsCompanion(
      accountId: Value(account.accountId),
      username: Value(account.username),
      passwordHash: Value(account.passwordHash),
      salt: Value(account.salt),
      createdAt: Value(account.createdAt),
      publicIdentityKey: Value(account.publicIdentityKey),
      recoveryKeyHash: Value(account.recoveryKeyHash),
      recoveryKeySalt: Value(account.recoveryKeySalt),
    );
  }

  /// Save or update an anonymous user account
  Future<void> saveAccount(UserAccount account) async {
    await db.into(db.userAccounts).insertOnConflictUpdate(
          _accountToCompanion(account),
        );
  }

  /// Replaces an existing local-only account row (e.g. `acc_...`) with a
  /// cloud-backed account ID inside a single transaction.
  Future<void> replaceAccountId(
    String oldAccountId,
    UserAccount updatedAccount,
  ) async {
    await db.transaction(() async {
      await (db.delete(db.userAccounts)
            ..where((tbl) => tbl.accountId.equals(oldAccountId)))
          .go();
      await db.into(db.userAccounts).insertOnConflictUpdate(
            _accountToCompanion(updatedAccount),
          );
    });
  }

  /// Retrieve an account by username (normalizing with or without '@')
  Future<UserAccount?> getAccountByUsername(String username) async {
    final clean = username.trim().replaceAll('@', '').toLowerCase();
    final normalized = '@$clean';
    final query = db.select(db.userAccounts)
      ..where((tbl) => tbl.username.equals(normalized));
    final row = await query.getSingleOrNull();
    return row != null ? _rowToAccount(row) : null;
  }

  /// Retrieve an account by account ID
  Future<UserAccount?> getAccountById(String accountId) async {
    final query = db.select(db.userAccounts)
      ..where((tbl) => tbl.accountId.equals(accountId));
    final row = await query.getSingleOrNull();
    return row != null ? _rowToAccount(row) : null;
  }

  /// Check if a username is already taken
  Future<bool> isUsernameTaken(String username) async {
    final account = await getAccountByUsername(username);
    return account != null;
  }

  /// Get all registered accounts on device
  Future<List<UserAccount>> getAllAccounts() async {
    final rows = await db.select(db.userAccounts).get();
    return rows.map(_rowToAccount).toList();
  }

  /// Set or update recovery key hash and salt for an existing account
  Future<bool> setAccountRecoveryKey(
    String username, {
    required String recoveryKeyHash,
    required String recoveryKeySalt,
  }) async {
    final account = await getAccountByUsername(username);
    if (account == null) return false;

    final updated = account.copyWith(
      recoveryKeyHash: recoveryKeyHash,
      recoveryKeySalt: recoveryKeySalt,
    );
    await saveAccount(updated);
    await logSecurityEvent(
      'recovery_key_updated',
      'Recovery key configured/updated for account ${account.username}',
      severity: 'info',
    );
    return true;
  }

  /// Reset account password using verified recovery phrase
  Future<bool> resetPasswordWithRecoveryKey({
    required String username,
    required String recoveryPhrase,
    required String newPlaintextPassword,
  }) async {
    final account = await getAccountByUsername(username);
    if (account == null) return false;

    final isRecoveryValid = account.verifyRecoveryKey(recoveryPhrase);
    if (!isRecoveryValid) {
      await logSecurityEvent(
        'recovery_reset_failed',
        'Invalid recovery phrase provided for password reset on ${account.username}',
        severity: 'warning',
      );
      return false;
    }

    final newSalt = HashUtils.generateSalt();
    final newPasswordHash = HashUtils.hashPassword(newPlaintextPassword, newSalt);

    final updated = account.copyWith(
      passwordHash: newPasswordHash,
      salt: newSalt,
    );

    await saveAccount(updated);
    await logSecurityEvent(
      'password_reset_success',
      'Password successfully reset using recovery key for ${account.username}',
      severity: 'critical',
    );
    return true;
  }

  // ==================== SECURITY AUDIT LOGS CRUD ====================

  /// Convert Drift DbSecurityLog row to domain SecurityLog
  SecurityLog _rowToSecurityLog(DbSecurityLog row) {
    return SecurityLog(
      id: row.id,
      eventType: row.eventType,
      details: row.details,
      severity: row.severity,
      timestamp: row.timestamp,
    );
  }

  /// Convert domain SecurityLog to Drift SecurityLogsCompanion
  SecurityLogsCompanion _logToCompanion(SecurityLog log) {
    return SecurityLogsCompanion(
      id: Value(log.id),
      eventType: Value(log.eventType),
      details: Value(log.details),
      severity: Value(log.severity),
      timestamp: Value(log.timestamp),
    );
  }

  /// Log a local security event
  Future<void> logSecurityEvent(
    String eventType,
    String details, {
    String severity = 'info',
  }) async {
    final id = 'sec_${DateTime.now().millisecondsSinceEpoch}_${(1000 + (DateTime.now().microsecond % 9000))}';
    final log = SecurityLog(
      id: id,
      eventType: eventType,
      details: details,
      severity: severity,
      timestamp: DateTime.now(),
    );

    await db.into(db.securityLogs).insertOnConflictUpdate(_logToCompanion(log));
  }

  /// Retrieve recent security logs, newest first
  Future<List<SecurityLog>> getSecurityLogs({int limit = 50}) async {
    final query = db.select(db.securityLogs)
      ..orderBy([
        (tbl) => OrderingTerm.desc(tbl.timestamp),
        (tbl) => OrderingTerm.desc(tbl.id),
      ])
      ..limit(limit);

    final rows = await query.get();
    return rows.map(_rowToSecurityLog).toList();
  }

  /// Reactive stream of security logs for UI display
  Stream<List<SecurityLog>> watchSecurityLogs({int limit = 50}) {
    final query = db.select(db.securityLogs)
      ..orderBy([
        (tbl) => OrderingTerm.desc(tbl.timestamp),
        (tbl) => OrderingTerm.desc(tbl.id),
      ])
      ..limit(limit);

    return query.watch().map((rows) => rows.map(_rowToSecurityLog).toList());
  }


  /// Clear local security logs
  Future<void> clearSecurityLogs() async {
    await db.delete(db.securityLogs).go();
  }

  // ==================== LOVE CONNECTION (PHASE 16) ====================

  /// Convert a Drift database DbLoveConnection row to domain LoveConnection
  LoveConnection _rowToLoveConnection(DbLoveConnection row) {
    return LoveConnection(
      id: row.id,
      userId: row.userId,
      partnerUsername: row.partnerUsername,
      partnerUserId: row.partnerUserId,
      partnerPublicKey: row.partnerPublicKey,
      status: LoveConnectionStatusExtension.fromDbString(row.status),
      createdAt: row.createdAt,
      connectedAt: row.connectedAt,
      disconnectedAt: row.disconnectedAt,
      isVisibleOnProfile: row.isVisibleOnProfile,
    );
  }

  /// Convert domain LoveConnection to Drift LoveConnectionsCompanion for insert/update
  LoveConnectionsCompanion _loveConnectionToCompanion(LoveConnection conn) {
    return LoveConnectionsCompanion(
      id: Value(conn.id),
      userId: Value(conn.userId),
      partnerUsername: Value(conn.partnerUsername),
      partnerUserId: Value(conn.partnerUserId),
      partnerPublicKey: Value(conn.partnerPublicKey),
      status: Value(conn.status.toDbString()),
      createdAt: Value(conn.createdAt),
      connectedAt: Value(conn.connectedAt),
      disconnectedAt: Value(conn.disconnectedAt),
      isVisibleOnProfile: Value(conn.isVisibleOnProfile),
    );
  }

  /// Save or update a Love Connection record
  Future<void> saveLoveConnection(LoveConnection connection) async {
    await db.into(db.loveConnections).insertOnConflictUpdate(
          _loveConnectionToCompanion(connection),
        );
  }

  Future<Set<String>> _resolveLoveConnectionUserIds(String userId) async {
    final ids = <String>{userId};
    try {
      final acc = await getAccountByUsername(userId) ??
          await getAccountById(userId);
      if (acc != null) {
        ids.add(acc.accountId);
        ids.add(acc.username);
        final clean = _normalizeKey(acc.username);
        if (clean.isNotEmpty) {
          ids.add(clean);
          ids.add('@$clean');
        }
      }
    } catch (_) {}
    return ids;
  }

  /// Retrieve the active Love Connection for a user (or the single device connection)
  Future<LoveConnection?> getLoveConnection({String? userId}) async {
    final query = db.select(db.loveConnections)
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.createdAt)]);
    if (userId != null && userId.isNotEmpty) {
      final ids = await _resolveLoveConnectionUserIds(userId);
      query.where((tbl) => tbl.userId.isIn(ids));
    }
    query.limit(1);
    final rows = await query.get();
    if (rows.isEmpty) return null;
    return _rowToLoveConnection(rows.first);
  }

  /// Reactive stream of the active Love Connection
  Stream<LoveConnection?> watchLoveConnection({String? userId}) {
    final query = db.select(db.loveConnections)
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.createdAt)]);
    if (userId != null && userId.isNotEmpty) {
      final clean = _normalizeKey(userId);
      final syncIds = <String>{
        userId,
        if (clean.isNotEmpty) clean,
        if (clean.isNotEmpty) '@$clean',
      };
      query.where((tbl) => tbl.userId.isIn(syncIds));
    }
    query.limit(1);
    return query.watch().map((rows) {
      if (rows.isEmpty) return null;
      return _rowToLoveConnection(rows.first);
    });
  }

  /// Update Love Connection status and respective timestamp
  Future<void> updateLoveConnectionStatus(
    String id,
    LoveConnectionStatus status,
  ) async {
    final now = DateTime.now();
    await (db.update(db.loveConnections)..where((tbl) => tbl.id.equals(id)))
        .write(
      LoveConnectionsCompanion(
        status: Value(status.toDbString()),
        connectedAt: status == LoveConnectionStatus.connected
            ? Value(now)
            : const Value.absent(),
        disconnectedAt: status == LoveConnectionStatus.disconnected
            ? Value(now)
            : const Value.absent(),
      ),
    );
  }

  /// Toggle visibility of Love Connection in Profile
  Future<void> updateLoveConnectionVisibility(
    String id,
    bool isVisible,
  ) async {
    await (db.update(db.loveConnections)..where((tbl) => tbl.id.equals(id)))
        .write(
      LoveConnectionsCompanion(
        isVisibleOnProfile: Value(isVisible),
      ),
    );
  }

  /// Permanently remove a Love Connection record
  Future<void> deleteLoveConnection(String id) async {
    await (db.delete(db.loveConnections)..where((tbl) => tbl.id.equals(id)))
        .go();
  }

  // ==================== COUPLE FEATURES: REACTIONS, MEMORIES, LOVE NOTES (Phase 18) ====================

  /// Update emoji reactions for a specific message
  Future<void> updateMessageReactions(
    String messageId,
    Map<String, String>? reactions,
  ) async {
    await (db.update(db.messages)..where((tbl) => tbl.id.equals(messageId)))
        .write(
      MessagesCompanion(
        reactions: Value(reactions != null && reactions.isNotEmpty
            ? jsonEncode(reactions)
            : null),
      ),
    );
  }

  /// Query all media messages exchanged with a specific partner for the Shared Memory Gallery
  Future<List<ChatMessage>> getSharedMediaMessages(
    String partnerUsername, {
    String? currentUserId,
  }) async {
    final effectiveCurrent = (currentUserId != null && currentUserId.isNotEmpty && currentUserId != 'current_user')
        ? currentUserId
        : (activeUsername ?? currentUserId);
    final cleanPartner = _normalizeKey(partnerUsername);
    final query = db.select(db.messages)
      ..where((tbl) {
        if (effectiveCurrent == null || effectiveCurrent.isEmpty) {
          final partnerFilter = tbl.senderId.equals(partnerUsername) |
              tbl.recipientId.equals(partnerUsername) |
              tbl.senderId.equals(cleanPartner) |
              tbl.recipientId.equals(cleanPartner) |
              tbl.senderId.equals('@$cleanPartner') |
              tbl.recipientId.equals('@$cleanPartner');
          return partnerFilter & tbl.mediaData.isNotNull();
        }
        return _conversationFilter(tbl, partnerUsername, effectiveCurrent) &
            tbl.mediaData.isNotNull();
      })
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.timestamp)]);
    final rows = await query.get();
    return rows
        .map(_rowToMessage)
        .where((m) => m.mediaAttachment != null)
        .toList();
  }

  /// Convert Drift DbLoveNote row to LoveNote domain model
  LoveNote _rowToLoveNote(DbLoveNote row) {
    return LoveNote(
      id: row.id,
      senderUsername: row.senderUsername,
      recipientUsername: row.recipientUsername,
      title: row.title,
      body: row.body,
      createdAt: row.createdAt,
      openAt: row.openAt,
      isOpened: row.isOpened,
      tag: row.tag,
    );
  }

  /// Convert LoveNote domain model to Drift LoveNotesCompanion
  LoveNotesCompanion _loveNoteToCompanion(LoveNote note) {
    return LoveNotesCompanion(
      id: Value(note.id),
      senderUsername: Value(note.senderUsername),
      recipientUsername: Value(note.recipientUsername),
      title: Value(note.title),
      body: Value(note.body),
      createdAt: Value(note.createdAt),
      openAt: Value(note.openAt),
      isOpened: Value(note.isOpened),
      tag: Value(note.tag),
    );
  }

  /// Save or update a Love Note in SQLite
  Future<void> saveLoveNote(LoveNote note) async {
    await db.into(db.loveNotes).insertOnConflictUpdate(_loveNoteToCompanion(note));
  }

  /// Get all Love Notes exchanged with a specific partner
  Future<List<LoveNote>> getLoveNotes(String partnerUsername) async {
    final clean = partnerUsername.startsWith('@')
        ? partnerUsername.substring(1)
        : partnerUsername;
    final query = db.select(db.loveNotes)
      ..where((tbl) =>
          tbl.senderUsername.equals(clean) |
          tbl.senderUsername.equals('@$clean') |
          tbl.recipientUsername.equals(clean) |
          tbl.recipientUsername.equals('@$clean'))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.createdAt)]);
    final rows = await query.get();
    return rows.map(_rowToLoveNote).toList();
  }

  /// Watch reactive stream of Love Notes for a partner
  Stream<List<LoveNote>> watchLoveNotes(String partnerUsername) {
    final clean = partnerUsername.startsWith('@')
        ? partnerUsername.substring(1)
        : partnerUsername;
    final query = db.select(db.loveNotes)
      ..where((tbl) =>
          tbl.senderUsername.equals(clean) |
          tbl.senderUsername.equals('@$clean') |
          tbl.recipientUsername.equals(clean) |
          tbl.recipientUsername.equals('@$clean'))
      ..orderBy([(tbl) => OrderingTerm.desc(tbl.createdAt)]);
    return query.watch().map((rows) => rows.map(_rowToLoveNote).toList());
  }

  /// Mark a Love Note as unsealed / opened
  Future<void> markLoveNoteOpened(String noteId) async {
    await (db.update(db.loveNotes)..where((tbl) => tbl.id.equals(noteId))).write(
      const LoveNotesCompanion(
        isOpened: Value(true),
      ),
    );
  }

  /// Check if database is initialized
  Future<bool> isInitialized() async {
    return _db != null;
  }

  /// Close the database
  Future<void> close() async {
    _auxTablesDb = null;
    activeUsername = null;
    await _db?.close();
    _db = null;
  }
}

