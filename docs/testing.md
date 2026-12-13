# Testing Inventory, Types & Timeline (`ourPlace` / `chatbox`)

Last verified: **2026-12-07** (`flutter analyze --no-pub`: **No issues found!**, `flutter test --no-pub`: **215 / 215 passed**, 0 failed, 0 skipped)

---

## Summary

| Suite / Type | Where | Files | Count Breakdown | Latest Verified Status |
| :--- | :--- | :---: | :--- | :--- |
| **Flutter Automated Test Suite** | [`chatbox/test/`](../chatbox/test) | 8 | **215** tests (`160` unit/integration `test` + `55` UI `testWidgets`) | Passed (**215 / 215**) on `2026-12-07` |
| **Node.js Simulated Load Test** | [`load_tests/load_test.js`](../load_tests/load_test.js) | 1 | **1** script (2 batches: `1,000` & `10,000` simulated clients) | Not executed in this session (uses `MockRealtimeDatabase`) |
| **Static Analysis (`flutter analyze`)** | [`chatbox/`](chatbox) | Full package | Whole Dart/Flutter package | Passed (**0 issues**) on `2026-12-07` |
| **Live Firebase Endpoint & CLI Checks** | `ourplace-chat` (REST & CLI) | Live project | RTDB paths + Identity Toolkit Auth + Android App config | Verified (`2026-12-05`, `2026-12-07`): RTDB `/directory.json` `200`; Auth `400 CONFIGURATION_NOT_FOUND` |

---

## 1. What Kinds of Tests We Have Done

### 1.1 Unit & Domain Model Tests
- **Purpose:** Verify pure Dart models, state machines, input normalization, cryptographic key utilities, rate limiting, and service logic in isolation without Flutter widgets.
- **What is covered:** Username sanitization & zero-PII synthetic emails (`HashUtils`, `LocalAuthService.toSyntheticEmail`), `Conversation` & `ChatMessage` reactions/status transitions, `LoveNote` & `LoveConnection` models, `LoveCodeSession` / `SharedConversationBundle`, `UserPresence`, `NotificationSettings`, `MediaAttachment`, `AccessThrottlingService`, `CoupleFeaturesService` milestone math, and `ServerConnectionService` mode transitions (`testing`, `offline`, `localOnly`, `connected`).

### 1.2 Widget & UI Interaction Tests (`55` `testWidgets` cases)
- **Purpose:** Pump real Flutter screens and widgets in a headless widget test harness (`WidgetTester`), simulate taps, text entry, swipes, dialogs, and lifecycle changes, and assert UI output and navigation guards.
- **Screens & widgets covered:** `AuthGate`, `AuthScreen`, `AppLockScreen`, `InboxScreen` (including per-user isolation, delete-chat confirmation/swipe, remote search, and `server_connection_pill` diagnostic dialog), `ChatScreen`, `ProfileScreen` (Love Connection card, privacy toggles, notifications, and Server Connection diagnostic card), `LoveCodeSheet`, `ClaimLoveCodeDialog`, `MessageBubble`, `MessageReactionPicker`, `FloatingHeartsOverlay`, `SharedMemoriesScreen`, `CoupleMilestonesScreen`, `LoveNotesScreen`, `TopNotificationBanner`, and `InAppNotificationOverlay`.

### 1.3 Local Persistence & Drift SQLite Schema Migration Tests
- **Purpose:** Test on-device SQLite CRUD, migrations, and cross-user isolation using ephemeral in-memory Drift databases (`AppDatabase(NativeDatabase.memory())`).
- **What is covered:** Schema migrations across **v1–v6**, `UserAccount` CRUD & transactional `replaceAccountId` cloud upgrade, per-user conversation/message filtering & deletion, `SecurityLogs` persistence, `LoveConnections` & `LoveNotes` tables, imported conversation deduplication, and full simulated app-restart persistence using shared `AppDatabase` + `InMemorySecureStorageService`.

### 1.4 Security, Authentication & End-to-End Encryption (E2EE) Tests
- **Purpose:** Validate zero-knowledge security invariants, session persistence/lockout behavior, and cryptographic correctness.
- **What is covered:**
  - **Cryptographic Primitives:** X25519 keypair generation/encoding, HKDF-SHA256 key derivation, AES-256-GCM AEAD text encryption (`EncryptedPayload`) and binary media encryption, and `RecoveryKeyUtils` 12-word BIP-39 style mnemonics.
  - **Fail-Closed E2EE ([fail_closed_encryption_test.dart](../chatbox/test/security/fail_closed_encryption_test.dart)):** Confirms `LocalChatRepository.sendMessage` throws `SecurityException` and marks the message `failed` (never sending plaintext) if the recipient public key is missing.
  - **Challenge-Response & App Lock ([auth_gate_session_test.dart](../chatbox/test/auth/auth_gate_session_test.dart) & [widget_test.dart](../chatbox/test/widget_test.dart)):** Mutual HMAC-SHA256 challenge-response protocol (`AuthSecurityService`), failed-attempt throttling/lockout persistence, passcode & biometric settings, session restore on restart, brief backgrounding grace period, and long background lock -> `AppLockScreen` -> `signOut`.

### 1.5 Messaging, Sync, Media & Multi-User Integration Tests
- **Purpose:** Exercise multi-component end-to-end flows across repositories, encryption, relay queues, sync reconciliation, and local storage (using in-memory relay/directory doubles so tests are deterministic and offline-safe).
- **What is covered:**
  - **Ephemeral Relay & Sync:** Alice -> Relay -> Bob E2EE messaging, delivery ACK & relay purge, offline queueing, failed-message retry, delivery/read receipts, and typing/presence stealth toggles.
  - **Multi-User & Multi-Device ([private_messaging_test.dart](../chatbox/test/private_messaging_test.dart), [multi_device_trial_test.dart](../chatbox/test/multi_device_trial_test.dart)):** 3-user private messaging isolation across shared devices/restarts, Love Connection public-key resolution across separate devices, reactive inbound relay ingestion, and multi-peer messaging (`@bob`, `@charlie`, `@dana`).
  - **Media & Couples Flows:** Encrypted media upload/download/sandbox storage/purge (`MediaEncryptionService`, `MediaStorageService`, `InMemoryMediaRelayService`), 1-to-1 `LoveConnectionService` handshake & unlink chat preservation, and `ConversationSharingService` one-time Love Code sharing with replay protection.

### 1.6 Notification & Background Handler Tests
- **Purpose:** Verify discreet lock-screen privacy, high-contrast in-app notification banners, and safe execution of FCM background wakeup handlers.
- **What is covered:** `DefaultNotificationService` settings & discreet mode masking, `InAppNotificationOverlay` / `TopNotificationBanner` contrast tokens, and `firebaseMessagingBackgroundHandler` execution without unhandled exceptions ([conversation_sharing_and_notifications_test.dart](../chatbox/test/conversation_sharing_and_notifications_test.dart)).

### 1.7 Scale & Concurrency Simulation / Load Tests
- **Purpose:** Benchmark directory indexing, 3-character prefix search, TTL expiration, and concurrent inbox push/ACK throughput under high user counts.
- **What is covered:**
  - **Flutter Scale Integration ([scale_10k_integration_test.dart](../chatbox/test/scale_10k_integration_test.dart)):** Directory seeding, 3-char prefix search, TTL purge, and 1,000-client concurrency simulation.
  - **Node.js Load Test ([load_tests/load_test.js](../load_tests/load_test.js)):** Simulates 1,000 clients (`batchSize: 100`) and 10,000 clients (`batchSize: 500`) against `MockRealtimeDatabase` measuring p50/p90/p95/p99/Max latencies (currently unexecuted in these sessions).

### 1.8 Static Analysis & Live Backend Probes
- **Static Analysis:** `flutter analyze --no-pub` across the whole `chatbox` package to catch type errors, missing imports, invalid `const` usage, and lints.
- **Live Firebase Endpoint & CLI Checks:** Direct HTTPS `Invoke-WebRequest` probes and `firebase` CLI inspection against `ourplace-chat` (`Identity Toolkit` REST endpoints, RTDB `.json` endpoints, `firebase database:get`, `firebase apps:sdkconfig`, `firebase apps:android:sha:list`, `firebase auth:export`) to diagnose real server connectivity.

---

## 2. Where & How Many Tests Exist

### 2.1 Flutter Test Suite (`chatbox/test/` — 215 Tests across 8 Files)

| Test File | Unit/Int (`test`) | Widget (`testWidgets`) | Total | Git Status | Last Modified (`+0600`) | Focus Area |
| :--- | :---: | :---: | :---: | :--- | :--- | :--- |
| [`chatbox/test/widget_test.dart`](../chatbox/test/widget_test.dart) | 132 | 50 | **182** | Modified | `2026-12-05 20:35:48` | Core models, Drift SQLite (v1–v6), crypto, relay, sync, presence, notifications, media, Love Connection, Love Codes, couples features, inbox/auth UI |
| [`chatbox/test/multi_device_trial_test.dart`](../chatbox/test/multi_device_trial_test.dart) | 7 | 0 | **7** | Modified | `2026-12-05 20:04:31` | Multi-device key resolution, inbound relay ingestion, multi-user messaging (`@bob`, `@charlie`, `@dana`), username tracking |
| [`chatbox/test/scale_10k_integration_test.dart`](../chatbox/test/scale_10k_integration_test.dart) | 7 | 0 | **7** | Tracked | `2026-12-03 12:42:55` | 10k-user directory indexing, prefix search, ephemeral inbox TTL & ACK, 1,000-client simulated concurrency |
| [`chatbox/test/conversation_sharing_and_notifications_test.dart`](../chatbox/test/conversation_sharing_and_notifications_test.dart) | 5 | 0 | **5** | Tracked | `2026-12-03 12:42:55` | Imported shared conversation visibility, OS-level tray alerts, `firebaseMessagingBackgroundHandler` |
| [`chatbox/test/auth/auth_gate_session_test.dart`](../chatbox/test/auth/auth_gate_session_test.dart) | 2 | 3 | **5** | Modified | `2026-12-05 20:03:51` | Fresh launch auth screen, session persistence across restarts, lockout persistence, short vs. long background window lock (`AppLockScreen` -> `signOut`) |
| [`chatbox/test/server_connection_test.dart`](../chatbox/test/server_connection_test.dart) | 3 | 2 | **5** | Untracked (new) | `2026-12-07 13:00:30` | `ServerConnectionService` modes (`testing`, `offline`, `localOnly`, `connected`), `InboxScreen` server pill/dialog, `ProfileScreen` Server Connection card, `LocalDatabase.replaceAccountId` |
| [`chatbox/test/private_messaging_test.dart`](../chatbox/test/private_messaging_test.dart) | 3 | 0 | **3** | Untracked (new) | `2026-12-05 20:09:45` | 3-user private messaging isolation, app restart persistence, session restore |
| [`chatbox/test/security/fail_closed_encryption_test.dart`](../chatbox/test/security/fail_closed_encryption_test.dart) | 1 | 0 | **1** | Tracked | `2026-09-24 20:10:17` | Fail-closed E2EE guarantee when recipient public key is missing |
| **Total** | **160** | **55** | **215** | — | — | **All 8 `.dart` test files under `chatbox/test/`** |

### 2.2 Group-by-Group Breakdown

#### [`chatbox/test/widget_test.dart`](../chatbox/test/widget_test.dart) (182 tests across 59 groups)

| Group | Tests |
| :--- | :---: |
| Cryptographic Hashing and Username Utilities Tests | 5 |
| LocalDatabase Account & Message Tests | 4 |
| Conversation Model & Repository Tests | 5 |
| AuthService & AuthRepository Tests | 1 |
| ChatRepository Layer Tests | 1 |
| Inbox & Multi-Conversation UI Tests | 10 |
| AuthScreen & AuthGate UI Tests | 2 |
| ChatScreen UI & Interaction Tests | 1 |
| AppLockService & SecureStorage Tests | 3 |
| App Lock UI & Screen Widget Tests | 8 |
| Phase 9: RecoveryKeyUtils Mnemonic Tests | 3 |
| Phase 9: AccessThrottlingService & Rate Limiting Tests | 2 |
| Phase 9: AuthSecurityService Challenge-Response Protocol Tests | 3 |
| Phase 9: LocalDatabase Schema v3 & SecurityLogs Tests | 3 |
| Phase 9: AppLock Throttling & Lockout Tests | 1 |
| Phase 9: UI Widget Tests | 3 |
| Phase 10: EncryptedPayload Domain Model Tests | 2 |
| Phase 10: CryptoKeyUtils Cryptographic Primitives Tests | 8 |
| Phase 10: StandardE2EEEncryptionService Tests | 5 |
| Phase 10: LocalChatRepository E2EE Integration Tests | 2 |
| Phase 11: EphemeralRelayEnvelope Domain Model Tests | 3 |
| Phase 11: InMemoryFirebaseRelayService Ephemeral Queue Tests | 4 |
| Phase 11: Delivery ACK & Purge Protocol Tests | 2 |
| Phase 11: End-to-End Ephemeral Relay Integration (Alice -> Relay -> Bob) | 1 |
| Phase 12: Message Lifecycle & Monotonic Status State Machine | 1 |
| Phase 12: Offline Queueing, Reconciliation & Receipts Flow | 4 |
| Phase 13: UserPresence Domain Model Tests | 2 |
| Phase 13: RealtimeService Typing Indicators & Inactivity Tests | 2 |
| Phase 13: RealtimeService Presence Heartbeat & Stealth Mode Tests | 2 |
| Phase 13: UI Widget Tests (Header Presence/Typing & Profile Privacy) | 3 |
| Phase 14: NotificationSettings & PushWakeupSignal Domain Tests | 3 |
| Phase 14: DefaultNotificationService Privacy & Wakeup Tests | 5 |
| Phase 14: SyncService & Inbound Notification Integration Tests | 1 |
| Phase 14: ProfileScreen Notifications UI Widget Tests | 1 |
| Phase 15: MediaAttachment Domain Model Tests | 3 |
| Phase 15: CryptoKeyUtils Binary AES-256-GCM Tests | 4 |
| Phase 15: MediaEncryptionService Tests | 2 |
| Phase 15: InMemoryMediaRelayService Tests | 3 |
| Phase 15: MediaStorageService Sandbox Tests | 2 |
| Phase 15: LocalDatabase Schema v4 Tests | 1 |
| Phase 15: End-to-End Media Messaging Integration Tests | 1 |
| Phase 15: UI Widget Tests | 5 |
| Phase 16 — Love Connection Domain Model & Signaling Envelopes | 2 |
| Phase 16 — Drift SQLite v5 LoveConnections Table Migration & LocalDatabase | 3 |
| Phase 16 — LoveConnectionService Mutual Handshake, 1-to-1 Invariant & Chat Preservation | 6 |
| Phase 16 — SyncService Love Signals & Relay Delivery Purge | 1 |
| Phase 16 — Love Connection UI Widgets (ProfileScreen & InboxScreen) | 4 |
| Phase 17 — LoveCodeSession & SharedConversationBundle Domain Tests | 3 |
| Phase 17 — CryptoKeyUtils Love Code Generation & Ephemeral Envelopes | 2 |
| Phase 17 — LocalDatabase Ingestion & Deduplication | 1 |
| Phase 17 — ConversationSharingService Replay Protection, Validation & E2EE Flow | 6 |
| Phase 17 — UI Widget Tests (LoveCodeSheet & ClaimLoveCodeDialog) | 3 |
| Phase 18 — ChatMessage Reactions Domain & Model Tests | 2 |
| Phase 18 — LoveNote Domain Model Tests | 2 |
| Phase 18 — EphemeralRelayEnvelope Couple Signals | 1 |
| Phase 18 — Drift SQLite v6 Migration & LocalDatabase Tests | 3 |
| Phase 18 — CoupleFeaturesService Calculations & Flow | 4 |
| Phase 18 — UI Widget Tests | 6 |
| Phase 18+ — High-Visibility Top Notification Popup & Contrast Tests | 6 |

#### Other Flutter Test Files (33 tests across 7 files)

- [`chatbox/test/multi_device_trial_test.dart`](../chatbox/test/multi_device_trial_test.dart) (**7** tests)
  - `Stage 1 — Multi-Device Trial Bridges`: **4** tests
  - `Stage 2 — Multi-User Messaging & Username Tracking`: **3** tests
- [`chatbox/test/scale_10k_integration_test.dart`](../chatbox/test/scale_10k_integration_test.dart) (**7** tests)
  - `10k Scale & Architecture Integration Tests`: **7** tests
- [`chatbox/test/conversation_sharing_and_notifications_test.dart`](../chatbox/test/conversation_sharing_and_notifications_test.dart) (**5** tests)
  - `Imported Shared Conversation Visibility Tests`: **2** tests
  - `OS-Level Tray Alerts & Background Notification Handler Tests`: **3** tests
- [`chatbox/test/auth/auth_gate_session_test.dart`](../chatbox/test/auth/auth_gate_session_test.dart) (**5** tests)
  - `AuthGate & Session Security Tests`: **5** tests
- [`chatbox/test/server_connection_test.dart`](../chatbox/test/server_connection_test.dart) (**5** tests)
  - `ServerConnectionService & UI Status Tests`: **5** tests
- [`chatbox/test/private_messaging_test.dart`](../chatbox/test/private_messaging_test.dart) (**3** tests)
  - Top-level tests (no `group` wrapper): **3** tests
- [`chatbox/test/security/fail_closed_encryption_test.dart`](../chatbox/test/security/fail_closed_encryption_test.dart) (**1** test)
  - `Security: Fail-Closed E2EE Tests`: **1** test

### 2.3 Load Testing & CI Workflow

- **Node.js Load Test Script:** [`load_tests/load_test.js`](../load_tests/load_test.js) (212 lines, last modified `2026-12-03 12:43:15 +0600`) — runs `runLoadSimulation` against an in-memory `MockRealtimeDatabase` for `1,000` clients (`batchSize: 100`) and `10,000` clients (`batchSize: 500`), measuring search/push/ACK latencies. Not executed in these sessions.
- **GitHub Actions CI:** [`.github/workflows/dart.yml`](../.github/workflows/dart.yml) — runs `dart pub get`, `dart analyze`, and `dart test` on push/PR to `main`.

---

## 3. When Tests Were Written (Git History + Local Edits)

### 3.1 Git Commit History for Test Files (`+0600`)

| Date & Time | Commit | Summary of Test Changes |
| :--- | :--- | :--- |
| `2026-09-02 18:14:18` | `4b5bcac` | Initial Flutter project test (`chatbox/test/widget_test.dart` `+30`) |
| `2026-09-06 20:59:33` | `beaba15` | `ChatScreen` UI & message model tests (`widget_test.dart` `+35/-16`) |
| `2026-09-06 21:09:17` | `fb327e3` | Drift SQLite local persistence tests (`widget_test.dart` `+150/-41`) |
| `2026-09-06 21:17:19` | `9dde964` | Clean architecture & repository tests (`widget_test.dart` `+42`) |
| `2026-09-14 23:08:46` | `6466485` | Local-first auth & core UI tests (`widget_test.dart` `+380/-3`) |
| `2026-09-15 01:02:58` | `8fbf173` | App lock passcode & biometric tests (`widget_test.dart` `+354/-1`) |
| `2026-09-15 23:31:19` | `ce89d9e` | Local database, auth, and app lock updates (`widget_test.dart` `+380/-1`) |
| `2026-09-18 15:51:38` | `8269541` | Core chat repository, E2EE, and auth tests (`widget_test.dart` `+444`) |
| `2026-09-18 17:09:55` | `596d94c` | Ephemeral relay infrastructure tests (`widget_test.dart` `+341/-25`) |
| `2026-09-18 20:22:07` | `c99482f` | Sync service & chat UI tests (`widget_test.dart` `+262`) |
| `2026-09-18 21:05:52` | `a5ee417` | Typing indicators & presence tests (`widget_test.dart` `+269`) |
| `2026-09-18 21:44:45` | `95e17f5` | Push notifications & background sync tests (`widget_test.dart` `+203`) |
| `2026-09-19 22:05:19` | `aeecac3` | Core chat & real-time services tests (`widget_test.dart` `+655`) |
| `2026-09-19 23:07:37` | `d3470cc` | Love Connection & Schema v5 tests (`widget_test.dart` `+727`) |
| `2026-09-19 23:41:37` | `bbdd1d1` | E2EE & Love Code conversation sharing tests (`widget_test.dart` `+519`) |
| `2026-09-20 00:03:36` | `ecac636` | Shared memories & Phase 18 couple feature tests (`widget_test.dart` `+529/-2`) |
| `2026-09-24 20:18:50` | `b8e2ffd` | Added `auth_gate_session_test.dart` (`+77`), `fail_closed_encryption_test.dart` (`+55`), updated `widget_test.dart` (`+295/-10`) |
| `2026-10-19 16:45:52` | `e55af67` | Added `multi_device_trial_test.dart` (`+326`), updated `widget_test.dart` (`+8/-3`) |
| `2026-11-13 22:41:57` | `412e656` | Added `conversation_sharing_and_notifications_test.dart` (`+244`), updated `auth_gate_session_test.dart` (`+28`) and `widget_test.dart` (`+3`) |
| `2026-11-14 15:48:50` | `f4e27fa` | Added `scale_10k_integration_test.dart` (`+273`) & `load_tests/load_test.js` (`+212`), updated `widget_test.dart` (`+13/-6`) |

### 3.2 Uncommitted Working Tree Additions (`2026-12-05` – `2026-12-07`)

- `2026-12-05 20:03:51 +0600`: Updated `chatbox/test/auth/auth_gate_session_test.dart` (background window-switch lock -> `AppLockScreen` & `signOut`) — **5** tests.
- `2026-12-05 20:04:31 +0600`: Updated `chatbox/test/multi_device_trial_test.dart` — **7** tests.
- `2026-12-05 20:09:45 +0600`: Added `chatbox/test/private_messaging_test.dart` — **3** tests.
- `2026-12-05 20:35:48 +0600`: Updated `chatbox/test/widget_test.dart` (inbox per-user isolation, delete chat, and notification contrast tests) — **182** tests.
- `2026-12-07 13:00:30 +0600`: Added `chatbox/test/server_connection_test.dart` (`ServerConnectionService` states, `InboxScreen` & `ProfileScreen` status UI, `LocalDatabase.replaceAccountId`) — **5** tests.

---

## 4. Executed Test Runs & Verification Log

All recorded test executions below were directly observed in workspace run logs:

| Date | Command / Check | Scope | Result | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `2026-12-03` | `flutter test --no-pub test/auth/auth_gate_session_test.dart` | Single file (auth gate) | Failed to compile | Temporary dependency version mismatch (`flutter_local_notifications ^23.0.1` vs Dart SDK 3.11.4, later resolved with `^22.3.3`) |
| `2026-12-03` | `flutter analyze --no-pub` | Modified inbox/auth files | **Passed** | `No issues found!` after async `BuildContext` lint fix in `auth_gate.dart` |
| `2026-12-05` | `flutter analyze` + `flutter test` (Run 1) | Full suite (200 tests at the time) | `analyze`: **Passed** / `test`: **187 passed, 13 failed** | Caught `LocalDatabase._auxTablesReady` singleton state leak and lifecycle transition bug |
| `2026-12-05` | `flutter test test/auth/auth_gate_session_test.dart` | Single file (4 tests at the time) | **3 passed, 1 failed** | Isolated `paused -> resumed` lifecycle assertion |
| `2026-12-05` | `flutter analyze` + `flutter test` (Run 2) | Full suite (200 tests) | `analyze`: **Passed** / `test`: **198 passed, 2 failed** | Narrowed remaining 2 failures after singleton reset fix |
| `2026-12-05` | `flutter test` (Run 3) | Full suite (200 tests) | **200 passed, 0 failed** | `All tests passed!` |
| `2026-12-05` | `flutter analyze` + `flutter test` (Run 4) | Full suite (after new tests added) | `analyze`: **Passed** / `test`: **210 passed, 0 failed** | Included 10 newly added tests (`widget_test.dart`, `private_messaging_test.dart`, `auth_gate_session_test.dart`) |
| `2026-12-05` | Live Firebase endpoint HTTP checks | Firebase Auth REST + RTDB | Auth HTTP `400` (`CONFIGURATION_NOT_FOUND`); RTDB `/usernames.json` `401`, `/directory.json` `200` | Proved Firebase Auth Email/Password + Anonymous sign-in were not enabled in Firebase Console |
| `2026-12-05` | `flutter analyze` + `flutter test` (Run 5) | Full suite (after auth fallback fix) | `analyze`: **Passed** / `test`: **210 passed, 0 failed** | Verified before release APK build |
| `2026-12-07` (Morning) | `flutter test --no-pub` | Full Flutter suite (`chatbox/test/`, 7 files) | **210 passed, 0 failed** (`00:26 +210: All tests passed!`) | Baseline verification before server-connection changes |
| `2026-12-07` (Live Probe) | Live HTTP + `firebase` CLI probes | `ourplace-chat` RTDB, Auth, Apps | RTDB `/directory.json` `200`; `/usernames`, `/users`, `/relays`, `/inbox` `401`; Auth & `auth:export` `400 CONFIGURATION_NOT_FOUND`; Android app registered as `com.example.chatbox`, `0` SHA hashes | Confirmed server connection diagnostics |
| `2026-12-07` (Run 1) | `flutter analyze --no-pub` | Full `chatbox` package | **9 errors** | Caught `UserAccount.copyWith` missing `accountId` and `AppEnvironment.production` Firebase init in `server_connection_test.dart` |
| `2026-12-07` (Run 2) | `flutter analyze --no-pub` + `flutter test --no-pub` | Full `chatbox` package + 8 test files | `analyze`: **Passed** / `test`: **213 passed, 2 failed** | Isolated `[core/no-app]` in 2 widget tests of `server_connection_test.dart` |
| `2026-12-07` (Latest) | `flutter analyze --no-pub` + `flutter test --no-pub` | Full `chatbox` package + **8 test files (215 tests)** | `analyze`: **Passed (`0` issues)** / `test`: **215 passed, 0 failed** (`00:48 +215: All tests passed!`) | Verified after final edit to `server_connection_service.dart` and `server_connection_test.dart` |
