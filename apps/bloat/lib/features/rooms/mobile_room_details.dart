import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, PlatformException;

import '../../app/loading_overlay.dart';
import '../../app/native_widgets.dart';
import '../../core/models.dart';

class MobileRoomDetails extends StatelessWidget {
  const MobileRoomDetails({
    super.key,
    required this.room,
    required this.links,
    required this.busy,
    this.onLeave,
    this.error,
  });
  final ChatRoom room;
  final List<Widget> links;
  final bool busy;
  final VoidCallback? onLeave;
  final String? error;

  Future<void> _copyRoomId(BuildContext context) async {
    try {
      await Clipboard.setData(ClipboardData(text: room.id));
      if (context.mounted) showBloatNotice(context, 'Room ID copied.');
    } on PlatformException {
      if (context.mounted) {
        showBloatNotice(context, 'Could not copy the room ID.');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final colors = theme.colors;
    Widget group(List<Widget> rows) => CupertinoListSection.insetGrouped(
      margin: EdgeInsets.zero,
      topMargin: 0,
      backgroundColor: CupertinoColors.transparent,
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(15),
      ),
      clipBehavior: Clip.antiAlias,
      children: rows,
    );
    return BloatLoadingOverlay(
      loading: busy,
      label: 'Leaving room',
      child: ListView(
        key: PageStorageKey(('mobile-room-details', room.id)),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        children: [
          Row(
            children: [
              ExcludeSemantics(
                child: Container(
                  width: 56,
                  height: 56,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: colors.accent.withValues(alpha: .24),
                  ),
                  child: Text(
                    room.name.trim().characters.firstOrNull?.toUpperCase() ??
                        '#',
                    style: theme.text.largeHeading,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(child: Text(room.name, style: theme.text.largeHeading)),
            ],
          ),
          if (room.topic.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(2, 12, 2, 0),
              child: Text(
                room.topic,
                style: theme.text.body.copyWith(
                  fontSize: 15,
                  color: colors.secondaryText,
                ),
              ),
            ),
          if (links.isNotEmpty) ...[const SizedBox(height: 20), group(links)],
          const SizedBox(height: 20),
          group([
            CupertinoListTile(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
              leading: Icon(
                room.encrypted
                    ? CupertinoIcons.lock_fill
                    : CupertinoIcons.lock_open,
                size: 19,
                color: colors.secondaryText,
              ),
              title: Text(
                room.encrypted
                    ? 'End-to-end encrypted'
                    : 'Not end-to-end encrypted',
                style: theme.text.body.copyWith(fontSize: 15),
              ),
            ),
            CupertinoListTile(
              key: const ValueKey('copy-room-id'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              leading: Icon(
                CupertinoIcons.number,
                size: 19,
                color: colors.secondaryText,
              ),
              title: Text(
                'Room ID',
                style: theme.text.body.copyWith(fontSize: 15),
              ),
              subtitle: Text(
                room.id,
                style: theme.text.small,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Icon(
                CupertinoIcons.doc_on_doc,
                semanticLabel: 'Copy room ID',
                size: 17,
                color: colors.accent,
              ),
              onTap: () => _copyRoomId(context),
            ),
          ]),
          if (onLeave != null) ...[
            const SizedBox(height: 20),
            group([
              CupertinoListTile(
                key: const ValueKey('leave-room'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 3,
                ),
                leading: Icon(
                  CupertinoIcons.arrow_right_square,
                  size: 20,
                  color: colors.error,
                ),
                title: Text(
                  'Leave room',
                  style: theme.text.body.copyWith(
                    fontSize: 16,
                    color: colors.error,
                  ),
                ),
                onTap: busy ? null : onLeave,
              ),
            ]),
          ],
          if (error case final message?)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Semantics(
                liveRegion: true,
                child: Text(message, style: TextStyle(color: colors.error)),
              ),
            ),
        ],
      ),
    );
  }
}
