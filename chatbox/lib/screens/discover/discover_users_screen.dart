import 'dart:async';
import 'package:flutter/material.dart';
import 'package:chatbox/core/utils/hash_utils.dart';
import 'package:chatbox/services/user_directory_service.dart';
import 'package:chatbox/widgets/user_profile_sheet.dart';

/// Lists real registered users from the directory, with username search.
///
/// Tapping a user opens their profile; choosing "Message" pops this screen
/// with the selected [DirectoryProfile] so the caller can open the chat.
/// The signed-in user is never listed, so they cannot message themselves.
class DiscoverUsersScreen extends StatefulWidget {
  final String currentUsername;
  final UserDirectoryService? directory;

  const DiscoverUsersScreen({
    super.key,
    required this.currentUsername,
    this.directory,
  });

  @override
  State<DiscoverUsersScreen> createState() => _DiscoverUsersScreenState();
}

class _DiscoverUsersScreenState extends State<DiscoverUsersScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;
  int _requestId = 0;

  bool _loading = true;
  String? _error;
  List<DirectoryProfile> _users = const [];
  String _query = '';

  UserDirectoryService get _directory => widget.directory ?? DefaultUserDirectoryService();

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onQueryChanged);
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.removeListener(_onQueryChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    final query = HashUtils.rawUsername(_searchController.text.trim());
    if (query == _query) return;
    _query = query;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), _load);
  }

  Future<void> _load() async {
    final requestId = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final query = _query;
      // Exact username lookup only: the directory cannot be listed.
      final match = query.length < 3 ? null : await _directory.lookupProfile(query);
      final results = <DirectoryProfile>[?match];
      if (!mounted || requestId != _requestId) return;
      final self = HashUtils.rawUsername(widget.currentUsername);
      final seen = <String>{};
      final visible = <DirectoryProfile>[];
      for (final p in results) {
        final handle = HashUtils.rawUsername(p.username);
        if (handle.isEmpty || handle == self || !seen.add(handle)) continue;
        visible.add(p);
      }
      visible.sort((a, b) =>
          HashUtils.rawUsername(a.username).compareTo(HashUtils.rawUsername(b.username)));
      setState(() {
        _users = visible;
        _loading = false;
      });
    } catch (e) {
      debugPrint('DiscoverUsersScreen: load failed: $e');
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _loading = false;
        _error = 'Could not load people. Check your connection and try again.';
      });
    }
  }

  Future<void> _openProfile(DirectoryProfile profile) async {
    final wantsMessage = await showUserProfileSheet(
      context,
      profile: profile,
      currentUsername: widget.currentUsername,
    );
    if (wantsMessage && mounted) {
      Navigator.of(context).pop(profile);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Find people'),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              key: const ValueKey('discover_search_field'),
              controller: _searchController,
              autofocus: false,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                hintText: 'Exact @username',
                hintStyle: const TextStyle(color: Colors.white38),
                prefixIcon: const Icon(Icons.search, color: Colors.white38),
                filled: true,
                fillColor: const Color(0xFF1C1C1E),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(color: Colors.white38));
    }
    if (_error != null) {
      return _centered(
        Icons.wifi_off,
        _error!,
        action: TextButton(onPressed: _load, child: const Text('Retry')),
      );
    }
    if (_query.isNotEmpty && _query.length < 3) {
      return _centered(Icons.search, 'Type at least 3 characters to search.');
    }
    if (_users.isEmpty) {
      return _centered(
        Icons.person_search,
        _query.isEmpty
            ? "Type someone's exact @username to find them."
            : 'No one found with the username "@$_query".',
      );
    }
    return ListView.builder(
      itemCount: _users.length,
      itemBuilder: (context, index) {
        final profile = _users[index];
        final name = displayNameForUsername(profile.username);
        return ListTile(
          key: ValueKey('discover_user_${HashUtils.rawUsername(profile.username)}'),
          leading: CircleAvatar(
            backgroundColor: const Color(0xFF383838),
            child: Text(
              name.isNotEmpty ? name[0] : '?',
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
            ),
          ),
          title: Text(name, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
          subtitle: Text(
            HashUtils.normalizeUsername(profile.username),
            style: const TextStyle(color: Colors.white54),
          ),
          trailing: const Icon(Icons.chevron_right, color: Colors.white38),
          onTap: () => _openProfile(profile),
        );
      },
    );
  }

  Widget _centered(IconData icon, String message, {Widget? action}) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white24, size: 40),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white54)),
            if (action != null) ...[const SizedBox(height: 8), action],
          ],
        ),
      ),
    );
  }
}
