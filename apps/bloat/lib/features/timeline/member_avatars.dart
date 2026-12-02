import 'dart:typed_data';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/member_directory.dart';
import '../../core/avatar_image.dart';
import '../../core/models.dart';
import 'timeline_layout.dart';

class MemberAvatar extends StatelessWidget {
  const MemberAvatar({
    super.key,
    required this.user,
    required this.name,
    required this.room,
    this.avatar,
    this.directory,
    this.size = 18,
  });

  final String user, name;
  final String? room, avatar;
  final MemberDirectory? directory;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final trimmed = name.trim();
    final label = trimmed.startsWith('@') ? trimmed.substring(1) : trimmed;
    const palette = [
      CupertinoColors.systemBlue,
      CupertinoColors.systemIndigo,
      CupertinoColors.systemTeal,
      CupertinoColors.systemOrange,
      CupertinoColors.systemPink,
    ];
    final tint =
        palette[user.codeUnits
                .fold<int>(0, (hash, unit) => hash * 31 + unit)
                .abs() %
            palette.length];
    final fallback = ColoredBox(
      color: Color.alphaBlend(tint.withValues(alpha: .28), colors.surface),
      child: Center(
        child: Text(
          label.characters.firstOrNull?.toUpperCase() ?? '?',
          textScaler: TextScaler.noScaling,
          style: TextStyle(
            color: colors.text,
            fontWeight: FontWeight.w600,
            fontSize: size * .58,
            height: 1,
          ),
        ),
      ),
    );
    final source = directory, key = avatar, roomId = room;
    return ExcludeSemantics(
      child: SelectionContainer.disabled(
        child: SizedBox.square(
          dimension: size,
          child: ClipOval(
            child: source == null || key == null || roomId == null
                ? fallback
                : FutureBuilder<Uint8List?>(
                    key: ValueKey((source, roomId, user, key)),
                    future: source.thumbnail(roomId, user, key),
                    builder: (context, snapshot) => snapshot.data == null
                        ? fallback
                        : Image(
                            image: AvatarImage(snapshot.data!, 64),
                            fit: BoxFit.cover,
                            excludeFromSemantics: true,
                            errorBuilder: (_, _, _) => fallback,
                          ),
                  ),
          ),
        ),
      ),
    );
  }
}

class MessageReaders extends StatelessWidget {
  const MessageReaders({
    super.key,
    required this.message,
    required this.senderReceipt,
    required this.room,
    required this.directory,
    required this.compact,
    this.controller,
  });
  final ChatMessage message;
  final MessageReader? senderReceipt;
  final String? room;
  final MemberDirectory? directory;
  final ChatController? controller;
  final bool compact;

  /// How far a row's receipts reach from its right edge, past the actions
  /// button, or zero without receipts. Controls floating over the row stay
  /// left of it so the receipts remain visible and clickable.
  static double inset(int count, bool compact) => count == 0
      ? 0
      : TimelineLayout.actionButtonWidth +
            TimelineLayout.readerGap +
            width(count, compact);

  static int visible(int count, bool compact) =>
      count.clamp(0, compact ? 1 : 3);
  static double width(int count, bool compact) {
    if (compact) return TimelineLayout.readerAvatarSize;
    final shown = visible(count, compact);
    return TimelineLayout.readerAvatarSize +
        (shown > 0 ? shown - 1 : 0) * 14 +
        (count > shown ? 27 : 0);
  }

  Future<void> _details(BuildContext context) async {
    final owner = controller;
    final restore = owner?.obscureConversation();
    final thread = owner?.timeline.value.threadRootId;
    Widget list(List<MessageReader> readers) => readers.isEmpty
        ? const Center(child: Text('No readers at this message.'))
        : ListView.builder(
            itemCount: readers.length,
            itemBuilder: (_, index) => _Reader(
              reader: readers[index],
              room: room,
              directory: directory,
              details: true,
            ),
          );
    try {
      await showBloatDialog<void>(
        context: context,
        builder: (context) => BloatDialog(
          title: const Text('Read up to this message'),
          content: SizedBox(
            width: 380,
            height: 240,
            child: owner == null
                ? list(message.readers)
                : ValueListenableBuilder<TimelineState>(
                    valueListenable: owner.timeline,
                    builder: (_, state, _) {
                      final current =
                          state.room?.id == room && state.threadRootId == thread
                          ? state.messages
                                .where((m) => m.eventId == message.eventId)
                                .firstOrNull
                          : null;
                      return list(current?.readers ?? const []);
                    },
                  ),
          ),
          actions: [
            BloatTextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Done'),
            ),
          ],
        ),
      );
    } finally {
      restore?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final readers = message.readers, total = message.readerTotal;
    final shown = visible(readers.length, compact);
    // The author's read position is on their own message. Keep it visible
    // even when other readers overflow into the details list.
    final author = senderReceipt;
    final visibleReaders =
        author == null || readers.first.userId == author.userId
        ? readers
        : [
            author,
            ...readers
                .where((r) => r.userId != message.senderId)
                .take(shown - 1),
          ];
    return SelectionContainer.disabled(
      child: Semantics(
        label:
            'Read up to this message by $total ${total == 1 ? 'person' : 'people'}',
        child: CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: () => _details(context),
          child: SizedBox(
            height: 18,
            width: width(readers.length, compact),
            child: Stack(
              children: [
                for (var i = 0; i < shown; i++)
                  Positioned(
                    left: i * 14.0,
                    child: _Reader(
                      key: ValueKey(visibleReaders[i].userId),
                      reader: visibleReaders[i],
                      senderProfile:
                          visibleReaders[i].userId == message.senderId
                          ? (
                              name: message.senderName,
                              avatarKey: message.senderAvatar,
                            )
                          : null,
                      others: compact ? total - 1 : 0,
                      room: room,
                      directory: directory,
                    ),
                  ),
                if (!compact && total > shown)
                  Positioned(
                    right: 0,
                    top: 0,
                    bottom: 0,
                    width: 26,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '+${total - shown}',
                        style: BloatTheme.of(context).text.small,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Reader extends StatelessWidget {
  const _Reader({
    super.key,
    required this.reader,
    required this.room,
    required this.directory,
    this.senderProfile,
    this.details = false,
    this.others = 0,
  });
  final MessageReader reader;
  final String? room;
  final MemberDirectory? directory;
  final MemberProfile? senderProfile;
  final bool details;
  final int others;

  @override
  Widget build(BuildContext context) {
    final user = reader.userId;
    final time = reader.timestamp;
    final timestamp = time == null
        ? null
        : bloatTimestamp(context, time, showDate: true, showSeconds: true);
    Widget tile(MemberProfile? profile) {
      final name = profile?.name ?? senderProfile?.name ?? user;
      final avatar = MemberAvatar(
        user: user,
        name: name,
        room: room,
        avatar: profile?.avatarKey ?? senderProfile?.avatarKey,
        directory: directory,
        size: details ? 28 : TimelineLayout.readerAvatarSize,
      );
      if (!details) {
        return GlassTooltip(
          message:
              'Read by $name${name == user ? '' : '\n$user'}${timestamp == null ? '' : '\n$timestamp'}${others == 0 ? '' : '\n+$others more'}',
          child: avatar,
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          children: [
            avatar,
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name),
                  if (name != user)
                    Text(user, style: BloatTheme.of(context).text.small),
                  if (timestamp != null)
                    Text(timestamp, style: BloatTheme.of(context).text.small),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final source = directory, roomId = room;
    if (senderProfile?.avatarKey != null) return tile(senderProfile);
    return source == null || roomId == null
        ? tile(null)
        : FutureBuilder<MemberProfile>(
            key: ValueKey((source, roomId, user)),
            future: source.profile(roomId, user),
            builder: (_, snapshot) => tile(snapshot.data),
          );
  }
}
