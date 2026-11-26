import 'dart:typed_data';

import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/avatar_image.dart';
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

Widget spaceIcon(
  ChatController owner,
  ChatRoom room, {
  TextStyle? initialsStyle,
}) {
  final fallback = Text(
    _initials(room.name),
    maxLines: 1,
    style:
        initialsStyle ??
        const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
  );
  final source = owner.accountBackend, avatar = room.spaceAvatar;
  if (source is! SpaceAvatarBackend || avatar == null) return fallback;
  return _SpaceAvatar(
    key: ValueKey((owner, room.id, avatar)),
    controller: owner,
    load: () => (source as SpaceAvatarBackend).spaceThumbnail(room.id, avatar),
    fallback: fallback,
  );
}

class _SpaceAvatar extends StatefulWidget {
  const _SpaceAvatar({
    super.key,
    required this.controller,
    required this.load,
    required this.fallback,
  });
  final ChatController controller;
  final Future<Uint8List?> Function() load;
  final Widget fallback;

  @override
  State<_SpaceAvatar> createState() => _SpaceAvatarState();
}

class _SpaceAvatarState extends State<_SpaceAvatar> {
  late Future<Uint8List?> _image;
  @override
  void initState() {
    super.initState();
    _image = widget.load();
    widget.controller.connection.addListener(_connectionChanged);
  }

  void _connectionChanged() {
    if (widget.controller.connection.value == ConnectionStatus.online) {
      setState(() => _image = widget.load());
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
      final bytes = snapshot.data;
      if (bytes == null || bytes.isEmpty) return widget.fallback;
      return ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: Image(
          image: AvatarImage(bytes, 96),
          width: 32,
          height: 32,
          fit: BoxFit.cover,
          excludeFromSemantics: true,
          errorBuilder: (_, _, _) => widget.fallback,
        ),
      );
    },
  );
}
