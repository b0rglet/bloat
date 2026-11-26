import 'dart:async';
import 'dart:collection' show Queue;
import 'dart:typed_data';

import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/room_features_backend.dart';

String _initials(String name) {
  final initials = name
      .trim()
      .split(RegExp(r'\s+'))
      .where((part) => part.isNotEmpty)
      .take(2)
      .map((part) => part.characters.first)
      .join()
      .toUpperCase();
  return initials.isEmpty ? '#' : initials;
}

/// A Space's picture in the Spaces rail, or its initials.
Widget spaceIcon(
  ChatController owner,
  ChatRoom room, {
  TextStyle? initialsStyle,
}) => roomAvatar(
  owner,
  room,
  size: 32,
  radius: 7,
  fallback: Text(
    _initials(room.name),
    maxLines: 1,
    style:
        initialsStyle ??
        const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
  ),
);

/// [room]'s picture at [size], or [fallback] while it loads or when the room
/// has none. Direct chats without their own picture use the other person's.
Widget roomAvatar(
  ChatController owner,
  ChatRoom room, {
  required double size,
  required Widget fallback,
  double? radius,
}) {
  final source = owner.accountBackend, avatar = room.avatar;
  if (source is! RoomAvatarBackend || avatar == null) return fallback;
  return _RoomAvatar(
    key: ValueKey((owner, room.id, avatar, size)),
    controller: owner,
    cacheKey: (source, room.id, avatar),
    load: () => (source as RoomAvatarBackend).roomThumbnail(room.id, avatar),
    size: size,
    radius: radius ?? size * .22,
    fallback: fallback,
  );
}

typedef _AvatarKey = (Object backend, String room, String avatar);

/// Thumbnails shared by every row that shows the same room, so scrolling and
/// rebuilding do not reload them. The SDK keeps the persistent media cache.
final class _AvatarCache {
  _AvatarCache._();
  static const _capacity = 400, _concurrent = 4;
  // Map literals keep insertion order, which makes this a small LRU.
  static final _entries = <_AvatarKey, Future<Uint8List?>>{};
  static final _waiting = Queue<Completer<void>>();
  static int _running = 0;

  static Future<Uint8List?> get(
    _AvatarKey key,
    Future<Uint8List?> Function() load,
  ) {
    final cached = _entries.remove(key);
    if (cached != null) return _entries[key] = cached;
    final future = _limited(load).then<Uint8List?>(
      (bytes) => bytes,
      onError: (Object _) {
        // Allow a later rebuild or reconnect to retry.
        _entries.remove(key);
        return null;
      },
    );
    _entries[key] = future;
    while (_entries.length > _capacity) {
      _entries.remove(_entries.keys.first);
    }
    return future;
  }

  static void forget(_AvatarKey key) => _entries.remove(key);

  static Future<Uint8List?> _limited(Future<Uint8List?> Function() load) async {
    if (_running >= _concurrent) {
      final slot = Completer<void>();
      _waiting.add(slot);
      await slot.future;
    }
    _running++;
    try {
      return await load();
    } finally {
      _running--;
      if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
    }
  }
}

class _RoomAvatar extends StatefulWidget {
  const _RoomAvatar({
    super.key,
    required this.controller,
    required this.cacheKey,
    required this.load,
    required this.size,
    required this.radius,
    required this.fallback,
  });
  final ChatController controller;
  final _AvatarKey cacheKey;
  final Future<Uint8List?> Function() load;
  final double size, radius;
  final Widget fallback;

  @override
  State<_RoomAvatar> createState() => _RoomAvatarState();
}

class _RoomAvatarState extends State<_RoomAvatar> {
  late Future<Uint8List?> _image;
  Uint8List? _loaded;

  @override
  void initState() {
    super.initState();
    _image = _AvatarCache.get(widget.cacheKey, widget.load);
    widget.controller.connection.addListener(_connectionChanged);
  }

  void _connectionChanged() {
    // A picture that failed while offline is retried once the account is back.
    if (_loaded == null &&
        widget.controller.connection.value == ConnectionStatus.online) {
      _AvatarCache.forget(widget.cacheKey);
      setState(() => _image = _AvatarCache.get(widget.cacheKey, widget.load));
    }
  }

  @override
  void dispose() {
    widget.controller.connection.removeListener(_connectionChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _image,
    builder: (context, snapshot) {
      final bytes = _loaded = snapshot.data;
      if (bytes == null || bytes.isEmpty) return widget.fallback;
      final pixels = (widget.size * MediaQuery.devicePixelRatioOf(context))
          .ceil()
          .clamp(1, 192);
      return ClipRRect(
        borderRadius: BorderRadius.circular(widget.radius),
        child: Image.memory(
          bytes,
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          cacheWidth: pixels,
          cacheHeight: pixels,
          gaplessPlayback: true,
          excludeFromSemantics: true,
          errorBuilder: (_, _, _) => widget.fallback,
        ),
      );
    },
  );
}
