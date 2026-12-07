import 'dart:math';

/// Generates identifiers that are unique across devices.
///
/// Message IDs are the primary key of the local `messages` table and the key
/// of the relay entry, so two users sending in the same millisecond must not
/// collide. A millisecond prefix keeps IDs roughly time-ordered; 64 random
/// bits make collisions practically impossible.
class IdUtils {
  IdUtils._();

  static final Random _random = Random.secure();

  /// Returns `<prefix>_<epochMs>_<16 hex chars>`, e.g. `msg_1733400000000_9f2c...`.
  static String newId(String prefix) {
    final ms = DateTime.now().millisecondsSinceEpoch;
    final buffer = StringBuffer();
    for (var i = 0; i < 8; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return '${prefix}_${ms}_$buffer';
  }
}
