import '../../core/conversation_tools_backend.dart';
import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';

import '../../app/native_widgets.dart';

import 'package:flutter/services.dart';

import '../../core/models.dart';
import '../../core/chat_controller.dart';
import '../../core/reaction_details_backend.dart';
import '../account/user_verification.dart';
import '../threads/thread_name_widgets.dart';
import 'timeline_layout.dart';
import 'message_text.dart';
import 'member_avatars.dart';
import '../../core/member_directory.dart';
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
  final VoidCallback? onLoadReply, onJumpToReply, onOpenThread;
  final ValueChanged<String>? onMessageLink;
  final bool targeted;
  final VoidCallback? onDismissSearchResult;
  final Widget? attachmentView;
  final Widget? pollView;
  final ChatController? controller;
  final String? roomId;
  final MemberDirectory? members;

  Widget _threadLabel(BuildContext context, String? name) => Text(
    '${message.threadReplyCount} ${message.threadReplyCount == 1 ? 'reply' : 'replies'} in ${name ?? 'thread'}',
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(
      fontSize: 11,
      color: BloatTheme.of(context).colors.secondaryText,
    ),
  );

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
    final compactReaders =
        timestampLayout.aboveMessage || timestampLayout.stacked;
    final readerWidth = MessageReaders.width(
      message.readers.length,
      compactReaders,
    );
    final timestamp = SizedBox(
      key: ValueKey('timestamp-column-${message.id}'),
      width: timestampLayout.aboveMessage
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
            color: colors.secondaryText.withValues(alpha: .65),
          ),
        ),
      ),
    );
    return ColoredBox(
      key: targeted ? ValueKey('target-message-${message.eventId}') : null,
      color: searchResult ? colors.selection : CupertinoColors.transparent,
      child: _stackIfNeeded(
        children: [
          Padding(
            padding: EdgeInsets.symmetric(vertical: chat.rowPadding),
            child: _messageColumns(
              layout: timestampLayout,
              timestamp: timestamp,
              children: [
                if (!timestampLayout.aboveMessage) timestamp,
                SizedBox(
                  key: ValueKey('username-column-${message.id}'),
                  width: usernameColumnWidth,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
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
                        if (message.authenticity.warning
                            case final warning?) ...[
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
                          child: GlassTooltip(
                            message:
                                '${message.senderName}\n${message.senderId}',
                            child: Text(
                              message.senderName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                fontSize: (chat.fontSize - 1).clamp(11, 21),
                                height: 1.5,
                                fontWeight: FontWeight.w500,
                                color: _nameColor(
                                  colors,
                                  theme.chat.senderColor,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: TimelineLayout.separatorWidth),
                Expanded(
                  child: _stackIfNeeded(
                    children: [
                      Padding(
                        padding: EdgeInsets.only(
                          right: 20 + TimelineLayout.readerGap + readerWidth,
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
                            if (message.reply case final ReplyPreview reply)
                              IgnoreBaseline(
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 5),
                                  child: _ReplyNavigation(
                                    onActivate:
                                        onJumpToReply ??
                                        (reply.unavailable
                                            ? onLoadReply
                                            : null),
                                    label: onJumpToReply != null
                                        ? 'Go to replied message'
                                        : 'Load replied message',
                                    child: Container(
                                      key: ValueKey(
                                        'reply-preview-${message.id}',
                                      ),
                                      padding: const EdgeInsets.only(
                                        left: 8,
                                        top: 3,
                                        bottom: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        border: Border(
                                          left: BorderSide(
                                            color: colors.border,
                                            width: 2,
                                          ),
                                        ),
                                      ),
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Icon(
                                            CupertinoIcons
                                                .arrowshape_turn_up_left,
                                            size: 13,
                                            color: colors.secondaryText,
                                          ),
                                          const SizedBox(width: 6),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                if (reply
                                                        .senderName
                                                        .isNotEmpty ||
                                                    reply
                                                            .authenticity
                                                            .warning !=
                                                        null)
                                                  Row(
                                                    children: [
                                                      Flexible(
                                                        child: Text(
                                                          reply.senderName,
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: TextStyle(
                                                            fontSize:
                                                                (chat.fontSize -
                                                                        3)
                                                                    .clamp(
                                                                      10,
                                                                      19,
                                                                    ),
                                                            color: colors
                                                                .secondaryText,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                          ),
                                                        ),
                                                      ),
                                                      if (reply
                                                              .authenticity
                                                              .warning
                                                          case final warning?) ...[
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                        MessageWarningIcon(
                                                          message: warning,
                                                          onPressed: () =>
                                                              showMessageSecurityDetails(
                                                                context,
                                                                authenticity: reply
                                                                    .authenticity,
                                                                senderId: reply
                                                                    .senderId,
                                                                backend: controller
                                                                    ?.accountBackend,
                                                                controller:
                                                                    controller,
                                                              ),
                                                        ),
                                                      ],
                                                    ],
                                                  ),
                                                if (reply.senderName.endsWith(
                                                  ' (${reply.senderId})',
                                                ))
                                                  Text(
                                                    reply.senderId,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color:
                                                          colors.secondaryText,
                                                    ),
                                                  ),
                                                Text(
                                                  reply.body,
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize:
                                                        (chat.fontSize - 2)
                                                            .clamp(11, 20),
                                                    color: colors.secondaryText,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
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
                            if (pollView != null)
                              pollView!
                            else
                              MessageText(
                                previewBackend:
                                    controller?.accountBackend
                                        is ConversationToolsBackend
                                    ? controller!.accountBackend
                                          as ConversationToolsBackend
                                    : null,
                                body: message.body,
                                formattedBody: message.formattedBody,
                                edited: message.edited,
                                onMessageLink: onMessageLink,
                                key: ValueKey('message-body-${message.id}'),
                                style: TextStyle(
                                  fontSize: chat.fontSize,
                                  height: 1.5,
                                  color: message.kind == MessageKind.text
                                      ? colors.text
                                      : colors.secondaryText,
                                  fontStyle: message.kind == MessageKind.text
                                      ? FontStyle.normal
                                      : FontStyle.italic,
                                ),
                              ),
                            if (message.threadReplyCount > 0 &&
                                onOpenThread != null)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: CupertinoButton(
                                  onPressed: onOpenThread,
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 3,
                                  ),
                                  minimumSize: const Size(0, 24),
                                  child: controller == null
                                      ? _threadLabel(context, null)
                                      : ThreadNameBuilder(
                                          names: controller!.threadNames,
                                          roomId: controller!
                                              .timeline
                                              .value
                                              .room
                                              ?.id,
                                          rootId: message.eventId,
                                          builder: (context, name) =>
                                              _threadLabel(context, name.name),
                                        ),
                                ),
                              ),
                            if (attachmentView != null)
                              IgnoreBaseline(child: attachmentView!),
                            if (message.editStatus == SendStatus.pending ||
                                message.editStatus == SendStatus.failed)
                              Text(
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
                            if (message.redactionStatus == SendStatus.pending ||
                                message.redactionStatus == SendStatus.failed)
                              Text(
                                message.redactionStatus == SendStatus.failed
                                    ? 'Removal failed — cancel it in message actions to try again'
                                    : 'Removal queued',
                                style: TextStyle(
                                  fontSize: 10,
                                  color:
                                      message.redactionStatus ==
                                          SendStatus.failed
                                      ? colors.error
                                      : colors.secondaryText,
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
                                                : () =>
                                                      onReaction!(reaction.key),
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
                                        case final ReactionDetailsBackend
                                            backend)
                                      BloatTextButton(
                                        key: ValueKey(
                                          'reaction-details-${message.id}',
                                        ),
                                        onPressed: () => showBloatDialog<void>(
                                          context: context,
                                          builder: (_) => ReactionDetailsDialog(
                                            backend: backend,
                                            roomId: controller!
                                                .timeline
                                                .value
                                                .room!
                                                .id,
                                            rowId: message.id,
                                          ),
                                        ),
                                        child: const Text('All reactions…'),
                                      ),
                                  ],
                                ),
                              ),
                            if (message.isOwn &&
                                message.status != SendStatus.sent)
                              Padding(
                                padding: const EdgeInsets.only(top: 2),
                                child: Text(
                                  message.status == SendStatus.pending
                                      ? 'Queued'
                                      : 'Send failed',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: message.status == SendStatus.failed
                                        ? colors.error
                                        : colors.secondaryText,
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
                      if (message.readers.isNotEmpty)
                        Positioned(
                          top: 0,
                          right: 20,
                          child: IgnoreBaseline(
                            child: MessageReaders(
                              key: ValueKey('read-receipts-${message.eventId}'),
                              message: message,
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
              ],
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
          if (firstUnread)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Semantics(
                label: 'First unread message',
                child: GlassTooltip(
                  message: 'Unread messages start here',
                  child: Container(
                    key: ValueKey('first-unread-${message.eventId}'),
                    height: 1,
                    color: colors.border,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Adds keyboard navigation without replacing the quote's selectable content
/// or changing the tap/drag recognizers used by the surrounding selection area.
class _ReplyNavigation extends StatefulWidget {
  const _ReplyNavigation({
    required this.onActivate,
    required this.label,
    required this.child,
  });
  final VoidCallback? onActivate;
  final String label;
  final Widget child;

  @override
  State<_ReplyNavigation> createState() => _ReplyNavigationState();
}

class _ReplyNavigationState extends State<_ReplyNavigation> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final activate = widget.onActivate;
    return Focus(
      debugLabel: 'Replied message',
      canRequestFocus: activate != null,
      onFocusChange: (value) => setState(() => _focused = value),
      onKeyEvent: (_, event) {
        final keyboard = HardwareKeyboard.instance;
        if (activate == null ||
            keyboard.isMetaPressed ||
            keyboard.isControlPressed ||
            keyboard.isAltPressed ||
            keyboard.isShiftPressed ||
            (event.logicalKey != LogicalKeyboardKey.enter &&
                event.logicalKey != LogicalKeyboardKey.space) ||
            event is KeyUpEvent) {
          return KeyEventResult.ignored;
        }
        if (event is KeyDownEvent) activate();
        return KeyEventResult.handled;
      },
      child: Semantics(
        button: activate == null ? null : true,
        label: activate == null ? null : widget.label,
        onTap: activate,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3),
            border: activate != null && _focused
                ? Border.all(
                    color: BloatTheme.of(context).colors.accent,
                    width: 2,
                  )
                : null,
          ),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: activate,
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

Widget _messageColumns({
  required TimestampLayout layout,
  required Widget timestamp,
  required List<Widget> children,
}) {
  final row = Row(
    crossAxisAlignment: CrossAxisAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: children,
  );
  return layout.aboveMessage
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [timestamp, const SizedBox(height: 3), row],
        )
      : row;
}

// Most rows have no overlays. Keep their normal layout shallow; receipt and
// unread overlays retain the same Stack layout when present.
Widget _stackIfNeeded({required List<Widget> children}) =>
    children.length == 1 ? children.single : Stack(children: children);
