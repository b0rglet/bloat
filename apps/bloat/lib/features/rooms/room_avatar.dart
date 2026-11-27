import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;

import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/room_avatar_cache.dart';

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
  Widget? badge,
}) {
  final cache = owner.roomAvatars, avatar = room.avatar;
  if (cache == null || avatar == null) return fallback;
  final key = (room: room.id, avatar: avatar);
  return _RoomAvatar(
    key: ValueKey((cache, key, size)),
    cache: cache,
    avatarKey: key,
    size: size,
    radius: radius ?? size * .22,
    fallback: fallback,
    badge: badge,
  );
}

class _RoomAvatar extends StatefulWidget {
  const _RoomAvatar({
    super.key,
    required this.cache,
    required this.avatarKey,
    required this.size,
    required this.radius,
    required this.fallback,
    required this.badge,
  });
  final RoomAvatarCache cache;
  final RoomAvatarKey avatarKey;
  final double size, radius;
  final Widget fallback;
  final Widget? badge;

  @override
  State<_RoomAvatar> createState() => _RoomAvatarState();
}

class _RoomAvatarState extends State<_RoomAvatar> {
  late final ValueListenable<Uint8List?> _image;

  @override
  void initState() {
    super.initState();
    _image = widget.cache.watch(widget.avatarKey);
  }

  @override
  void dispose() {
    widget.cache.unwatch(widget.avatarKey);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Uint8List?>(
    valueListenable: _image,
    builder: (context, bytes, _) {
      if (bytes == null) return widget.fallback;
      // Keep the SDK's full 96px thumbnail so a square crop has the detail
      // available in the shorter side. Rows and headers share this decode.
      return Image(
        image: ResizeImage(
          MemoryImage(bytes),
          width: 96,
          height: 96,
          policy: ResizeImagePolicy.fit,
        ),
        width: widget.size,
        height: widget.size,
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        frameBuilder: (_, child, frame, _) {
          if (frame == null) return widget.fallback;
          final picture = ClipRRect(
            borderRadius: BorderRadius.circular(widget.radius),
            child: child,
          );
          final badge = widget.badge;
          return badge == null
              ? picture
              : Stack(clipBehavior: Clip.none, children: [picture, badge]);
        },
        errorBuilder: (_, _, _) => widget.fallback,
      );
    },
  );
}
