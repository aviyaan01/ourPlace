## What changed

**Relay & directory transport**
- Added `FirebaseRestDatabaseClient` as a REST fallback next to the native Firebase SDK in the relay and user-directory services, for desktop platforms.
- Usernames are now normalized the same way in the local DB queries and the conversation list.

**Inbound sync fixes** (bugs.md #9–#12)
- **#9:** `LocalChatRepository` is now a factory that creates each dependency once. Before, `DefaultSyncService` got `null` love/sharing/couple services in production. Incoming love requests, reactions, love notes, luv bursts and share bundles were acked and deleted without being handled.
- **#10:** Typing/presence envelopes are skipped by the sync service and left for `RealtimeService`. Before, they were saved as chat messages (`"true"`, `{"isOnline":true}`), triggered notifications and sent delivery receipts.
- **#11:** `processInboundEnvelopes` is serialized. Concurrent callers (the Firebase stream, the 3 s poller and each screen) share one in-flight drain, with a re-run flag, plus a bounded set of recently handled IDs. This stops duplicate notifications and receipts and status going backwards.
- **#12:** Each envelope is handled in its own try/catch, so one failure no longer blocks the queue. A poison envelope is dropped after 5 attempts. Notifications and delivery receipts are best effort, so they can't fail a message that's already saved.

**Docs**
- `bugs.md`: full review report (29 issues, ranked, with fixes). #9–#12 are marked fixed.
- `git_com.md`: git cheatsheet.

## Testing
- New `chatbox/test/sync/inbound_processing_test.dart` (5 tests, all passing): typing/presence skipping, concurrent drains, failure isolation, poison-message drop, shared service wiring.
- `flutter test`: 180 passing, 9 failing. **The same 9 tests fail on the code before this change.** They come from the fail-closed recipient-key check and DB/inbox expectations in `test/widget_test.dart`, not from this PR.
- `flutter analyze` is clean on the changed files.
- Not yet tested on real devices.

## Notes for reviewers
- Behaviour change: with no chat screen open, typing/presence envelopes now stay in the relay until their TTL expires (5 s / 35 s) instead of being consumed by the sync service.
- The critical security issues in `bugs.md` (#1–#8: open Firebase rules, username takeover, key deletion on sign-out, plaintext media/notes/bundles) are **not** addressed here.
- CI (`.github/workflows/dart.yml`) can't pass as configured (bugs.md #27), so ignore its result.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
