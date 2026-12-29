import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:glass/glass.dart' show GlassTheme;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/appearance.dart';
import '../../core/chat_controller.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';
import '../../core/room_features_backend.dart';
import '../account/user_verification.dart';
import '../rooms/conversation_tools_dialog.dart';
import '../rooms/member_safety_dialog.dart';
import 'edit_history_dialog.dart';
import 'mobile_message_menu.dart';
import 'mobile_message_selection.dart';
import 'message_action_icons.dart';
import 'reaction_picker.dart';
import 'spoiler_text.dart';
import 'timeline_layout.dart';
import 'timeline_selection.dart';
import '../../platform/mobile_platform.dart';

/// Context actions stay outside the IRC columns. The button occupies the
/// existing right gutter; pointer scrolling and text selection remain native.
/// On desktop, the hover actions chosen in Appearance appear as icon buttons
/// to its left while the pointer is over the message.
class MessageActions extends StatefulWidget {
  const MessageActions({
    super.key,
    required this.controller,
    required this.roomId,
    required this.message,
    this.draftKey,
    this.receiptsInset = 0,
    required this.child,
  });
  final ChatController controller;
  final String roomId;
  final String? draftKey;
  final ChatMessage message;

  /// How far the row's read receipts reach from its right edge, from
  /// `MessageReaders.inset`. Hover buttons float at the top right; on a
  /// one-line row they would cover the receipts and hide them from the very
  /// pointer that reveals them. On a row with receipts that offers hover
  /// buttons, the whole toolbar sits left of the receipts. The actions button
  /// alone has its own gutter beside them.
  final double receiptsInset;
  final Widget child;
  @override
  State<MessageActions> createState() => _MessageActionsState();
}

class _MessageActionsState extends State<MessageActions> {
  bool _hover = false, _focus = false, _open = false, _selecting = false;
  MessageHoverAction? _running;
  String? _secondarySelection;
  final _buttonKey = GlobalKey();
  final _actionFocus = FocusNode(debugLabel: 'Message actions');

  bool get _canOpenThread =>
      !widget.controller.timeline.value.isThread &&
      widget.controller.canUseThreads &&
      widget.message.eventId != null;

  /// Whether the menu offers [action] for this message. The hover buttons
  /// use the same test, so a button never offers what its menu item would not.
  bool _offers(MessageHoverAction action) {
    final controller = widget.controller, message = widget.message;
    final canAct = controller.canActOnMessages;
    return switch (action) {
      MessageHoverAction.reply => canAct && message.canReply,
      MessageHoverAction.thread => _canOpenThread,
      MessageHoverAction.react => canAct && message.canReact,
      MessageHoverAction.edit => canAct && message.canEdit,
      MessageHoverAction.copy => message.kind == MessageKind.text,
      MessageHoverAction.forward =>
        controller.rooms.value.any((room) => room.id == widget.roomId) &&
            controller.canForwardMessage(message),
    };
  }

  String _threadLabel() {
    final message = widget.message;
    final visibleReplies = widget.controller.timeline.value.messages
        .where((m) => m.threadRootId == message.eventId)
        .length;
    final count = message.threadReplyCount > visibleReplies
        ? message.threadReplyCount
        : visibleReplies;
    return message.threadRootId != null || count > 0
        ? 'View thread ($count)'
        : 'Reply in thread';
  }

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

  Future<void> _menu([Offset? point]) => _act(point: point);

  /// A hover button runs its menu item's action directly. React still asks
  /// which reaction, with the menu's reaction row below the button.
  Future<void> _quick(MessageHoverAction action, Offset anchor) =>
      _act(point: anchor, quick: action);

  Future<void> _act({
    Offset? point,
    MessageHoverAction? quick,
    String? selection,
  }) async {
    if (_open || quick != null && !_offers(quick)) return;
    _open = true;
    if (quick != null) setState(() => _running = quick);
    // Reads pause while a menu or dialog covers the conversation. Reply,
    // thread, edit and copy hover buttons open nothing over it.
    final restore =
        quick == null ||
            quick == MessageHoverAction.react ||
            quick == MessageHoverAction.forward
        ? widget.controller.obscureConversation()
        : () {};
    final message = widget.message,
        controller = widget.controller,
        room = widget.roomId,
        draftKey = widget.draftKey ?? widget.roomId;
    final targetRoom = controller.rooms.value
        .where((r) => r.id == room)
        .firstOrNull;
    final mobile = mobilePlatform;
    final canAct = controller.canActOnMessages;
    final canReact = _offers(MessageHoverAction.react);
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

    if (selection != null && selection.isNotEmpty) {
      addGroup([
        const BloatMenuItem(
          value: 'copy-selection',
          child: Text('Copy selection'),
        ),
      ]);
    }
    addGroup([
      if (_offers(MessageHoverAction.reply))
        const BloatMenuItem(value: 'reply', child: Text('Reply')),
      if (_offers(MessageHoverAction.thread))
        BloatMenuItem(value: 'thread', child: Text(_threadLabel())),
      if (_offers(MessageHoverAction.forward))
        const BloatMenuItem(value: 'forward', child: Text('Forward…')),
    ]);
    final quickEmoji = quickReactions(controller.pickerRecents.reactions);
    final icons = [
      for (final emoji in quickEmoji)
        BloatMenuIcon(
          value: 'react:$emoji',
          label: quickReactionLabel(emoji, selected: selected.contains(emoji)),
          toggled: selected.contains(emoji),
          child: Text(emoji, style: const TextStyle(fontSize: 19)),
        ),
      const BloatMenuIcon(
        value: 'custom',
        label: 'Choose emoji…',
        child: Icon(CupertinoIcons.plus_circle, size: 19),
      ),
    ];
    // Seven icons fit the menu's width. More wrap into rows of six.
    final reactions = [
      if (icons.length <= 7)
        BloatMenuIconRow<String>(icons)
      else
        for (var start = 0; start < icons.length; start += 6)
          BloatMenuIconRow<String>(
            icons.sublist(start, math.min(start + 6, icons.length)),
            columns: 6,
          ),
    ];
    if (!mobile && canReact) addGroup(reactions);
    addGroup([
      if (_offers(MessageHoverAction.edit))
        const BloatMenuItem(value: 'edit', child: Text('Edit message')),
      if (_offers(MessageHoverAction.copy))
        const BloatMenuItem(value: 'copy', child: Text('Copy text')),
      // Copy text keeps spoilers hidden; this is the way to copy them.
      if (_offers(MessageHoverAction.copy) &&
          textWithoutSpoilers(message.formattedBody) != null)
        const BloatMenuItem(
          value: 'copy-spoilers',
          child: Text('Copy with spoilers'),
        ),
      if (canShowEditHistory(controller, message))
        const BloatMenuItem(
          value: 'edit-history',
          child: Text('Edit history…'),
        ),
      if (mobile && message.kind == MessageKind.text && message.body.isNotEmpty)
        const BloatMenuItem(value: 'select', child: Text('Select text')),
      if (sentEvent && controller.accountBackend is RoomPinsBackend)
        const BloatMenuItem(value: 'pins', child: Text('Pinned messages…')),
    ]);
    addGroup([
      // Opens the existing direct conversation with the sender, or starts
      // one, without copying their ID into New conversation.
      if (controller.canManageRooms &&
          !message.isOwn &&
          message.senderId.startsWith('@'))
        BloatMenuItem(
          value: 'message-sender',
          child: Text('Message ${message.senderName}'),
        ),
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
      if (quick == MessageHoverAction.react) {
        choice = await showBloatMenu<String>(
          context: context,
          position: anchor,
          items: reactions,
          maxWidth: 268,
        );
      } else if (quick != null) {
        choice = quick.name;
      } else if (mobile) {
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
          reactions: quickEmoji,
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
      final recoveryId = switch (action) {
        'retry' || 'cancel' => message.transactionId,
        _ when action.startsWith('retry-change:') => action.substring(13),
        _ when action.startsWith('cancel-change:') => action.substring(14),
        _ => null,
      };
      if (recoveryId != null) {
        await _run(
          () => recoverMessageFromShortcut(
            context,
            controller,
            room,
            recoveryId,
            retry: action.startsWith('retry'),
          ),
        );
        return;
      }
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
      } else if (action == 'message-sender') {
        await _run(() => controller.startDirectMessage(message.senderId));
      } else if (action == 'select') {
        setState(() => _selecting = true);
      } else if (action == 'copy-selection' && selection != null) {
        await Clipboard.setData(ClipboardData(text: selection));
      } else if (action == 'copy') {
        await Clipboard.setData(
          ClipboardData(
            text: textWithoutSpoilers(message.formattedBody) ?? message.body,
          ),
        );
      } else if (action == 'copy-spoilers') {
        await Clipboard.setData(ClipboardData(text: message.body));
      } else if (action == 'edit-history') {
        await showEditHistory(
          context,
          controller: controller,
          roomId: room,
          message: message,
        );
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
      _running = null;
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
    // Built only for the row under the pointer, and kept while one of its
    // buttons is still running (React's reaction row covers the row).
    final chosen =
        (_hover || _running != null) &&
            MessageHoverAction.supportedOn(defaultTargetPlatform)
        ? BloatTheme.of(context).preferences.hoverActions
        : const <MessageHoverAction>{};
    final hover = chosen.isEmpty
        ? const <MessageHoverAction>[]
        : [
            for (final action in MessageHoverAction.values)
              if (chosen.contains(action) && _offers(action)) action,
          ];
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) {
          if (!mobilePlatform) {
            _secondarySelection = TimelineSelection.selectedTextAt(
              context,
              details.globalPosition,
            );
          }
        },
        onSecondaryTapCancel: () => _secondarySelection = null,
        onSecondaryTapUp: (details) {
          final selection = _secondarySelection;
          _secondarySelection = null;
          // A held secondary press can show Flutter's selection toolbar
          // before the message wins the gesture. Keep the menu unobstructed.
          context
              .findAncestorStateOfType<SelectableRegionState>()
              ?.hideToolbar();
          unawaited(_act(point: details.globalPosition, selection: selection));
        },
        onLongPressStart: mobilePlatform && !_selecting
            ? (details) {
                unawaited(HapticFeedback.selectionClick());
                unawaited(_menu(details.globalPosition));
              }
            : null,
        child: Stack(
          children: [
            if (mobilePlatform)
              MobileMessageSelection(
                onFinished: _selecting
                    ? () => setState(() => _selecting = false)
                    : null,
                child: widget.child,
              )
            else
              widget.child,
            Positioned(
              top: 0,
              right: _clearsReceipts(context) ? widget.receiptsInset : 0,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hover.isNotEmpty) _hoverButtons(context, hover),
                  _actionButton(context, joined: hover.isNotEmpty),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Whether the toolbar keeps left of the row's read receipts: it does when
  /// this message offers hover buttons, whether or not they are showing, so
  /// the toolbar never moves while it or its menu is open.
  bool _clearsReceipts(BuildContext context) =>
      widget.receiptsInset > 0 &&
      MessageHoverAction.supportedOn(defaultTargetPlatform) &&
      BloatTheme.of(context).preferences.hoverActions.any(_offers);

  /// Pointer-only icon buttons; keyboard users reach every action through the
  /// row's single focus stop and its menu.
  Widget _hoverButtons(BuildContext context, List<MessageHoverAction> actions) {
    final colors = BloatTheme.of(context).colors;
    return DecoratedBox(
      key: const ValueKey('message-hover-actions'),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: const BorderRadius.horizontal(left: Radius.circular(4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final action in actions)
            _hoverButton(
              action,
              switch (action) {
                MessageHoverAction.thread => _threadLabel(),
                MessageHoverAction.forward => 'Forward…',
                _ => action.label,
              },
              active: _running == action,
              colors: colors,
            ),
        ],
      ),
    );
  }

  Widget _hoverButton(
    MessageHoverAction action,
    String label, {
    required bool active,
    required BloatColors colors,
  }) => Builder(
    key: ValueKey('message-hover-${action.name}'),
    builder: (button) {
      void activate() {
        final box = button.findRenderObject() as RenderBox?;
        if (box == null || !box.attached) return;
        unawaited(
          _quick(action, box.localToGlobal(Offset(0, box.size.height))),
        );
      }

      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Semantics(
          button: true,
          label: label,
          onTap: activate,
          child: GlassTooltip(
            message: label,
            excludeFromSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: activate,
              child: SizedBox(
                width: 22,
                height: 23,
                child: Icon(
                  messageActionIcon(action.name),
                  size: 15,
                  color: active ? colors.accent : colors.text,
                ),
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _actionButton(BuildContext context, {bool joined = false}) {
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
                width: TimelineLayout.actionButtonWidth,
                height: 23,
                child: visible
                    ? DecoratedBox(
                        decoration: BoxDecoration(
                          color: colors.surface,
                          borderRadius: joined
                              ? const BorderRadius.horizontal(
                                  right: Radius.circular(4),
                                )
                              : BorderRadius.circular(4),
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
