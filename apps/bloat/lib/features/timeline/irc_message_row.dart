import '../../core/conversation_tools_backend.dart';
import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';

import '../../app/native_widgets.dart';

import 'reply_quote.dart';

import '../../core/models.dart';
import '../../core/chat_controller.dart';
import '../../core/reaction_details_backend.dart';
import '../account/user_verification.dart';
import '../threads/thread_name_widgets.dart';
import 'timeline_layout.dart';
import 'edit_history_dialog.dart';
import 'message_text.dart';
import 'mobile_message_selection.dart';
import 'member_avatars.dart';
import '../../core/member_directory.dart';
import '../../core/profile_time_zones.dart';
import 'sender_tooltip.dart';
import 'reaction_details_dialog.dart';

class MessageRow extends StatelessWidget {
  const MessageRow({
    super.key,
    required this.message,
    required this.usernameColumnWidth,
    this.timestampLayout,
    this.onRetry,
    this.firstUnread = false,
    this.onReaction,
    this.onLoadReply,
    this.onJumpToReply,
    this.onMessageLink,
    this.onOpenThread,
    this.targeted = false,
    this.onDismissSearchResult,
    this.attachmentView,
    this.pollView,
    this.controller,
    this.roomId,
    this.members,
  });

  final ChatMessage message;
  final double usernameColumnWidth;
  final TimestampLayout? timestampLayout;
  final VoidCallback? onRetry;
  final bool firstUnread;
  final ValueChanged<String>? onReaction;
  final Future<void> Function()? onLoadReply;
  final VoidCallback? onJumpToReply, onOpenThread;
  final ValueChanged<String>? onMessageLink;
  final bool targeted;
  final VoidCallback? onDismissSearchResult;
  final Widget? attachmentView;
  final Widget? pollView;
  final ChatController? controller;
  final String? roomId;
  final MemberDirectory? members;

  Widget _deliveryStatus(Color error, Color secondary) {
    final owner = controller;
    final room = roomId;
    final failed = message.status == SendStatus.failed;
    Widget label(String text, {bool alert = false}) => Text(
      text,
      style: TextStyle(fontSize: 10, color: alert ? error : secondary),
    );
    if (owner == null || room == null) {
      return label(failed ? 'Send failed' : 'Queued', alert: failed);
    }
    return ListenableBuilder(
      listenable: Listenable.merge([owner.connection, owner.sendIssues]),
      builder: (context, _) {
        final issue = owner.sendIssues.value[room];
        if (issue != null && issue.failed) {
          return label(
            issue.transactionId == message.transactionId
                ? 'Send failed · Review above the composer'
                : 'Blocked by earlier send',
            alert: true,
          );
        }
        if (owner.connection.value == ConnectionStatus.reconnecting ||
            owner.connection.value == ConnectionStatus.stopped) {
          return label('Queued · Offline');
        }
        if (issue != null) return label('Retrying…');
        return label(failed ? 'Send failed' : 'Sending…', alert: failed);
      },
    );
  }

  Widget _threadLabel(
    BuildContext context,
    String? name,
  ) => SelectionContainer.disabled(
    child: Text(
      '${message.threadReplyCount} ${message.threadReplyCount == 1 ? 'reply' : 'replies'} in ${name ?? 'thread'}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 11,
        color: BloatTheme.of(context).colors.secondaryText,
      ),
    ),
  );

  /// A sticker's image replaces its description in the body column.
  bool get _stickerBody =>
      message.kind == MessageKind.sticker && attachmentView != null;

  Widget _messageContent(BuildContext context, BloatThemeData theme) {
    // What a removed message said, kept while Show deleted messages is on.
    final deleted = message.kind == MessageKind.redacted
        ? message.deletedBody
        : null;
    final history = controller != null && roomId != null && deleted == null
        ? controller!
        : null;
    final content =
        pollView ??
        (_stickerBody ? IgnoreBaseline(child: attachmentView!) : null) ??
        MessageText(
          previewBackend: controller?.accountBackend is ConversationToolsBackend
              ? controller!.accountBackend as ConversationToolsBackend
              : null,
          body: deleted ?? message.body,
          formattedBody: deleted != null
              ? message.deletedFormattedBody
              : message.formattedBody,
          edited: message.edited && deleted == null,
          onEditedTap: history != null && canShowEditHistory(history, message)
              ? () => showEditHistory(
                  context,
                  controller: history,
                  roomId: roomId!,
                  message: message,
                )
              : null,
          onMessageLink: onMessageLink,
          members: members,
          roomId: roomId,
          key: ValueKey('message-body-${message.id}'),
          // An action reads as IRC shows it: the sender, then what they did.
          // A kept deleted message says it was removed before its text.
          leading: deleted != null
              ? TextSpan(
                  text: 'Deleted: ',
                  style: TextStyle(
                    fontStyle: FontStyle.italic,
                    fontWeight: FontWeight.w500,
                    color: theme.colors.secondaryText,
                  ),
                )
              : message.emote
              ? TextSpan(
                  text: '${message.senderName} ',
                  style: TextStyle(
                    fontStyle: FontStyle.normal,
                    fontWeight: FontWeight.w500,
                    color: _nameColor(theme.colors, theme.chat.senderColor),
                  ),
                )
              : null,
          style: TextStyle(
            fontSize: theme.chat.fontSize,
            height: 1.5,
            color: message.kind == MessageKind.text
                ? theme.colors.text
                : theme.colors.secondaryText,
            fontStyle:
                message.kind == MessageKind.text && !message.emote ||
                    deleted != null
                ? FontStyle.normal
                : FontStyle.italic,
          ),
        );
    final body = message.kind == MessageKind.text
        ? MobileMessageSelection.body(context, content)
        : content;
    final reply = message.reply;
    if (reply == null) return body;

    return Container(
      key: ValueKey('reply-group-${message.id}'),
      margin: const EdgeInsets.symmetric(vertical: 2),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: theme.colors.mutedSurface,
        border: Border.all(color: theme.colors.border),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          body,
          if (attachmentView case final attachment? when !_stickerBody)
            IgnoreBaseline(child: attachment),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 6, top: 3),
            child: IgnoreBaseline(
              child: ReplyQuote(
                key: ValueKey((controller, roomId, message.id, reply.eventId)),
                reply: reply,
                messageId: message.id,
                room: roomId,
                backend: controller?.backendForMessage(message),
                controller: controller,
                onJump: onJumpToReply,
                load: onLoadReply,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Color _nameColor(BloatColors colors, Color? senderColor) {
    if (message.isOwn) return colors.accent;
    if (senderColor != null) return senderColor;
    final dark = colors.brightness == Brightness.dark;
    const darkPalette = [
      Color(0xffa6bfcf),
      Color(0xffd3ba96),
      Color(0xffc8b3d6),
      Color(0xffd4a69c),
      Color(0xffacc5b3),
    ];
    const lightPalette = [
      Color(0xff376282),
      Color(0xff8b612c),
      Color(0xff77508b),
      Color(0xff9a5144),
      Color(0xff447238),
    ];
    final hash = message.senderId.codeUnits.fold(
      0,
      (value, unit) => value + unit,
    );
    return (dark ? darkPalette : lightPalette)[hash % darkPalette.length];
  }

  @override
  Widget build(BuildContext context) {
    if (timestampLayout case final layout?) return _buildRow(context, layout);
    return LayoutBuilder(
      builder: (context, constraints) => _buildRow(
        context,
        TimestampLayout.forViewport(
          context,
          constraints.maxWidth,
          usernameWidth: usernameColumnWidth,
          timestamps: message.timestampKnown ? [message.timestamp] : const [],
        ),
      ),
    );
  }

  Widget _buildRow(BuildContext context, TimestampLayout timestampLayout) {
    final searchResult =
        onDismissSearchResult != null && message.eventId != null;
    final targeted = (this.targeted || searchResult) && message.eventId != null;
    final theme = BloatTheme.of(context);
    final colors = theme.colors;
    final chat = theme.chat;
    final time = !message.timestampKnown
        ? '--:--'
        : timestampLayout.stacked
        ? '${bloatDate(message.timestamp)}\n${bloatTime(context, message.timestamp)}'
        : bloatTimestamp(context, message.timestamp);
    final compactReaders = timestampLayout.compactReaders;
    final senderReceipt = message.readers
        .where((reader) => reader.userId == message.senderId)
        .firstOrNull;
    final readerWidth = MessageReaders.width(
      message.readers.length,
      compactReaders,
    );
    final timestamp = SizedBox(
      key: ValueKey('timestamp-column-${message.id}'),
      width: timestampLayout.senderAboveBody
          ? null
          : timestampLayout.aboveMessage
          ? double.infinity
          : timestampLayout.width,
      child: GlassTooltip(
        message: message.timestampKnown
            ? bloatTimestamp(
                context,
                message.timestamp,
                showDate: true,
                showSeconds: true,
              )
            : 'Unknown message time',
        child: Text(
          time,
          maxLines: timestampLayout.aboveMessage
              ? null
              : timestampLayout.stacked
              ? 2
              : 1,
          softWrap: timestampLayout.aboveMessage,
          style: timestampLayout.style.copyWith(
            color: searchResult ? colors.text : colors.secondaryText,
          ),
        ),
      ),
    );
    final row = ColoredBox(
      key: targeted ? ValueKey('target-message-${message.eventId}') : null,
      color: searchResult ? colors.selection : CupertinoColors.transparent,
      child: _stackIfNeeded(
        children: [
          Padding(
            padding: EdgeInsets.symmetric(vertical: chat.rowPadding),
            child: _messageColumns(
              layout: timestampLayout,
              timestamp: timestamp,
              sender: SizedBox(
                key: ValueKey('username-column-${message.id}'),
                width: timestampLayout.senderAboveBody
                    ? null
                    : usernameColumnWidth,
                child: Padding(
                  padding: timestampLayout.senderAboveBody
                      ? EdgeInsets.zero
                      : const EdgeInsets.only(right: 10),
                  child: Row(
                    mainAxisSize: timestampLayout.senderAboveBody
                        ? MainAxisSize.min
                        : MainAxisSize.max,
                    mainAxisAlignment: timestampLayout.senderAboveBody
                        ? MainAxisAlignment.start
                        : MainAxisAlignment.end,
                    children: [
                      if (message.highlighted && !message.isOwn) ...[
                        GlassTooltip(
                          message: 'Matched your highlight rules',
                          child: Icon(
                            CupertinoIcons.at,
                            size: 13,
                            color: colors.accent,
                            semanticLabel: 'Highlighted message',
                          ),
                        ),
                        const SizedBox(width: 3),
                      ],
                      if (message.authenticity.warning case final warning?) ...[
                        IgnoreBaseline(
                          child: MessageWarningIcon(
                            message: warning,
                            onPressed: () => showMessageSecurityDetails(
                              context,
                              authenticity: message.authenticity,
                              senderId: message.senderId,
                              backend: controller?.accountBackend,
                              controller: controller,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                      // The sender's avatar always identifies the row; the
                      // receipt marker on the right only shows read position.
                      IgnoreBaseline(
                        child: MemberAvatar(
                          user: message.senderId,
                          name: message.senderName,
                          room: roomId,
                          avatar: message.senderAvatar,
                          directory: members,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: SenderTooltip(
                          name: message.senderName,
                          userId: message.senderId,
                          backend: switch (controller?.accountBackend) {
                            final ProfileTimeZoneBackend backend => backend,
                            _ => null,
                          },
                          child: Text(
                            // An action names its sender in the message.
                            message.emote ? '*' : message.senderName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: (chat.fontSize - 1).clamp(11, 21),
                              height: 1.5,
                              fontWeight: FontWeight.w500,
                              color: _nameColor(colors, theme.chat.senderColor),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              body: _stackIfNeeded(
                children: [
                  Padding(
                    padding: EdgeInsets.only(
                      right:
                          TimelineLayout.actionButtonWidth +
                          TimelineLayout.readerGap +
                          readerWidth,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (searchResult)
                          SelectionContainer.disabled(
                            child: Row(
                              children: [
                                const Icon(CupertinoIcons.search, size: 13),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    'Search result',
                                    style: theme.text.small.copyWith(
                                      color: colors.text,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                BloatIconButton(
                                  tooltip: 'Clear search highlight',
                                  onPressed: onDismissSearchResult,
                                  icon: const Icon(
                                    CupertinoIcons.xmark,
                                    size: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (message.senderName.endsWith(
                          ' (${message.senderId})',
                        ))
                          Text(
                            message.senderId,
                            style: TextStyle(
                              color: colors.secondaryText,
                              fontSize: 11,
                            ),
                          ),
                        _messageContent(context, theme),
                        if (message.threadReplyCount > 0 &&
                            onOpenThread != null)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: CupertinoButton(
                              onPressed: onOpenThread,
                              padding: const EdgeInsets.symmetric(vertical: 3),
                              minimumSize: const Size(0, 24),
                              child: controller == null
                                  ? _threadLabel(context, null)
                                  : ThreadNameBuilder(
                                      names: controller!.threadNames,
                                      roomId:
                                          controller!.timeline.value.room?.id,
                                      rootId: message.eventId,
                                      builder: (context, name) =>
                                          _threadLabel(context, name.name),
                                    ),
                            ),
                          ),
                        if (attachmentView != null &&
                            message.reply == null &&
                            !_stickerBody)
                          IgnoreBaseline(child: attachmentView!),
                        // Status lines and controls below are not message
                        // content, so a copied selection leaves them out.
                        if (message.editStatus == SendStatus.pending ||
                            message.editStatus == SendStatus.failed)
                          SelectionContainer.disabled(
                            child: Text(
                              message.editStatus == SendStatus.failed
                                  ? 'Edit failed — see message actions'
                                  : 'Edit queued',
                              style: TextStyle(
                                fontSize: 10,
                                color: message.editStatus == SendStatus.failed
                                    ? colors.error
                                    : colors.secondaryText,
                              ),
                            ),
                          ),
                        if (message.redactionStatus == SendStatus.pending ||
                            message.redactionStatus == SendStatus.failed)
                          SelectionContainer.disabled(
                            child: Text(
                              message.redactionStatus == SendStatus.failed
                                  ? 'Removal failed — cancel it in message actions to try again'
                                  : 'Removal queued',
                              style: TextStyle(
                                fontSize: 10,
                                color:
                                    message.redactionStatus == SendStatus.failed
                                    ? colors.error
                                    : colors.secondaryText,
                              ),
                            ),
                          ),
                        if (message.reactions.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Wrap(
                              spacing: 4,
                              runSpacing: 4,
                              children: [
                                for (final reaction in message.reactions)
                                  GlassTooltip(
                                    message:
                                        '${reaction.senders.join('\n')}${reaction.count > reaction.senders.length ? '\n…and ${reaction.count - reaction.senders.length} more. Open All reactions for the full list.' : ''}${reaction.failed
                                            ? '\nReaction waiting to retry'
                                            : reaction.pending
                                            ? '\nReaction queued'
                                            : ''}',
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 160,
                                      ),
                                      child: BloatReactionButton(
                                        key: ValueKey(
                                          'reaction-${message.id}-${reaction.key}',
                                        ),
                                        onPressed: onReaction == null
                                            ? null
                                            : () => onReaction!(reaction.key),
                                        selected: reaction.selected,
                                        failed: reaction.failed,
                                        child: Semantics(
                                          selected: reaction.selected,
                                          child: Text(
                                            '${reaction.key} ${reaction.count}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: (chat.fontSize - 2)
                                                  .clamp(11, 20),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                if (controller?.backendForMessage(message)
                                    case final ReactionDetailsBackend backend)
                                  BloatTextButton(
                                    key: ValueKey(
                                      'reaction-details-${message.id}',
                                    ),
                                    onPressed: () => showBloatDialog<void>(
                                      context: context,
                                      builder: (_) => ReactionDetailsDialog(
                                        backend: backend,
                                        roomId:
                                            controller!.timeline.value.room!.id,
                                        rowId: message.id,
                                      ),
                                    ),
                                    child: const Text('All reactions…'),
                                  ),
                              ],
                            ),
                          ),
                        if (message.isOwn && message.status != SendStatus.sent)
                          SelectionContainer.disabled(
                            child: Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: _deliveryStatus(
                                colors.error,
                                colors.secondaryText,
                              ),
                            ),
                          ),
                        if (onRetry != null)
                          BloatTextButton(
                            onPressed: onRetry,
                            child: const Text(
                              'Retry send',
                              style: TextStyle(fontSize: 11),
                            ),
                          ),
                      ],
                    ),
                  ),
                  // Read position sits at the bottom right of the message,
                  // left of the actions button. Hover actions stay left of it
                  // (see MessageReaders.inset).
                  if (message.readers.isNotEmpty)
                    Positioned(
                      bottom: 0,
                      right: TimelineLayout.actionButtonWidth,
                      child: IgnoreBaseline(
                        child: MessageReaders(
                          key: ValueKey('read-receipts-${message.eventId}'),
                          message: message,
                          senderReceipt: senderReceipt,
                          room: roomId,
                          directory: members,
                          compact: compactReaders,
                          controller: controller,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (targeted)
            Positioned(
              left: searchResult ? null : 0,
              right: searchResult ? 0 : null,
              top: 0,
              bottom: 0,
              width: searchResult ? 3 : 2,
              child: IgnorePointer(
                child: ColoredBox(
                  color: searchResult
                      ? colors.accent
                      : colors.secondaryText.withValues(alpha: .45),
                ),
              ),
            ),
        ],
      ),
    );
    if (!firstUnread) return row;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectionContainer.disabled(
          child: Padding(
            key: ValueKey('first-unread-${message.eventId}'),
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              children: [
                Text(
                  'New messages',
                  style: TextStyle(
                    color: colors.accent,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(child: Container(height: 1, color: colors.accent)),
              ],
            ),
          ),
        ),
        row,
      ],
    );
  }
}

Widget _messageColumns({
  required TimestampLayout layout,
  required Widget timestamp,
  required Widget sender,
  required Widget body,
}) {
  if (layout.senderAboveBody) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [sender, timestamp],
        ),
        const SizedBox(height: 3),
        body,
      ],
    );
  }
  final row = Row(
    crossAxisAlignment: CrossAxisAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: [
      if (!layout.aboveMessage) timestamp,
      sender,
      const SizedBox(width: TimelineLayout.separatorWidth),
      Expanded(child: body),
    ],
  );
  return layout.aboveMessage
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [timestamp, const SizedBox(height: 3), row],
        )
      : row;
}

// Only rows with read receipts or a message target need an overlay stack.
Widget _stackIfNeeded({required List<Widget> children}) =>
    children.length == 1 ? children.single : Stack(children: children);
