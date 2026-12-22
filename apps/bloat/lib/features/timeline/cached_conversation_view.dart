import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/thread_backend.dart';
import 'irc_message_row.dart';
import 'timeline_layout.dart';

/// A read-only first frame while the SDK attaches the current timeline. No
/// native row handles, media requests, scroll saves or receipts originate here.
class CachedConversationView extends StatelessWidget {
  const CachedConversationView({
    super.key,
    required this.controller,
    required this.layout,
    required this.room,
    this.thread,
    this.focus,
    this.showOriginal = true,
  });
  final ChatController controller;
  final TimelineLayout layout;
  final String room;
  final String? thread, focus;
  final bool showOriginal;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.conversationCache,
    builder: (context, _) {
      final anchor =
          controller.workspace.scrollAnchors[conversationKey(room, thread)];
      final target = focus ?? anchor?.eventId ?? anchor?.messageId;
      final theme = BloatTheme.of(context);
      final messages = controller.cachedMessages(
        room,
        thread,
        focus: target,
        showJoinsAndLeaves: theme.preferences.showJoinsAndLeaves,
      );
      if (messages == null) {
        return const Center(child: BloatActivityIndicator());
      }
      final root = thread == null
          ? null
          : messages.where((m) => m.eventId == thread).firstOrNull;
      final rows = root == null
          ? messages
          : messages.where((m) => m != root).toList(growable: false);
      final index = target == null
          ? -1
          : rows.indexWhere((m) => m.eventId == target || m.id == target);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (root != null && showOriginal)
            Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .25,
              ),
              color: theme.colors.mutedSurface,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Original message', style: theme.text.small),
                    Text(root.senderName, style: theme.text.title),
                    if (root.authenticity.warning case final warning?)
                      Text(
                        warning,
                        style: theme.text.small.copyWith(
                          color: theme.colors.error,
                        ),
                      ),
                    Text(
                      root.previewBody,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final times = TimestampLayout.forViewport(
                  context,
                  constraints.maxWidth,
                  timestamps: rows
                      .where((m) => m.timestampKnown)
                      .map((m) => m.timestamp),
                );
                final width = layout.widthForViewport(
                  constraints.maxWidth,
                  timestampWidth: times.width,
                );
                Widget row(ChatMessage message) => ExcludeFocus(
                  child: IgnorePointer(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: TimelineLayout.horizontalPadding,
                      ),
                      child: MessageRow(
                        message: message,
                        usernameColumnWidth: width,
                        timestampLayout: times,
                      ),
                    ),
                  ),
                );
                if (index < 0) {
                  return ListView.builder(
                    primary: false,
                    reverse: true,
                    padding: const EdgeInsets.symmetric(
                      vertical: TimelineLayout.verticalPadding,
                    ),
                    itemCount: rows.length,
                    itemBuilder: (_, i) => row(rows[rows.length - 1 - i]),
                  );
                }
                const center = ValueKey('cached-conversation-anchor');
                final atSavedAnchor =
                    target == (anchor?.eventId ?? anchor?.messageId);
                return CustomScrollView(
                  primary: false,
                  center: center,
                  anchor: atSavedAnchor && constraints.maxHeight > 0
                      ? (anchor!.top / constraints.maxHeight).clamp(0.0, 1.0)
                      : .5,
                  slivers: [
                    SliverList.builder(
                      itemCount: index,
                      itemBuilder: (_, i) => row(rows[index - 1 - i]),
                    ),
                    SliverList.builder(
                      key: center,
                      itemCount: rows.length - index,
                      itemBuilder: (_, i) => row(rows[index + i]),
                    ),
                  ],
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Text(
              'Updating messages…',
              style: theme.text.small,
              textAlign: TextAlign.end,
            ),
          ),
        ],
      );
    },
  );
}
