# Metadata Minimization on Free Firebase — Design

Date: 2026-12-09
Status: approved by owner (chat, 2026-12-09)

## Intent

Nest is a privacy-first chat app: "the phones own the conversation, the server
only helps the phones communicate." The owner wants the server to know as little
about users as possible, and the backend must stay a **free, managed** service
(no self-hosted server, no paid Firebase Blaze plan). Real users must be able to
test the app end-to-end.

## Goals

1. Real users can register, find each other by exact `@username`, and exchange
   E2EE messages through the free Firebase project `ourplace-chat`.
2. The server cannot tell **who sent** a message (sealed sender).
3. Nobody can **list** users; lookup only by exact username.
4. The server stores **no online/last-seen status, no push tokens, no
   account-creation times** beyond what Firebase Auth itself keeps.
5. Typing, presence, receipts and "luv" signals travel phone-to-phone,
   encrypted, the same way as messages.

## Non-goals

- Leaving Firebase or running our own server (owner chose free managed).
- Background push notifications while the app is closed (needs Cloud
  Functions = Blaze). Accepted: messages arrive when the app is opened.
- Recovery-key password reset from a **new** phone (needs Cloud Functions).
  Same-phone reset keeps working locally.
- Migrating old-format messages or old local-only (`acc_…`) accounts.
- Hiding IP addresses / timing from Google. Not possible on any managed stack.

## Anti-goals (failure even if it "works")

- Any plaintext identifier of the sender stored on the server next to a message
  (sender username, sender uid, or sender public key).
- A rule that lets a signed-in user enumerate `/directory`, `/usernames`,
  `/users`, or anyone else's `/inbox`.
- Asking a user for a real email, phone number or name.

## Constraints

- Firebase Spark (free) plan: Realtime Database + Auth only; no Cloud Functions.
- Firebase Auth Email/Password with synthetic `<name>@nest.invalid` addresses
  (`LocalAuthService.toSyntheticEmail`). Owner must enable the provider in the
  console; it currently returns `CONFIGURATION_NOT_FOUND`.
- Existing crypto: X25519 + HKDF-SHA256 + AES-256-GCM
  (`StandardE2EEEncryptionService`, `CryptoKeyUtils`).
- `RelayService` and `UserDirectoryService` are interfaces with in-memory test
  implementations; tests must keep passing (currently 215).

## Approaches considered

| Approach | Trade-off | Decision |
|---|---|---|
| Firebase + sign-in (synthetic email) + metadata fixes | Google keeps a minimal auth record (uid, fake email, password hash, sign-in times); free; least work | **Chosen** |
| Firebase without Auth, Cloud Functions verify key signatures | No auth record, but needs Blaze and loses live listeners | Rejected: not free |
| Supabase | Same class of metadata as Firebase, plus a migration | Rejected: no privacy gain |
| Own Dart relay on a VPS | Best control, ~$5/mo, owner runs it | Rejected: owner wants free managed |
| SimpleX / Session / Matrix | No Flutter SDK (SimpleX/Session); Matrix stores more | Rejected |

## Design

### 1. Sign-in (unchanged code path)

Owner enables Email/Password in the Firebase console. Existing registration
and login (including the local→Firebase upgrade in `login`) then produce a real
Firebase uid. No code change required beyond what the sections below touch.

### 2. Single sealed inbox per user

- **Path:** `/inbox/{recipientUid}/{pushId}`. `/relays` is retired entirely
  (rules deny it; client code stops reading/writing it).
- **Stored record:** only `{ c: <sealed ciphertext string>, x: <expiresAt ms> }`.
  No id, type, sender, recipient or timestamp in clear (the push key already
  encodes server time; that is unavoidable).
- **Sealing (sender side):**
  1. Build the existing inner envelope (message / receipt / typing / presence /
     luv / love-share, with `senderId`, `recipientId`, `id`, `type`, timestamp)
     and encrypt its body with the existing identity-key E2EE (sender identity
     key × recipient identity key) as today.
  2. Wrap that whole inner envelope JSON (which includes `sender_pub` and the
     sender username) in an **outer layer**: fresh ephemeral X25519 keypair ×
     recipient identity public key → HKDF (info `nest_seal_v1`) → AES-256-GCM.
     Outer blob = `{v:1, epk, nonce, ct, mac}` serialized → field `c`.
- **Opening (recipient side):** decrypt outer with own identity private key →
  inner envelope → look up the claimed sender's public key in the directory by
  exact username → decrypt inner. Inner decryption only succeeds if the sender
  really holds that identity key, so the sender is authenticated end-to-end
  even though the server never sees them. Fail closed on any mismatch
  (`DECRYPT_FAILED` / `MISSING_SENDER_KEY`, existing codes).
- **Recipient uid** is resolved from the directory entry (`accountId`) by exact
  username before sending.
- **Receiving:** keep the live `onChildAdded` listener on `/inbox/{myUid}` in
  `sync_service.dart`; `fetchPendingMessages` reads `/inbox/{myUid}` once.
  ACK = remove `/inbox/{myUid}/{pushId}` (existing pushId-in-ACK flow).
- **Signals:** typing, presence ("online now" / "went away"), delivery/read
  receipts and luv bursts are sealed inbox entries with a short expiry
  (e.g. 2 minutes for typing/presence). Presence is sent only to partners the
  user has an open conversation with, on app foreground/background. Nothing is
  written to `/presence` or `/typing`.

### 3. Directory: exact lookup only

- `/directory/{username}` = `{ accountId, username, publicIdentityKey }` only.
  Drop `lastSeen` and `fcmToken`.
- `/usernames/{name}` = uid claim (unchanged write rule).
- Reads allowed **per child** to signed-in users; no read at `/directory`,
  `/usernames` or `/users` level, and remove `.indexOn` — so listing/querying
  is denied.
- Remove `browseUsers` and the browse list in `DiscoverUsersScreen`; keep exact
  username search (inbox search + discover search box), which calls
  `lookupProfile`. Prefix search over the directory is also removed (it needs
  a query = listing).
- `/users/{uid}/profile` (has `createdAt`) and `/users/{uid}/private/fcm`:
  stop writing; remove from rules. If any reader still needs uid→key, use
  `/directory`.
- `/recovery/{uid}`: stop writing (only the paid reset function read it);
  remove from rules.

### 4. Security rules (target shape)

- `inbox/$uid`: `.read` only `auth.uid == $uid` (fixes today's bug where the
  owner cannot `get()` their own inbox list). `$pushId` `.write`: create if
  `auth != null && !data.exists()` with `c` string ≤ 65536 and
  `now < x <= now + 48h`; delete only by `auth.uid == $uid`. `$other: false`.
- `directory/$username`: `.read: auth != null`; write rule as today minus
  `lastSeen`; validate exactly the three fields.
- `usernames/$name`: `.read: auth != null` at child level only; write as today.
- Everything else (`relays`, `presence`, `typing`, `users`, `recovery`):
  absent → denied.

### 5. Server connection pill

`ServerConnectionService` messages stop mentioning WiFi when the problem is
sign-in. "Auth Required" text tells the user server sign-in is unavailable,
not that they are offline.

## Known risks / accepted costs

- **Spam:** any signed-in user can drop sealed blobs into any inbox (no
  server-side rate limit on free plan). Capped by size and 48h expiry.
  Recipient drops anything that fails to open.
- **Media:** `FirebaseMediaRelayService` uses Firebase Storage
  (`ephemeral_media`). New Storage buckets may require Blaze — unverified for
  this project. Out of scope; flag if media fails in testing.
- **Old clients / old data:** old-format `/inbox` and `/relays` entries are
  ignored and expire. The 6 existing directory users must sign in again (their
  directory rows are rewritten without `lastSeen` on next login).

## Left to the builder

- Exact signal expiry values; where the seal/open helpers live (suggested:
  `EncryptionService.seal/open` + `CryptoKeyUtils`).
- Whether `EphemeralRelayEnvelope` gains `toSealedInner/fromSealedInner` or a
  new small model.
- Updating in-memory relay/directory test doubles to mirror the new
  behaviour (no listing, sealed blobs), and adding tests:
  - server record contains no sender username/uid/public key;
  - listing `/directory` style calls return nothing;
  - tampered sender claim fails to open.
- Deploying rules after the client change (owner confirms before deploy).
