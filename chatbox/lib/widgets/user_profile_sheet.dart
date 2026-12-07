import 'package:flutter/material.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/services/user_directory_service.dart';

/// Display name derived from a username. Nest accounts are anonymous by
/// design (no real names or photos are collected), so the handle is the name.
String displayNameForUsername(String username) {
  final clean = HashUtils.rawUsername(username);
  if (clean.isEmpty) return username;
  return clean[0].toUpperCase() + clean.substring(1);
}

/// Short, human-comparable fingerprint of a public identity key, so two people
/// can confirm out-of-band that they are talking to the right account.
String keyFingerprint(String publicKey) {
  if (publicKey.isEmpty) return '';
  final cleaned = publicKey.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toUpperCase();
  final short = cleaned.length > 16 ? cleaned.substring(0, 16) : cleaned;
  final groups = <String>[];
  for (var i = 0; i < short.length; i += 4) {
    groups.add(short.substring(i, i + 4 > short.length ? short.length : i + 4));
  }
  return groups.join(' ');
}

/// Bottom sheet showing another user's public profile with a "Message" action.
///
/// Resolves to `true` when the user chose to message this person. The action
/// is disabled for the signed-in user's own profile.
Future<bool> showUserProfileSheet(
  BuildContext context, {
  required DirectoryProfile profile,
  required String currentUsername,
}) async {
  final result = await showModalBottomSheet<bool>(
    context: context,
    backgroundColor: const Color(0xFF1C1C1E),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) => UserProfileSheet(
      profile: profile,
      currentUsername: currentUsername,
    ),
  );
  return result ?? false;
}

class UserProfileSheet extends StatelessWidget {
  final DirectoryProfile profile;
  final String currentUsername;

  const UserProfileSheet({
    super.key,
    required this.profile,
    required this.currentUsername,
  });

  bool get _isSelf =>
      HashUtils.rawUsername(profile.username) == HashUtils.rawUsername(currentUsername);

  @override
  Widget build(BuildContext context) {
    final name = displayNameForUsername(profile.username);
    final fingerprint = keyFingerprint(profile.publicIdentityKey);
    final canMessage = !_isSelf && profile.publicIdentityKey.isNotEmpty;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 20),
            CircleAvatar(
              radius: 36,
              backgroundColor: const Color(0xFF383838),
              child: Text(
                name.isNotEmpty ? name[0] : '?',
                style: const TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              name,
              key: const ValueKey('profile_sheet_name'),
              style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 2),
            Text(
              HashUtils.normalizeUsername(profile.username),
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),
            if (fingerprint.isNotEmpty) ...[
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.lock_outline, color: Colors.white38, size: 14),
                  const SizedBox(width: 6),
                  Text(
                    'Key $fingerprint',
                    style: const TextStyle(color: Colors.white38, fontSize: 12, fontFamily: 'monospace'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('profile_sheet_message_button'),
                onPressed: canMessage ? () => Navigator.of(context).pop(true) : null,
                icon: const Icon(Icons.chat_bubble_outline),
                label: Text(
                  _isSelf
                      ? 'This is you'
                      : (canMessage ? 'Message' : 'Not available for messaging yet'),
                ),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
