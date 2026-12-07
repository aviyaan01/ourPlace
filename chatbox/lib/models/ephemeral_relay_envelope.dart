import 'dart:convert';

/// Ephemeral wire envelope representing a queued ciphertext payload in the temporary relay (Phase 11).
///
/// Under the core philosophy ("The phones own the conversation. The server only helps the phones communicate"),
/// the remote relay NEVER stores plaintext or metadata beyond what is needed to route and purge the message.
class EphemeralRelayEnvelope {
  /// Unique identifier for the message
  final String id;

  /// Normalized username of the sender (e.g. '@alex')
  final String senderId;

  /// Normalized username of the target recipient (e.g. '@twilight')
  final String recipientId;

  /// Serialized [EncryptedPayload] JSON string containing the ciphertext, nonce, and MAC tag
  final String ciphertextPayload;

  /// UTC timestamp of when the message was dispatched to the relay
  final DateTime timestamp;

  /// Expiration timestamp (TTL) after which the relay automatically purges the message
  final DateTime expiresAt;

  /// Type of relay envelope: message, delivery_receipt, or read_receipt (Phase 12)
  final String envelopeType;

  /// Optional remote RTDB pushId for /inbox/{uid}/{pushId} node
  final String? pushId;

  /// Optional Firebase Auth UID of sender
  final String? senderUid;

  /// Optional Firebase Auth UID of recipient
  final String? recipientUid;

  const EphemeralRelayEnvelope({
    required this.id,
    required this.senderId,
    required this.recipientId,
    required this.ciphertextPayload,
    required this.timestamp,
    required this.expiresAt,
    this.envelopeType = 'message',
    this.pushId,
    this.senderUid,
    this.recipientUid,
  });

  /// Factory constructor to create an envelope with a standard 48-hour default TTL
  factory EphemeralRelayEnvelope.create({
    required String id,
    required String senderId,
    required String recipientId,
    required String ciphertextPayload,
    String envelopeType = 'message',
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 48),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: id,
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: ciphertextPayload,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: envelopeType,
    );
  }

  /// Create a delivery receipt envelope notifying sender that message was received
  factory EphemeralRelayEnvelope.deliveryReceipt({
    required String messageId,
    required String senderId,
    required String recipientId,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'receipt_del_${messageId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: messageId,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'delivery_receipt',
    );
  }

  /// Create a read receipt envelope notifying sender that message was opened/read
  factory EphemeralRelayEnvelope.readReceipt({
    required String messageId,
    required String senderId,
    required String recipientId,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'receipt_read_${messageId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: messageId,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'read_receipt',
    );
  }

  /// Create an ephemeral typing indicator signal (Phase 13)
  factory EphemeralRelayEnvelope.typing({
    required String senderId,
    required String recipientId,
    required bool isTyping,
    DateTime? timestamp,
    Duration ttl = const Duration(seconds: 5),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'sig_typing_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: isTyping ? 'true' : 'false',
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'typing',
    );
  }

  /// Create an ephemeral presence heartbeat signal (Phase 13)
  factory EphemeralRelayEnvelope.presence({
    required String senderId,
    required String recipientId,
    required bool isOnline,
    DateTime? lastSeen,
    DateTime? timestamp,
    Duration ttl = const Duration(seconds: 35),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    final payload = jsonEncode({
      'isOnline': isOnline,
      if (lastSeen != null) 'lastSeen': lastSeen.toIso8601String(),
    });
    return EphemeralRelayEnvelope(
      id: 'sig_presence_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: payload,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'presence',
    );
  }

  /// Create an ephemeral love connection invitation request (Phase 16)
  factory EphemeralRelayEnvelope.loveRequest({
    required String senderId,
    required String recipientId,
    String? senderPublicKey,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 48),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    final payloadMap = <String, dynamic>{
      'type': 'love_request',
      'sender_username': senderId,
    };
    if (senderPublicKey != null) {
      payloadMap['sender_public_key'] = senderPublicKey;
    }
    final payload = jsonEncode(payloadMap);
    return EphemeralRelayEnvelope(
      id: 'love_req_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: payload,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_request',
    );
  }

  /// Create an ephemeral love connection acceptance signal (Phase 16)
  factory EphemeralRelayEnvelope.loveAccept({
    required String senderId,
    required String recipientId,
    String? senderPublicKey,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    final payloadMap = <String, dynamic>{
      'type': 'love_accept',
      'sender_username': senderId,
    };
    if (senderPublicKey != null) {
      payloadMap['sender_public_key'] = senderPublicKey;
    }
    final payload = jsonEncode(payloadMap);
    return EphemeralRelayEnvelope(
      id: 'love_acc_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: payload,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_accept',
    );
  }

  /// Create an ephemeral love connection decline signal (Phase 16)
  factory EphemeralRelayEnvelope.loveDecline({
    required String senderId,
    required String recipientId,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_dec_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({'type': 'love_decline', 'sender_username': senderId}),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_decline',
    );
  }

  /// Create an ephemeral love connection cancellation signal (Phase 16)
  factory EphemeralRelayEnvelope.loveCancel({
    required String senderId,
    required String recipientId,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_can_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({'type': 'love_cancel', 'sender_username': senderId}),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_cancel',
    );
  }

  /// Create an ephemeral love connection unlink signal (Phase 16)
  factory EphemeralRelayEnvelope.loveUnlink({
    required String senderId,
    required String recipientId,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_unl_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({'type': 'love_unlink', 'sender_username': senderId}),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_unlink',
    );
  }

  /// Create an ephemeral love code claim envelope (Phase 17)
  factory EphemeralRelayEnvelope.loveCodeClaim({
    required String senderId,
    required String recipientId,
    required String code,
    DateTime? timestamp,
    Duration ttl = const Duration(minutes: 2),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_sh_clm_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({
        'type': 'love_share_claim',
        'code': code,
        'sender_username': senderId,
      }),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_share_claim',
    );
  }

  /// Create an ephemeral love code reject envelope (Phase 17)
  factory EphemeralRelayEnvelope.loveCodeReject({
    required String senderId,
    required String recipientId,
    required String reason,
    DateTime? timestamp,
    Duration ttl = const Duration(minutes: 2),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_sh_rej_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({
        'type': 'love_share_reject',
        'reason': reason,
        'sender_username': senderId,
      }),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_share_reject',
    );
  }

  /// Create an ephemeral love share bundle envelope (Phase 17)
  factory EphemeralRelayEnvelope.loveShareBundle({
    required String senderId,
    required String recipientId,
    required String encryptedPayload,
    required String shareId,
    DateTime? timestamp,
    Duration ttl = const Duration(minutes: 10),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_sh_bnd_${shareId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: encryptedPayload,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_share_bundle',
    );
  }

  /// Create an ephemeral love share delivery ACK envelope (Phase 17)
  factory EphemeralRelayEnvelope.loveShareAck({
    required String senderId,
    required String recipientId,
    required String shareId,
    DateTime? timestamp,
    Duration ttl = const Duration(minutes: 2),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_sh_ack_${shareId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({
        'type': 'love_share_ack',
        'share_id': shareId,
        'sender_username': senderId,
      }),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_share_ack',
    );
  }

  /// Create an ephemeral "Send luv" heart burst signal (Phase 18)
  factory EphemeralRelayEnvelope.loveLuvBurst({
    required String senderId,
    required String recipientId,
    DateTime? timestamp,
    Duration ttl = const Duration(seconds: 15),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'sig_luv_${senderId}_${recipientId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: 'luv_burst',
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_luv_burst',
    );
  }

  /// Create an ephemeral message reaction signal (Phase 18)
  factory EphemeralRelayEnvelope.messageReaction({
    required String senderId,
    required String recipientId,
    required String messageId,
    required String emoji,
    bool isRemove = false,
    DateTime? timestamp,
    Duration ttl = const Duration(hours: 24),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'sig_react_${messageId}_${senderId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: jsonEncode({
        'message_id': messageId,
        'emoji': emoji,
        'is_remove': isRemove,
        'sender_username': senderId,
      }),
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'message_reaction',
    );
  }

  /// Create an ephemeral Love Note / Letter delivery envelope (Phase 18)
  factory EphemeralRelayEnvelope.loveNoteBundle({
    required String senderId,
    required String recipientId,
    required String encryptedPayload,
    required String noteId,
    DateTime? timestamp,
    // The /inbox RTDB rule rejects anything that expires more than 48h out,
    // so a longer TTL here made every love note fail to send.
    Duration ttl = const Duration(hours: 48),
  }) {
    final now = timestamp ?? DateTime.now().toUtc();
    return EphemeralRelayEnvelope(
      id: 'love_note_${noteId}_${now.millisecondsSinceEpoch}',
      senderId: senderId,
      recipientId: recipientId,
      ciphertextPayload: encryptedPayload,
      timestamp: now,
      expiresAt: now.add(ttl),
      envelopeType: 'love_note',
    );
  }

  /// Whether this envelope is a status receipt rather than a content payload
  bool get isReceipt =>
      envelopeType == 'delivery_receipt' || envelopeType == 'read_receipt';

  /// Whether this envelope is a delivery receipt
  bool get isDeliveryReceipt =>
      envelopeType == 'delivery_receipt' ||
      id.startsWith('receipt_del_') ||
      id.startsWith('receipt_delivery_');

  /// Whether this envelope is a read receipt
  bool get isReadReceipt =>
      envelopeType == 'read_receipt' || id.startsWith('receipt_read_');

  /// Whether this envelope is an ephemeral real-time typing indicator
  bool get isTypingSignal =>
      envelopeType == 'typing' ||
      id.startsWith('sig_typing_') ||
      (id.contains('typing') && (ciphertextPayload == 'true' || ciphertextPayload == 'false'));

  /// Whether typing indicator is actively active
  bool get isTypingActive => isTypingSignal && ciphertextPayload == 'true';

  /// Whether this envelope is an ephemeral presence heartbeat
  bool get isPresenceSignal =>
      envelopeType == 'presence' ||
      id.startsWith('sig_presence_') ||
      (ciphertextPayload.contains('"isOnline"') &&
          ciphertextPayload.startsWith('{'));

  /// Whether this envelope is an ephemeral Love Connection handshake signal (Phase 16)
  bool get isLoveConnectionSignal =>
      envelopeType == 'love_request' ||
      envelopeType == 'love_accept' ||
      envelopeType == 'love_decline' ||
      envelopeType == 'love_cancel' ||
      envelopeType == 'love_unlink' ||
      id.startsWith('love_req_') ||
      id.startsWith('love_acc_') ||
      id.startsWith('love_dec_') ||
      id.startsWith('love_can_') ||
      id.startsWith('love_unl_');

  /// Whether this envelope is an ephemeral Love Conversation Sharing signal (Phase 17)
  bool get isLoveShareSignal =>
      envelopeType == 'love_share_claim' ||
      envelopeType == 'love_share_reject' ||
      envelopeType == 'love_share_bundle' ||
      envelopeType == 'love_share_ack' ||
      id.startsWith('love_sh_');

  /// Whether this envelope is an ephemeral "Send luv" burst signal (Phase 18)
  bool get isLoveLuvSignal =>
      envelopeType == 'love_luv_burst' ||
      id.startsWith('sig_luv_') ||
      ciphertextPayload == 'luv_burst';

  /// Whether this envelope is an ephemeral message reaction signal (Phase 18)
  bool get isReactionSignal =>
      envelopeType == 'message_reaction' || id.startsWith('sig_react_');

  /// Whether this envelope is an ephemeral Love Note signal (Phase 18)
  bool get isLoveNoteSignal =>
      envelopeType == 'love_note' || id.startsWith('love_note_');

  /// Whether this envelope is any couple feature signal (Phase 18)
  bool get isCoupleFeatureSignal =>
      isLoveLuvSignal || isReactionSignal || isLoveNoteSignal;

  /// Whether this envelope is any ephemeral Love subsystem signal (Phase 16, 17 & 18)
  bool get isLoveSignal =>
      isLoveConnectionSignal || isLoveShareSignal || isCoupleFeatureSignal;

  /// Whether this envelope is any control or signal envelope (not a standard chat message)
  bool get isSignalEnvelope =>
      isDeliveryReceipt ||
      isReadReceipt ||
      isTypingSignal ||
      isPresenceSignal ||
      isLoveSignal ||
      envelopeType != 'message' ||
      id.startsWith('sig_') ||
      id.startsWith('receipt_') ||
      id.startsWith('love_');

  /// Target message ID for receipt envelopes
  String get targetMessageId => ciphertextPayload;

  /// Whether this envelope has expired past its TTL
  bool isExpired([DateTime? now]) {
    final currentTime = now ?? DateTime.now().toUtc();
    return currentTime.isAfter(expiresAt);
  }

  /// Convert to JSON map suitable for Firebase Firestore or Realtime Database
  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'sender_id': senderId,
      'senderUid': senderUid ?? senderId,
      'senderUsername': senderId,
      'recipient_id': recipientId,
      'ciphertext': ciphertextPayload,
      'type': envelopeType,
      'timestamp': timestamp.toIso8601String(),
      'expires_at': expiresAt.toIso8601String(),
      'expiresAt': expiresAt.millisecondsSinceEpoch,
    };
  }

  /// Reconstruct an envelope from a JSON map
  factory EphemeralRelayEnvelope.fromJson(Map<String, dynamic> json) {
    final rawType = json['type'] as String?;
    final id = (json['id'] ?? '') as String;
    String resolvedType = rawType ?? 'message';
    if (rawType == null) {
      if (id.startsWith('sig_typing_')) {
        resolvedType = 'typing';
      } else if (id.startsWith('sig_presence_')) {
        resolvedType = 'presence';
      } else if (id.startsWith('receipt_del_')) {
        resolvedType = 'delivery_receipt';
      } else if (id.startsWith('receipt_read_')) {
        resolvedType = 'read_receipt';
      } else if (id.startsWith('love_req_')) {
        resolvedType = 'love_request';
      } else if (id.startsWith('love_acc_')) {
        resolvedType = 'love_accept';
      } else if (id.startsWith('love_dec_')) {
        resolvedType = 'love_decline';
      } else if (id.startsWith('love_can_')) {
        resolvedType = 'love_cancel';
      } else if (id.startsWith('love_unl_')) {
        resolvedType = 'love_unlink';
      } else if (id.startsWith('love_sh_clm_')) {
        resolvedType = 'love_share_claim';
      } else if (id.startsWith('love_sh_ack_')) {
        resolvedType = 'love_share_ack';
      } else if (id.startsWith('sig_luv_')) {
        resolvedType = 'love_luv_burst';
      } else if (id.startsWith('sig_react_')) {
        resolvedType = 'message_reaction';
      } else if (id.startsWith('love_note_')) {
        resolvedType = 'love_note';
      }
    }

    final rawTimestamp = json['timestamp'];
    final timestamp = rawTimestamp is int
        ? DateTime.fromMillisecondsSinceEpoch(rawTimestamp, isUtc: true)
        : DateTime.tryParse(rawTimestamp?.toString() ?? '') ?? DateTime.now().toUtc();
    final rawExpires = json['expires_at'] ?? json['expiresAt'];
    final expiresAt = rawExpires is int
        ? DateTime.fromMillisecondsSinceEpoch(rawExpires, isUtc: true)
        : DateTime.tryParse(rawExpires?.toString() ?? '') ??
            timestamp.add(const Duration(hours: 48));

    return EphemeralRelayEnvelope(
      id: id,
      senderId: (json['sender_id'] ?? json['senderUsername'] ?? json['senderUid'] ?? '') as String,
      recipientId: (json['recipient_id'] ?? json['recipientUid'] ?? '') as String,
      ciphertextPayload: (json['ciphertext'] ?? json['ciphertextPayload'] ?? '') as String,
      envelopeType: resolvedType,
      timestamp: timestamp,
      expiresAt: expiresAt,
      pushId: json['_pushId'] as String?,
      senderUid: json['senderUid'] as String?,
      recipientUid: json['recipientUid'] as String?,
    );
  }

  /// Serialize to a compact JSON string
  String serialize() => jsonEncode(toJson());

  /// Deserialize from a compact JSON string
  factory EphemeralRelayEnvelope.deserialize(String raw) {
    return EphemeralRelayEnvelope.fromJson(
        jsonDecode(raw) as Map<String, dynamic>);
  }

  @override
  String toString() =>
      'EphemeralRelayEnvelope(id: $id, type: $envelopeType, from: $senderId, to: $recipientId, expires: $expiresAt)';
}

