import 'dart:async';

import 'package:flutter/foundation.dart';

import 'room_features_backend.dart';

typedef RoomAvatarKey = ({String room, String avatar});

class _AvatarEntry {
  _AvatarEntry(this.key, Uint8List? cached) : image = ValueNotifier(cached);

  final RoomAvatarKey key;
  final ValueNotifier<Uint8List?> image;
  int consumers = 0;
  bool running = false;
}

/// The account owns the images. Only queued work shares a scheduler with other
/// accounts, so the room list has at most four native requests in progress.
class RoomAvatarCache {
  RoomAvatarCache(this._source);

  RoomAvatarBackend? _source;
  final _active = <RoomAvatarKey, _AvatarEntry>{};
  final _cached = <RoomAvatarKey, Uint8List>{};
  int _cachedBytes = 0;
  int _connectionRevision = 0;
  static const _byteLimit = 8 * 1024 * 1024;
  static const _entryLimit = 400;
  static final _waiting = <_AvatarEntry, RoomAvatarCache>{};
  static int _running = 0;

  ValueListenable<Uint8List?> watch(RoomAvatarKey key) {
    if (_source == null) return ValueNotifier(null);
    final entry = _active.putIfAbsent(key, () {
      final cached = _cached.remove(key);
      if (cached != null) _cached[key] = cached;
      return _AvatarEntry(key, cached);
    });
    entry.consumers++;
    _schedule(entry);
    return entry.image;
  }

  void unwatch(RoomAvatarKey key) {
    final entry = _active[key];
    if (entry == null) return;
    entry.consumers--;
    if (entry.consumers == 0 && !entry.running) {
      _waiting.remove(entry);
      _active.remove(key);
    }
  }

  void reconnected() {
    _connectionRevision++;
    for (final entry in _active.values) {
      if (entry.consumers > 0) _schedule(entry);
    }
  }

  void _schedule(_AvatarEntry entry) {
    if (entry.running || entry.image.value != null) return;
    _waiting[entry] = this;
    _drain();
  }

  static void _drain() {
    while (_running < 4 && _waiting.isNotEmpty) {
      final entry = _waiting.keys.first;
      final cache = _waiting.remove(entry)!;
      _running++;
      unawaited(
        cache._load(entry).whenComplete(() {
          _running--;
          _drain();
        }),
      );
    }
  }

  Future<void> _load(_AvatarEntry entry) async {
    entry.running = true;
    final revision = _connectionRevision;
    Uint8List? bytes;
    try {
      bytes = await _source!.roomThumbnail(entry.key.room, entry.key.avatar);
    } catch (_) {
      // A remount or reconnect can retry transient media failures.
    }
    entry.running = false;
    if (_source == null) return;
    if (entry.consumers == 0) _active.remove(entry.key);
    if (bytes != null && bytes.isNotEmpty) {
      _cached[entry.key] = bytes;
      _cachedBytes += bytes.lengthInBytes;
      while (_cached.length > _entryLimit || _cachedBytes > _byteLimit) {
        _cachedBytes -= _cached.remove(_cached.keys.first)!.lengthInBytes;
      }
      entry.image.value = bytes;
    } else if (entry.consumers > 0 && revision != _connectionRevision) {
      // The request started offline and finished after the reconnect.
      _schedule(entry);
    }
  }

  void dispose() {
    _source = null;
    final entries = _active.values.toList();
    _active.clear();
    for (final entry in entries) {
      _waiting.remove(entry);
      entry.image.value = null;
    }
    _cached.clear();
    _cachedBytes = 0;
  }
}
