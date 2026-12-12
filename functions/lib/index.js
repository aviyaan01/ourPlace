"use strict";
var __createBinding = (this && this.__createBinding) || (Object.create ? (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    var desc = Object.getOwnPropertyDescriptor(m, k);
    if (!desc || ("get" in desc ? !m.__esModule : desc.writable || desc.configurable)) {
      desc = { enumerable: true, get: function() { return m[k]; } };
    }
    Object.defineProperty(o, k2, desc);
}) : (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    o[k2] = m[k];
}));
var __setModuleDefault = (this && this.__setModuleDefault) || (Object.create ? (function(o, v) {
    Object.defineProperty(o, "default", { enumerable: true, value: v });
}) : function(o, v) {
    o["default"] = v;
});
var __importStar = (this && this.__importStar) || (function () {
    var ownKeys = function(o) {
        ownKeys = Object.getOwnPropertyNames || function (o) {
            var ar = [];
            for (var k in o) if (Object.prototype.hasOwnProperty.call(o, k)) ar[ar.length] = k;
            return ar;
        };
        return ownKeys(o);
    };
    return function (mod) {
        if (mod && mod.__esModule) return mod;
        var result = {};
        if (mod != null) for (var k = ownKeys(mod), i = 0; i < k.length; i++) if (k[i] !== "default") __createBinding(result, mod, k[i]);
        __setModuleDefault(result, mod);
        return result;
    };
})();
Object.defineProperty(exports, "__esModule", { value: true });
exports.resetPasswordWithRecoveryKey = exports.cleanupExpiredInbox = exports.onMessageCreated = void 0;
const admin = __importStar(require("firebase-admin"));
const functions = __importStar(require("firebase-functions"));
const crypto = __importStar(require("crypto"));
admin.initializeApp();
const db = admin.database();
const storage = admin.storage();
/** Envelope types that never need to wake the recipient's device. */
const SIGNAL_TYPES = new Set([
    'typing',
    'presence',
    'delivery_receipt',
    'read_receipt',
    'love_luv_burst',
]);
const MESSAGE_LIMIT_PER_MIN = 100;
const SIGNAL_LIMIT_PER_MIN = 600;
/**
 * 1. onMessageCreated Trigger:
 * Listens to new envelopes queued at /inbox/{uid}/{pushId}.
 * - Enforces rate limiting (< 100 messages/min per sender).
 * - Delivers a data-only (silent) background FCM push to the recipient device.
 * - Adheres strictly to E2EE zero-knowledge rules: ZERO plaintext is included in FCM.
 */
exports.onMessageCreated = functions.database
    .ref('/inbox/{uid}/{pushId}')
    .onCreate(async (snapshot, context) => {
    const { uid, pushId } = context.params;
    const envelope = snapshot.val();
    if (!envelope)
        return null;
    const senderUid = envelope.senderUid || 'anonymous';
    const type = String(envelope.type || 'message');
    const isSignal = SIGNAL_TYPES.has(type);
    // 1. Rate limiting, in separate buckets so receipts (one read receipt per
    //    unread message when a chat is opened) cannot exhaust the budget for
    //    real messages and get them purged. A transaction keeps the counter
    //    correct when several envelopes arrive at once.
    const bucket = isSignal ? 'signals' : 'messages';
    const limit = isSignal ? SIGNAL_LIMIT_PER_MIN : MESSAGE_LIMIT_PER_MIN;
    const rateLimitRef = db.ref(`/rate_limits/${senderUid}/${bucket}`);
    const result = await rateLimitRef.transaction((current) => {
        const now = Date.now();
        if (!current || !current.resetAt || now >= current.resetAt) {
            return { count: 1, resetAt: now + 60000 };
        }
        return { count: (current.count || 0) + 1, resetAt: current.resetAt };
    });
    const count = result.snapshot.val()?.count ?? 0;
    if (count > limit) {
        console.warn(`RATE LIMIT EXCEEDED: Sender ${senderUid} exceeded ${limit} ${bucket}/min (count=${count}). Purging envelope ${pushId}.`);
        await snapshot.ref.remove();
        return null;
    }
    // Signals are drained the next time the app runs; waking the device for
    // each one costs battery and FCM quota for nothing the user sees.
    if (isSignal)
        return null;
    const now = Date.now();
    // 2. Fetch recipient's FCM registration token
    const fcmSnap = await db.ref(`/users/${uid}/private/fcm`).get();
    if (!fcmSnap.exists() || !fcmSnap.val()) {
        return null;
    }
    const fcmToken = String(fcmSnap.val());
    // 3. Dispatch Data-Only Silent FCM Push (Wakes device to drain /inbox)
    const payload = {
        token: fcmToken,
        data: {
            type: 'inbox_drain',
            senderUsername: String(envelope.senderUsername || '@user'),
            pushId: String(pushId),
            timestamp: String(envelope.timestamp || now),
        },
        android: {
            priority: 'high',
        },
        apns: {
            payload: {
                aps: {
                    'content-available': 1,
                },
            },
            headers: {
                'apns-priority': '5',
                'apns-push-type': 'background',
            },
        },
    };
    try {
        await admin.messaging().send(payload);
        console.log(`FCM Silent Push dispatched to UID ${uid} for pushId ${pushId}`);
    }
    catch (err) {
        console.error(`FCM dispatch error for UID ${uid}:`, err);
    }
    return null;
});
/**
 * 2. Scheduled Cleanup Job (Hourly):
 * - Purges envelopes in /inbox older than 30 days.
 * - Purges orphaned ephemeral media blobs in Storage older than 30 days.
 */
exports.cleanupExpiredInbox = functions.pubsub
    .schedule('0 * * * *')
    .onRun(async () => {
    const thirtyDaysAgo = Date.now() - 30 * 24 * 60 * 60 * 1000;
    console.log(`Starting hourly cleanup. Cutoff: ${new Date(thirtyDaysAgo).toISOString()}`);
    // Clean up /inbox
    try {
        const inboxRef = db.ref('/inbox');
        const snap = await inboxRef.get();
        if (snap.exists()) {
            const inboxData = snap.val();
            let purgedCount = 0;
            for (const [recipientUid, messages] of Object.entries(inboxData)) {
                if (messages && typeof messages === 'object') {
                    for (const [msgPushId, msgData] of Object.entries(messages)) {
                        const timestamp = msgData.timestamp || 0;
                        const expiresAt = msgData.expiresAt || 0;
                        if (timestamp < thirtyDaysAgo || (expiresAt > 0 && Date.now() > expiresAt)) {
                            await db.ref(`/inbox/${recipientUid}/${msgPushId}`).remove();
                            purgedCount++;
                        }
                    }
                }
            }
            console.log(`Cleaned up ${purgedCount} expired envelopes from /inbox`);
        }
    }
    catch (e) {
        console.error('Error during /inbox cleanup:', e);
    }
    // Clean up ephemeral Storage media blobs
    try {
        const bucket = storage.bucket();
        const [files] = await bucket.getFiles({ prefix: 'ephemeral_media/' });
        let purgedBlobs = 0;
        for (const file of files) {
            const [metadata] = await file.getMetadata();
            const created = metadata.timeCreated
                ? new Date(metadata.timeCreated).getTime()
                : 0;
            if (created < thirtyDaysAgo) {
                await file.delete();
                purgedBlobs++;
            }
        }
        console.log(`Cleaned up ${purgedBlobs} expired ephemeral media blobs from Storage`);
    }
    catch (e) {
        console.error('Error during Storage media cleanup:', e);
    }
    return null;
});
/**
 * 3. Password reset with the 12-word recovery key (callable, no sign-in needed).
 *
 * The client stores a verifier at /recovery/{uid} = { hash, salt } where
 * hash = PBKDF2-HMAC-SHA256(normalizedPhrase, salt, 10000 iterations, 32 bytes)
 * as hex, matching RecoveryKeyUtils.hashRecoveryKey in the app. The phrase
 * itself never leaves the device except in this call, over TLS.
 *
 * On success the Firebase Auth password is replaced and all refresh tokens are
 * revoked, signing out every other device. Errors never say whether the
 * username exists.
 */
const RECOVERY_ATTEMPTS_PER_HOUR = 5;
const RECOVERY_PBKDF2_ITERATIONS = 10000;
function pbkdf2Hex(secret, salt) {
    return crypto
        .pbkdf2Sync(Buffer.from(secret, 'utf8'), Buffer.from(salt, 'utf8'), RECOVERY_PBKDF2_ITERATIONS, 32, 'sha256')
        .toString('hex');
}
function legacySha256Hex(secret, salt) {
    return crypto.createHash('sha256').update(`${salt}:${secret}`, 'utf8').digest('hex');
}
function safeEqualHex(a, b) {
    const ab = Buffer.from(a, 'utf8');
    const bb = Buffer.from(b, 'utf8');
    if (ab.length !== bb.length)
        return false;
    return crypto.timingSafeEqual(ab, bb);
}
exports.resetPasswordWithRecoveryKey = functions.https.onCall(async (data) => {
    const username = String(data?.username ?? '').trim().replace(/@/g, '').toLowerCase();
    const phrase = String(data?.recoveryPhrase ?? '').trim().toLowerCase().replace(/\s+/g, ' ');
    const newPassword = String(data?.newPassword ?? '');
    if (!/^[a-z0-9_]{3,20}$/.test(username)) {
        throw new functions.https.HttpsError('invalid-argument', 'Invalid username.');
    }
    if (newPassword.length < 6 || newPassword.length > 128) {
        throw new functions.https.HttpsError('invalid-argument', 'Password must be 6 to 128 characters.');
    }
    if (phrase.split(' ').length !== 12) {
        throw new functions.https.HttpsError('invalid-argument', 'Recovery phrase must contain 12 words.');
    }
    // Throttle per username before doing any lookups. A 12-word phrase has
    // ~132 bits of entropy, so this mainly stops abuse and username probing.
    const attemptsRef = db.ref(`/recovery_attempts/${username}`);
    const attempt = await attemptsRef.transaction((current) => {
        const now = Date.now();
        if (!current || !current.resetAt || now >= current.resetAt) {
            return { count: 1, resetAt: now + 3600000 };
        }
        return { count: (current.count || 0) + 1, resetAt: current.resetAt };
    });
    const attemptCount = attempt.snapshot.val()?.count ?? 0;
    if (attemptCount > RECOVERY_ATTEMPTS_PER_HOUR) {
        throw new functions.https.HttpsError('resource-exhausted', 'Too many attempts. Try again in an hour.');
    }
    const denied = new functions.https.HttpsError('permission-denied', 'Invalid username or recovery phrase.');
    const uid = (await db.ref(`/usernames/${username}`).get()).val();
    const verifier = typeof uid === 'string' && uid ? (await db.ref(`/recovery/${uid}`).get()).val() : null;
    if (!verifier || typeof verifier.hash !== 'string' || typeof verifier.salt !== 'string') {
        // Same work as a real check, so timing does not reveal which usernames exist.
        pbkdf2Hex(phrase, 'dummy-salt');
        throw denied;
    }
    const matches = safeEqualHex(pbkdf2Hex(phrase, verifier.salt), verifier.hash) ||
        safeEqualHex(legacySha256Hex(phrase, verifier.salt), verifier.hash);
    if (!matches) {
        console.warn(`Recovery reset rejected for uid ${uid} (attempt ${attemptCount}).`);
        throw denied;
    }
    await admin.auth().updateUser(uid, { password: newPassword });
    await admin.auth().revokeRefreshTokens(uid);
    await attemptsRef.remove();
    console.log(`Recovery reset succeeded for uid ${uid}.`);
    return { ok: true };
});
//# sourceMappingURL=index.js.map