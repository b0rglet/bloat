import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:glass/glass.dart' show GlassTheme;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';
import '../../core/room_features_backend.dart';
import '../account/user_verification.dart';
import '../rooms/conversation_tools_dialog.dart';
import '../rooms/member_safety_dialog.dart';
import 'mobile_message_menu.dart';
import 'mobile_message_selection.dart';
import 'reaction_picker.dart';

/// Context actions stay outside the IRC columns. The button occupies the
/// existing right gutter; pointer scrolling and text selection remain native.
class MessageActions extends StatefulWidget {
  const MessageActions({
    super.key,
    required this.controller,
    required this.roomId,
    required this.message,
    this.draftKey,
    required this.child,
  });
  final ChatController controller;
  final String roomId;
  final String? draftKey;
  final ChatMessage message;
  final Widget child;
  @override
  State<MessageActions> createState() => _MessageActionsState();
}

class _MessageActionsState extends State<MessageActions> {
  bool _hover = false, _focus = false, _open = false, _selecting = false;
  final _buttonKey = GlobalKey();
  final _actionFocus = FocusNode(debugLabel: 'Message actions');

  bool get _canOpenThread =>
      !widget.controller.timeline.value.isThread &&
      widget.controller.canUseThreads &&
      widget.message.eventId != null;

  @override
  void dispose() {
    _actionFocus.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not change this message. Try again.',
        );
      }
    }
  }

  Future<void> _menu([Offset? point]) async {
    if (_open) return;
    _open = true;
    final restore = widget.controller.obscureConversation();
    final message = widget.message,
        controller = widget.controller,
        room = widget.roomId,
        draftKey = widget.draftKey ?? widget.roomId;
    final visibleReplies = controller.timeline.value.messages
        .where((m) => m.threadRootId == message.eventId)
        .length;
    final count = message.threadReplyCount > visibleReplies
        ? message.threadReplyCount
        : visibleReplies;
    final targetRoom = controller.rooms.value
        .where((r) => r.id == room)
        .firstOrNull;
    final mobile = defaultTargetPlatform == TargetPlatform.iOS;
    final canAct = controller.canActOnMessages;
    final canReact = canAct && message.canReact;
    final sentEvent = targetRoom != null && message.eventId != null;
    final selected = {
      for (final reaction in message.reactions)
        if (reaction.selected) reaction.key,
    };
    final entries = <BloatMenuEntry<String>>[];
    void addGroup(List<BloatMenuEntry<String>> group) {
      if (group.isEmpty) return;
      if (entries.isNotEmpty) entries.add(const BloatMenuDivider());
      entries.addAll(group);
    }

    addGroup([
      if (canAct && message.canReply)
        const BloatMenuItem(value: 'reply', child: Text('Reply')),
      if (_canOpenThread)
        BloatMenuItem(
          value: 'thread',
          child: Text(
            message.threadRootId != null || count > 0
                ? 'View thread ($count)'
                : 'Reply in thread',
          ),
        ),
      if (targetRoom != null && controller.canForwardMessage(message))
        const BloatMenuItem(value: 'forward', child: Text('Forward…')),
    ]);
    if (!mobile && canReact) {
      addGroup([
        BloatMenuIconRow([
          for (final entry in quickMessageReactions.entries)
            BloatMenuIcon(
              value: 'react:${entry.key}',
              label:
                  '${selected.contains(entry.key) ? "Remove" : "React with"} ${entry.value}',
              toggled: selected.contains(entry.key),
              child: Text(entry.key, style: const TextStyle(fontSize: 19)),
            ),
          const BloatMenuIcon(
            value: 'custom',
            label: 'Choose emoji…',
            child: Icon(CupertinoIcons.plus_circle, size: 19),
          ),
        ]),
      ]);
    }
    addGroup([
      if (canAct && message.canEdit)
        const BloatMenuItem(value: 'edit', child: Text('Edit message')),
      if (message.kind == MessageKind.text)
        const BloatMenuItem(value: 'copy', child: Text('Copy text')),
      if (mobile && message.kind == MessageKind.text && message.body.isNotEmpty)
        const BloatMenuItem(value: 'select', child: Text('Select text')),
      if (sentEvent && controller.accountBackend is RoomPinsBackend)
        const BloatMenuItem(value: 'pins', child: Text('Pinned messages…')),
    ]);
    addGroup([
      if (controller.accountBackend is RoomAdministrationBackend &&
          !message.isOwn) ...[
        const BloatMenuItem(
          value: 'member-safety',
          child: Text('User actions…'),
        ),
        if (message.eventId != null)
          const BloatMenuItem(value: 'report', child: Text('Report message…')),
      ],
      if (message.authenticity != MessageAuthenticity.unknown)
        const BloatMenuItem(
          value: 'security',
          child: Text('Message security…'),
        ),
      if (canVerifyUser(controller.accountBackend, message.senderId))
        const BloatMenuItem(value: 'verify-user', child: Text('Verify user…')),
    ]);
    if (canAct) {
      if (message.transactionId != null && message.status != SendStatus.sent) {
        addGroup([
          if (message.status == SendStatus.failed)
            const BloatMenuItem(value: 'retry', child: Text('Retry send')),
          const BloatMenuItem(value: 'cancel', child: Text('Cancel send')),
          if (targetRoom != null &&
              controller.accountBackend is RoomSendRecoveryBackend)
            const BloatMenuItem(
              value: 'failed-sends',
              child: Text('Review failed sends…'),
            ),
        ]);
      }
      for (final change in message.pendingChanges) {
        addGroup([
          BloatMenuItem(
            enabled: false,
            child: Text(
              '${change.kind[0].toUpperCase()}${change.kind.substring(1)} ${change.failed ? 'failed' : 'waiting to send'}',
            ),
          ),
          if (change.canRetry)
            BloatMenuItem(
              value: 'retry-change:${change.transactionId}',
              child: Text('Retry ${change.kind}'),
            ),
          BloatMenuItem(
            value: 'cancel-change:${change.transactionId}',
            child: Text('Cancel ${change.kind}'),
          ),
        ]);
      }
      if (message.canRedact) {
        addGroup([
          const BloatMenuItem(value: 'redact', child: Text('Remove message')),
        ]);
      }
    }
    try {
      if (entries.isEmpty && !canReact) return;
      final button =
          _buttonKey.currentContext?.findRenderObject() as RenderBox?;
      final anchor =
          point ?? button!.localToGlobal(Offset(0, button.size.height));
      final String? choice;
      if (mobile) {
        final route = MobileMessageMenu(
          touch: anchor,
          rowBounds: () {
            if (!mounted) return null;
            final row = context.findRenderObject();
            return row is RenderBox && row.attached && row.hasSize
                ? row.localToGlobal(Offset.zero) & row.size
                : null;
          },
          items: entries.whereType<BloatMenuItem<String>>().toList(),
          message: message,
          canReact: canReact,
          reducedMotion: GlassTheme.reduceMotionOf(context),
          barrierLabel: CupertinoLocalizations.of(context)
              .modalBarrierDismissLabel,
        );
        choice = await Navigator.of(context, rootNavigator: true).push(route);
        // Wait for the overlay to release focus before presenting selection
        // handles, another sheet or a composer on the original message.
        await route.completed;
      } else {
        choice = await showBloatMenu<String>(
          context: context,
          position: anchor,
          items: entries,
          maxWidth: 268,
        );
      }
      if (!mounted ||
          choice == null ||
          widget.message.id != message.id ||
          widget.roomId != room ||
          !identical(widget.controller, controller)) {
        return;
      }
      final String action = choice;
      final roomTool = switch (action) {
        'forward' => RoomTool.forwarding,
        'pins' => RoomTool.pins,
        'failed-sends' => RoomTool.failedSends,
        _ => null,
      };
      if (roomTool != null && targetRoom != null) {
        await _run(
          () => showConversationTool(
            context,
            controller,
            targetRoom,
            roomTool,
            message: message,
          ),
        );
      } else if (action == 'select') {
        setState(() => _selecting = true);
      } else if (action == 'copy') {
        await Clipboard.setData(ClipboardData(text: message.body));
      } else if (action == 'security') {
        if (!identical(widget.controller, controller) ||
            widget.roomId != room ||
            widget.message.id != message.id) {
          return;
        }
        await showMessageSecurityDetails(
          context,
          authenticity: widget.message.authenticity,
          senderId: widget.message.senderId,
          backend: controller.accountBackend,
          controller: controller,
        );
      } else if (action == 'verify-user') {
        await showUserVerification(
          context,
          backend: controller.accountBackend,
          userId: message.senderId,
        );
      } else if (action == 'member-safety') {
        await showMemberSafety(
          context,
          onIgnoreChanged: controller.invalidateConversationCache,
          backend: controller.accountBackend as RoomAdministrationBackend,
          roomId: room,
          userId: message.senderId,
        );
      } else if (action == 'report') {
        await showReportMessage(
          context,
          backend: controller.accountBackend as RoomAdministrationBackend,
          roomId: room,
          eventId: message.eventId!,
        );
      } else if (action == 'thread') {
        final targetRoom = controller.rooms.value
            .where((r) => r.id == room)
            .firstOrNull;
        if (targetRoom != null) {
          await _run(
            () => controller.openThread(
              targetRoom,
              message.threadRootId ?? message.eventId!,
            ),
          );
        }
      } else if (action == 'reply') {
        await _run(() async => controller.beginReply(draftKey, message));
      } else if (action == 'edit') {
        await _run(() async => controller.beginEdit(draftKey, message));
      } else if (action.startsWith('react:')) {
        await _run(
          () => controller.toggleReaction(room, message, action.substring(6)),
        );
      } else if (action == 'custom') {
        final picker = ReactionPicker(sheet: mobile, selected: selected);
        final key = mobile
            ? await showBloatActionSheet<String>(
                context: context,
                anchorPoint: anchor,
                builder: (_) => picker,
              )
            : await showBloatDialog<String>(
                context: context,
                builder: (_) => picker,
              );
        if (mounted &&
            key != null &&
            identical(controller, widget.controller) &&
            widget.roomId == room &&
            widget.message.id == message.id &&
            widget.message.canReact) {
          await _run(() => controller.toggleReaction(room, message, key));
        }
      } else if (action == 'retry') {
        await _run(() => controller.retryMessage(room, message.transactionId!));
      } else if (action == 'cancel') {
        await _run(
          () => controller.cancelMessage(room, message.transactionId!),
        );
      } else if (action.startsWith('retry-change:')) {
        await _run(() => controller.retryMessage(room, action.substring(13)));
      } else if (action.startsWith('cancel-change:')) {
        await _run(() => controller.cancelMessage(room, action.substring(14)));
      } else if (action == 'redact') {
        final confirmed = await showBloatDialog<bool>(
          context: context,
          builder: (context) => BloatDialog(
            title: Text(
              message.isOwn ? 'Remove your message?' : 'Remove this message?',
            ),
            content: const Text(
              'This removes the message for everyone in the conversation.',
            ),
            actions: [
              BloatTextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Keep message'),
              ),
              BloatButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Remove message'),
              ),
            ],
          ),
        );
        if (confirmed == true && mounted) {
          await _run(() => controller.redactMessage(room, message));
        }
      }
    } finally {
      // The popup may outlive its row after a room switch. Keep reads obscured
      // until that route actually closes, rather than releasing on row dispose.
      restore();
      _open = false;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final hasActions =
        message.authenticity != MessageAuthenticity.unknown ||
        message.kind == MessageKind.text ||
        _canOpenThread ||
        message.eventId != null &&
            widget.controller.accountBackend is RoomPinsBackend ||
        widget.controller.canActOnMessages &&
            (message.canReply ||
                message.canEdit ||
                message.canReact ||
                message.canRedact ||
                message.pendingChanges.isNotEmpty ||
                message.transactionId != null &&
                    message.status != SendStatus.sent);
    if (!hasActions) {
      return widget.child;
    }
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapUp: (details) => unawaited(_menu(details.globalPosition)),
        onLongPressStart:
            defaultTargetPlatform == TargetPlatform.iOS && !_selecting
            ? (details) {
                unawaited(HapticFeedback.selectionClick());
                unawaited(_menu(details.globalPosition));
              }
            : null,
        child: Stack(
          children: [
            if (defaultTargetPlatform == TargetPlatform.iOS)
              MobileMessageSelection(
                onFinished: _selecting
                    ? () => setState(() => _selecting = false)
                    : null,
                child: widget.child,
              )
            else
              widget.child,
            Positioned(top: 0, right: 0, child: _actionButton(context)),
          ],
        ),
      ),
    );
  }

  Widget _actionButton(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final visible = _hover || _focus || _open;
    void activate() => unawaited(_menu());
    // Keep one focus target per row. A general button/shortcut hierarchy adds
    // mount work even while its visual is hidden; these four activation keys
    // need only Focus. The semantic action remains available before hover.
    return Focus(
      focusNode: _actionFocus,
      onFocusChange: (value) => setState(() => _focus = value),
      onKeyEvent: (_, event) {
        final keyboard = HardwareKeyboard.instance;
        if (keyboard.isControlPressed ||
            keyboard.isAltPressed ||
            keyboard.isMetaPressed) {
          return KeyEventResult.ignored;
        }
        final key = event.logicalKey;
        final activates = keyboard.isShiftPressed
            ? key == LogicalKeyboardKey.f10
            : key == LogicalKeyboardKey.enter ||
                  key == LogicalKeyboardKey.space ||
                  key == LogicalKeyboardKey.contextMenu;
        if (!activates || event is KeyUpEvent) {
          return KeyEventResult.ignored;
        }
        if (event is KeyDownEvent) activate();
        return KeyEventResult.handled;
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Semantics(
          button: true,
          enabled: true,
          label: 'Message actions',
          onTap: activate,
          child: GlassTooltip(
            message: 'Message actions',
            excludeFromSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: () {
                _actionFocus.requestFocus();
                activate();
              },
              child: SizedBox(
                key: _buttonKey,
                width: 20,
                height: 23,
                child: visible
                    ? DecoratedBox(
                        decoration: BoxDecoration(
                          color: colors.surface,
                          borderRadius: BorderRadius.circular(4),
                          border: _focus
                              ? Border.all(color: colors.accent)
                              : null,
                        ),
                        child: Icon(
                          CupertinoIcons.ellipsis,
                          size: 17,
                          color: colors.text,
                        ),
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
