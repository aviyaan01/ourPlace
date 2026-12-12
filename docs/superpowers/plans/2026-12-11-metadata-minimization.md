# Metadata Minimization on Free Firebase — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The server stores only sealed blobs per recipient uid, can't list users, and keeps no presence/last-seen/push-token/created-at data, while real users chat on free Firebase.

**Architecture:** A new `SealedInboxRelayService` implements the existing `RelayService` interface on top of a small `InboxStore` (Firebase or in-memory). It seals every envelope (messages *and* signals) with an authenticated sealed-sender box, so the rest of the app is unchanged. The directory drops listing, `lastSeen` and `fcmToken`. Realtime presence/typing stop using RTDB paths and use the relay signals that already exist.

**Tech Stack:** Flutter/Dart 3.11, `cryptography` (X25519, HKDF-SHA256, AES-256-GCM), `firebase_database`, `firebase_auth`, Drift, `flutter_test`.

**Spec:** `docs/superpowers/specs/2026-12-09-metadata-minimization-design.md`

## Global Constraints

- Backend: Firebase Spark (free). No Cloud Functions, no new paid services.
- Stored inbox record: exactly `{ "c": <sealed string>, "x": <expiresAt ms> }` at `/inbox/{recipientUid}/{pushId}`.
- Max inbox TTL 47h (rule cap 48h). Typing/presence signal TTL 2 minutes.
- `c` length ≤ 65536.
- Directory record: exactly `{ accountId, username, publicIdentityKey }`.
- No plaintext sender username, sender uid or sender public key on the server.
- HKDF info strings: `nest-seal-v1-sender`, `nest-seal-v1-body`.
- Existing error codes reused: `DECRYPT_FAILED`, `MISSING_SENDER_KEY`.
- All work in `E:\ourPlace\chatbox` unless a path says otherwise. Run tests from `chatbox/`.
- **Commits only when the owner has asked for them.** Commit steps below mean "stage and commit if commits are authorized, otherwise leave staged".
- **Deploying rules needs the owner's explicit yes** (Task 6).

## Review Focus

1. **Forged sender:** a signed-in user seals a blob whose inner `sender_id` is someone else. Expected: dropped and removed, never shown (Task 3 test `forged sender claim is dropped`).
2. **Sender's directory key changed (reinstall):** an old blob sealed with the previous key. Expected: dropped as unverifiable, no crash (Task 3 test `stale sender key is dropped`).
3. **Garbage in inbox** (non-JSON `c`, missing `x`, old-format records with `senderUsername`). Expected: skipped and removed, other records still delivered (Task 3 test `malformed and legacy records are skipped`).
4. **Recipient not in directory / no key.** Expected: `enqueueMessage` throws `SecurityException(MISSING_SENDER_KEY…)`-style failure so the message is marked failed, not "sent" (Task 3 test `unknown recipient fails closed`).
5. **Exact-only search with a partial name** (`"ali"` for `@alice`). Expected: no result, no listing call (Task 4 test `partial username finds nothing`).

---

### Task 1: Sealed-sender box

**Files:**
- Create: `lib/core/utils/sealed_box.dart`
- Modify: `lib/services/encryption_service.dart` (interface + `StandardE2EEEncryptionService` + `NoOpEncryptionService`)
- Test: `test/sealed_box_test.dart`

**Interfaces:**
- Produces:
  - `typedef OpenedSeal = ({String senderPublicKey, String plaintext});`
  - `SealedBox.seal({required String plaintext, required SimpleKeyPair senderIdentity, required String recipientPublicKey}) → Future<String>`
  - `SealedBox.open({required String sealed, required SimpleKeyPair recipientIdentity}) → Future<OpenedSeal>` (throws `SecurityException(code: 'DECRYPT_FAILED')`)
  - `EncryptionService.seal(String plaintext, String recipientPublicKey) → Future<String>`
  - `EncryptionService.open(String sealed) → Future<OpenedSeal>`

- [ ] **Step 1: Write the failing tests** in `test/sealed_box_test.dart`:
  - `seal then open returns plaintext and sender public key`: A seals `"hello"` to B; B opens → `plaintext == 'hello'`, `senderPublicKey == A's encoded public key`.
  - `sealed string reveals nothing`: the sealed string does not contain `"hello"` nor A's public key base64; `jsonDecode(sealed).keys` equals `{'v','epk','n1','c1','n2','c2'}`.
  - `third party cannot open`: C opening B's blob throws `SecurityException` with `code == 'DECRYPT_FAILED'`.
  - `tampered body fails`: flip one char of `c2` → `DECRYPT_FAILED`.
  - `two seals of same text differ`: fresh ephemeral key each time.
- [ ] **Step 2: Run** `flutter test test/sealed_box_test.dart` → FAIL (`sealed_box.dart` missing).
- [ ] **Step 3: Implement `SealedBox`** with existing `CryptoKeyUtils` helpers (`generateX25519KeyPair`, `computeSharedSecret`, `deriveMessageKey`, `encryptAesGcm`/`decryptAesGcm`, `encodePublicKey`, `decodePublicKey`):

```
seal:
  e  = new X25519 keypair
  d1 = DH(e, R)                       ; R = recipient identity public key
  k1 = HKDF(d1, info="nest-seal-v1-sender")
  c1 = AESGCM(k1, n1, senderIdentity.publicKey base64)
  d2 = DH(senderIdentity, R)
  k2 = HKDF(d1 || d2, info="nest-seal-v1-body")
  c2 = AESGCM(k2, n2, plaintext)
  return jsonEncode({v:1, epk:b64(e.pub), n1, c1, n2, c2})   ; ciphertext+mac per existing encoding
open:
  d1 = DH(recipientIdentity, epk); k1 -> senderPub = dec(c1)
  d2 = DH(recipientIdentity, senderPub); k2 = HKDF(d1||d2) -> plaintext = dec(c2)
  any failure -> SecurityException('…', code: 'DECRYPT_FAILED')
```

  Body decrypts only if the sender holds the private key for `senderPub`. That is the sender authentication.
- [ ] **Step 4: Add `seal`/`open` to `EncryptionService`.** `StandardE2EEEncryptionService` uses its loaded `_cachedKeyPair` and throws `SecurityException(code: 'KEYS_NOT_LOADED')` if null. `NoOpEncryptionService.seal` returns `jsonEncode({'noop': plaintext})`, and `open` returns `(senderPublicKey: '', plaintext: …)`.
- [ ] **Step 5: Run** `flutter test test/sealed_box_test.dart` → PASS. Then `flutter analyze` → no new issues.
- [ ] **Step 6: Commit** `feat: add authenticated sealed-sender box`.

---

### Task 2: Inbox store

**Files:**
- Create: `lib/services/inbox_store.dart`
- Test: `test/inbox_store_test.dart`

**Interfaces:**
- Produces:
  - `class InboxRecord { final String pushId; final String sealed; final DateTime expiresAt; }`
  - `abstract class InboxStore { Future<String> put(String uid, String sealed, DateTime expiresAt); Future<List<InboxRecord>> list(String uid); Stream<void> changes(String uid); Future<void> remove(String uid, String pushId); }`
  - `class InMemoryInboxStore implements InboxStore`, plus `@visibleForTesting Map<String, Map<String, Object?>> rawRecords(String uid)` that returns exactly what would be stored (`{'c':…, 'x':…}` per pushId).
  - `class FirebaseInboxStore implements InboxStore`. It writes `{'c': sealed, 'x': expiresAt.ms}` via `ref('inbox/$uid').push()` and reads with `ref('inbox/$uid').get()`. `changes` is `onChildAdded` mapped to `void`. Records that can't be parsed are returned with `sealed: ''`, so the caller removes them.

- [ ] **Step 1: Write failing tests** (in-memory only):
  - `put/list/remove round trip`: `list` returns the record, and it's gone after `remove`.
  - `raw record has only c and x`: `rawRecords(uid).values.single.keys` equals `{'c','x'}`.
  - `changes emits on put`: `expectLater(store.changes('u1'), emits(anything))`, then put.
  - `stores are per uid`: a put for `u1` doesn't show up in `list('u2')`.
- [ ] **Step 2: Run** `flutter test test/inbox_store_test.dart` → FAIL.
- [ ] **Step 3: Implement** both stores. Use the Firebase database instance pattern from `ServerConnectionService._defaultDatabase()`.
- [ ] **Step 4: Run** → PASS. `flutter analyze` is clean.
- [ ] **Step 5: Commit** `feat: add inbox store abstraction`.

---

### Task 3: SealedInboxRelayService

**Files:**
- Create: `lib/services/sealed_inbox_relay_service.dart`
- Test: `test/sealed_inbox_relay_test.dart`

**Interfaces:**
- Consumes: `EncryptionService.seal/open` (Task 1), `InboxStore` (Task 2), `UserDirectoryService.lookupProfile` (exists), `EphemeralRelayEnvelope.toJson/fromJson` (exists).
- Produces: `class SealedInboxRelayService implements RelayService`, built as `SealedInboxRelayService({required InboxStore store, required EncryptionService encryption, required UserDirectoryService directory})`.

Behaviour:
- `enqueueMessage(env)`: skip if expired. Look up `lookupProfile(env.recipientId)`. A null profile, or an empty `accountId` or key, throws `SecurityException('Recipient not found', code: 'MISSING_SENDER_KEY')`. Take the inner JSON from `env.toJson()` minus `pushId`, `senderUid`, `recipientUid`. `expiresAt` is the smallest of `env.expiresAt`, now+47h, and (for typing/presence signals) now+2min. Then `store.put(profile.accountId, await encryption.seal(innerJson, profile.publicIdentityKey), expiresAt)`.
- `fetchPendingMessages(recipientId)`: get own uid from `lookupProfile(recipientId).accountId`, then `store.list(uid)`. For each record:
  - remove it if expired, or if `sealed` is empty or doesn't open;
  - otherwise build the inner envelope, look up `lookupProfile(inner.senderId)`, and remove and skip it unless the directory key equals the opened `senderPublicKey`;
  - otherwise return `EphemeralRelayEnvelope.fromJson(inner + {'_pushId': pushId})`.
  Sort by timestamp. Remember `messageId → pushId`.
- `watchPendingMessages(recipientId)`: on each `store.changes(uid)` event, plus once on listen, emit `await fetchPendingMessages(recipientId)`.
- `acknowledgeAndPurge(messageId, {recipientId, pushId})`: remove by `pushId ?? remembered[messageId]`. Return false if neither is known.
- `getPendingQueueCount` = `(await store.list(uid)).length`. `purgeExpiredMessages` returns 0, because a client can't list other users' inboxes; expired items are removed on read.

- [ ] **Step 1: Write failing tests.** Each simulated phone has its own `StandardE2EEEncryptionService` with in-memory secure storage, as in `test/private_messaging_test.dart`. They share one `InMemoryInboxStore` and one `InMemoryUserDirectoryService`. A, B and C publish profiles with their keys.
  - `A to B round trip`: B's fetch returns one envelope with `senderId == '@usera'` and the original `ciphertextPayload`.
  - `server record has no sender identifiers`: `jsonEncode(store.rawRecords(bUid))` doesn't contain `@usera`, `usera`, A's accountId or A's public key.
  - `signals are sealed too`: `EphemeralRelayEnvelope.typing(...)` stores as `{c,x}` with `x` ≤ now+2min+1s.
  - `message ttl is clamped to 47h`.
  - `forged sender claim is dropped`: C seals to B an inner envelope with `sender_id: '@usera'`. B's fetch is empty and the record is removed.
  - `stale sender key is dropped`: A re-publishes a new key after sealing. B's fetch is empty and nothing throws.
  - `malformed and legacy records are skipped`: put a raw `{'senderUsername': '@x', 'ciphertext': 'y'}` and a non-JSON `c` next to one valid record. Fetch returns only the valid one, and both bad records are removed.
  - `unknown recipient fails closed`: enqueue to `@nobody` throws `SecurityException`.
  - `ack removes record`: after `acknowledgeAndPurge(id, recipientId: '@userb')`, the count is 0.
  - `watch emits on new message`.
- [ ] **Step 2: Run** `flutter test test/sealed_inbox_relay_test.dart` → FAIL.
- [ ] **Step 3: Implement** the service.
- [ ] **Step 4: Run** → PASS. `flutter analyze` is clean.
- [ ] **Step 5: Commit** `feat: sealed inbox relay service`.

---

### Task 4: Wire the relay into the app; exact-only directory

**Files:**
- Modify: `lib/services/relay_service.dart:180-240`. Both production branches currently create `FirebaseRelayService()`. Use `SealedInboxRelayService(store: FirebaseInboxStore(), encryption: StandardE2EEEncryptionService.instance, directory: DefaultUserDirectoryService())` instead.
- Delete: `lib/services/firebase_relay_service.dart`
- Modify: `lib/services/sync_service.dart:146-180`. Delete `_startInboxChildListener` and its call. `watchPendingMessages` now covers `/inbox`.
- Modify: `lib/services/user_directory_service.dart`:
  - `DirectoryProfile` loses `fcmToken` and `lastSeen`.
  - `UserDirectoryService` loses `searchUsers`, `browseUsers`, `updateFcmToken` and `updateLastSeen`, and all three implementations follow.
  - `FirebaseUserDirectoryService.publishProfile` writes exactly the three fields.
  - Remove the `/users/.../profile` fallbacks in lookups, the `/presence` write and the prefix-search cache.
- Modify: `lib/screens/discover/discover_users_screen.dart:60-80`. Remove the browse list. A submitted query does `lookupProfile(query)` and shows 0 or 1 result. The empty state says "Type someone's exact @username".
- Modify: `lib/screens/inbox/inbox_screen.dart:255-265`: `searchUsers(clean)` becomes `lookupProfile(clean)`.
- Modify: `lib/services/auth_service.dart`:
  - remove the `/users/{uid}/profile` writes (around lines 414 and 751) and every `/recovery` write (`_publishRecoveryVerifier` and its callers, around lines 450, 776 and 930);
  - the reinstall restore (around line 649) reads `publicIdentityKey` from `_directory.lookupProfile(normalized)` instead of `/users`;
  - drop `lastSeen:` from the `DirectoryProfile(...)` calls.
- Modify tests that use removed members:
  - `test/private_messaging_test.dart`: switch to `SealedInboxRelayService` per phone with a shared `InMemoryInboxStore`, and replace `searchUsers('userb')` with `lookupProfile('@userb')`. The step-3 assertion `wire.ciphertextPayload` becomes "raw store record has no plaintext and no `@usera`".
  - `test/scale_10k_integration_test.dart:80-100`: the prefix-search tests become exact-lookup tests.
  - `test/multi_device_trial_test.dart` and `test/widget_test.dart`: drop `lastSeen:` and `fcmToken:` arguments.

- [ ] **Step 1: Write failing tests** in `test/sealed_inbox_relay_test.dart` (directory group):
  - `partial username finds nothing`: `lookupProfile('ali')` is null when only `@alice` exists.
  - `published profile has exactly three fields`: `InMemoryUserDirectoryService` stored JSON keys equal `{'accountId','username','publicIdentityKey'}`.
- [ ] **Step 2: Run** `flutter test` → FAIL (compile errors from removed members are expected).
- [ ] **Step 3: Make the source changes** listed above.
- [ ] **Step 4: Update the tests** listed above.
- [ ] **Step 5: Run** `flutter test` → all pass. `flutter analyze` → 0 issues. Run `grep -rn "browseUsers\|searchUsers\|updateFcmToken\|updateLastSeen\|ref('users')\|ref('recovery')\|ref('relays')" lib` → no hits.
- [ ] **Step 6: Commit** `feat: route all traffic through sealed inbox; exact-only directory`.

---

### Task 5: Presence and typing via sealed signals only

**Files:**
- Modify: `lib/services/realtime_service.dart`:
  - delete the RTDB branches: the `.info/connected` and `/presence` writes (≈125-150 and 455-475), the `/typing` listener and writes (≈229-253 and 290-335), and the `/presence/{partnerUid}` listener (≈388-420);
  - keep the existing relay-signal branches (`EphemeralRelayEnvelope.typing` / `.presence`);
  - presence broadcast on foreground/background goes only to partners from `LocalConversationRepository().getConversations(currentUserId:)`.
- Test: `test/widget_test.dart`, the existing realtime group.

- [ ] **Step 1: Add the failing test** `presence goes only to conversation partners`. With one conversation (A↔B), A going online enqueues a presence envelope for `@userb` and none for `@userc`. Use the in-memory relay's queues.
- [ ] **Step 2: Run** `flutter test --plain-name "presence goes only"` → FAIL.
- [ ] **Step 3: Make the changes** above.
- [ ] **Step 4: Run** `flutter test` → all pass. `grep -rn "ref('presence')\|ref('typing')" lib` → no hits.
- [ ] **Step 5: Commit** `feat: presence and typing travel as sealed signals only`.

---

### Task 6: Rules, connection message, deploy

**Files:**
- Modify: `E:\ourPlace\firebase_security_rules.json` (replace the whole file)
- Modify: `lib/services/server_connection_service.dart:66-73`

- [ ] **Step 1: Replace the rules** with:

```json
{
  "rules": {
    "usernames": {
      "$username": {
        ".read": "auth != null",
        ".write": "auth != null && !data.exists() && newData.val() == auth.uid && auth.token.email == $username + '@nest.invalid'",
        ".validate": "newData.isString() && newData.val() == auth.uid && $username.length >= 3 && $username.length <= 20"
      }
    },
    "directory": {
      "$username": {
        ".read": "auth != null",
        ".write": "auth != null && (!data.exists() || data.child('accountId').val() == auth.uid) && (!newData.exists() || (newData.child('accountId').val() == auth.uid && root.child('usernames').child($username.replace('@', '').replace('_', '')).val() == auth.uid))",
        ".validate": "newData.hasChildren(['accountId', 'username', 'publicIdentityKey']) && newData.child('username').isString() && newData.child('publicIdentityKey').isString()",
        "accountId": { ".validate": true },
        "username": { ".validate": true },
        "publicIdentityKey": { ".validate": "newData.val().length <= 128" },
        "$other": { ".validate": false }
      }
    },
    "inbox": {
      "$uid": {
        ".read": "auth != null && auth.uid == $uid",
        "$pushId": {
          ".write": "auth != null && ((!data.exists() && newData.exists()) || (!newData.exists() && data.exists() && auth.uid == $uid))",
          ".validate": "newData.hasChildren(['c', 'x']) && newData.child('c').isString() && newData.child('c').val().length <= 65536 && newData.child('x').isNumber() && newData.child('x').val() > now && newData.child('x').val() <= now + 172800000",
          "c": { ".validate": true },
          "x": { ".validate": true },
          "$other": { ".validate": false }
        }
      }
    }
  }
}
```

  Before finalizing the `directory` write rule, check how `FirebaseUserDirectoryService` sanitizes the directory key (`_sanitizeKey`/`HashUtils`). The `.replace(...)` chain must turn the directory key into the `/usernames` key. Adjust it to match, and note what you changed in the task report.
- [ ] **Step 2: Validate** without deploying: `cd E:\ourPlace` then `firebase deploy --only database --dry-run --project ourplace-chat`. Expected: "rules syntax … is valid".
- [ ] **Step 3: Update the connection messages.** With `authConfigurationMissing` set, the text is `"Server sign-in isn't enabled for this project yet. You can use the app on this phone, but you can't reach other people until it is."` The `rtdbConnected && !authenticated` text is `"Connected to the server, but not signed in. Sign out and sign in again."` Neither mentions WiFi. Update any test that asserts the old strings (`grep -rn "over WiFi" test`).
- [ ] **Step 4: Run** `flutter test` → all pass. `flutter analyze` → 0 issues.
- [ ] **Step 5: Ask the owner** before deploying. On yes: `firebase deploy --only database --project ourplace-chat`. Then verify that unauthenticated `curl …/directory.json?shallow=true` and `…/inbox.json?shallow=true` both return 401.
- [ ] **Step 6: Commit** `feat: minimal-metadata database rules`.
