import 'dart:typed_data';

typedef MemberProfile = ({String name, String? avatarKey});

/// The room profile includes the ID as a suffix for ambiguous names. Omit it
/// when the surrounding UI already identifies the account (profile or mention).
extension MemberProfileDisplayName on MemberProfile {
  String? displayNameFor(String user) {
    final suffix = ' ($user)';
    var display = name.trim();
    if (display.endsWith(suffix)) {
      display = display
          .substring(0, display.length - suffix.length)
          .trimRight();
    }
    return display.isEmpty || display == user ? null : display;
  }
}

abstract interface class MemberDirectoryBackend {
  MemberDirectory get members;
}

/// Shared by the room and thread views of a single account.
class MemberDirectory {
  MemberDirectory({required this.loadProfile, required this.loadThumbnail});

  final Future<MemberProfile> Function(String room, String user) loadProfile;
  final Future<Uint8List?> Function(String room, String user, String avatar)
  loadThumbnail;
  final _profiles = _MemberCache<(String, String), MemberProfile>();
  final _images = _MemberCache<(String, String, String), Uint8List?>();

  Future<MemberProfile> profile(String room, String user) => _profiles.get(
    (room, user),
    () => loadProfile(room, user),
    lifetime: const Duration(minutes: 2),
  );

  Future<Uint8List?> thumbnail(String room, String user, String avatar) =>
      _images.get(
        (room, user, avatar),
        () => loadThumbnail(room, user, avatar),
        lifetime: const Duration(hours: 1),
        bytes: (value) => value?.length ?? 0,
      );
}

class _MemberCache<K, V> {
  final _entries = <K, _CacheEntry<V>>{};
  int _bytes = 0;

  Future<V> get(
    K key,
    Future<V> Function() load, {
    required Duration lifetime,
    int Function(V)? bytes,
  }) {
    final now = DateTime.now();
    final existing = _entries.remove(key);
    if (existing != null) {
      if (existing.expires == null || now.isBefore(existing.expires!)) {
        _entries[key] = existing;
        return existing.future;
      }
      _bytes -= existing.size;
    }
    final entry = _CacheEntry<V>();
    _entries[key] = entry;
    entry.future = Future.sync(load).then(
      (value) {
        if (identical(_entries[key], entry)) {
          entry.expires = DateTime.now().add(
            value == null ? const Duration(seconds: 20) : lifetime,
          );
          entry.size = bytes?.call(value) ?? 0;
          _bytes += entry.size;
          _trim();
        }
        return value;
      },
      onError: (Object error, StackTrace stack) {
        entry.expires = DateTime.now().add(const Duration(seconds: 20));
        Error.throwWithStackTrace(error, stack);
      },
    );
    _trim();
    return entry.future;
  }

  void _trim() {
    while (_entries.length > 256 || _bytes > 4 * 1024 * 1024) {
      _bytes -= _entries.remove(_entries.keys.first)!.size;
    }
  }
}

class _CacheEntry<V> {
  late final Future<V> future;
  DateTime? expires;
  int size = 0;
}
