import 'dart:async';

import '../../app/native_widgets.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/symbols.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../platform/desktop_shortcuts.dart';

class RoomSidebar extends StatefulWidget {
  const RoomSidebar({
    super.key,
    required this.controller,
    required this.onSwitchRoom,
    required this.onToggleTheme,
    required this.onSignOut,
    this.onAccountSettings,
    this.onAppearanceSettings,
    this.onNewDirectMessage,
    this.onJoinRoom,
    this.onCreateRoom,
    this.onOpenMessageLink,
    this.onAbout,
  });
  final ChatController controller;
  final VoidCallback onSwitchRoom, onToggleTheme, onSignOut;
  final VoidCallback? onAccountSettings,
      onAppearanceSettings,
      onNewDirectMessage,
      onJoinRoom,
      onCreateRoom,
      onOpenMessageLink,
      onAbout;
  @override
  State<RoomSidebar> createState() => _RoomSidebarState();
}

class _RoomSidebarState extends State<RoomSidebar> {
  final _search = TextEditingController();
  bool _menuOpen = false;

  Future<void> _roomMenu(String roomId, Offset position) async {
    final controller = widget.controller;
    if (_menuOpen || !controller.canConfigureRoomNotifications) return;
    final room = controller.rooms.value
        .where((r) => r.id == roomId)
        .firstOrNull;
    if (room == null) return;
    final action = controller.roomActions.value[roomId];
    final muted = room.notificationMode == RoomNotificationMode.muted;
    _menuOpen = true;
    final reveal = controller.obscureConversation();
    try {
      bool? desired;
      try {
        desired = await showBloatMenu<bool>(
          context: context,
          position: position,
          items: [
            BloatMenuItem(
              value: !muted,
              enabled: action?.busy != true && room.notificationMode != null,
              child: Text(
                action?.operation ??
                    (room.notificationMode == null
                        ? 'Notification settings unavailable'
                        : muted
                        ? 'Unmute conversation'
                        : 'Mute conversation'),
              ),
            ),
          ],
        );
      } finally {
        reveal();
        _menuOpen = false;
      }
      if (mounted && desired != null) {
        await controller.setRoomMuted(roomId, desired);
      }
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not change notification settings. Try again.',
        );
      }
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Widget _section(String title, int count) => Padding(
    padding: const EdgeInsets.fromLTRB(9, 16, 8, 6),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: BloatTheme.of(context).colors.secondaryText,
            ),
          ),
        ),
        Text(
          '$count',
          style: TextStyle(
            fontSize: 10,
            color: BloatTheme.of(context).colors.secondaryText,
          ),
        ),
      ],
    ),
  );
  Widget? _readBadges(ChatRoom room, BloatColors colors) {
    if (room.unreadCount == 0 && room.mentionCount == 0 && !room.markedUnread) {
      return null;
    }
    Widget badge(String label, String hint, bool highlight) => GlassTooltip(
      message: hint,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: highlight ? colors.accent : colors.text.withValues(alpha: .08),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w500,
            color: highlight ? colors.accentText : colors.secondaryText,
          ),
        ),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        if (room.markedUnread)
          GlassTooltip(
            message: 'Unread reminder',
            child: Icon(
              CupertinoIcons.bookmark,
              key: ValueKey('unread-reminder-${room.id}'),
              size: 13,
              color: colors.accent,
            ),
          ),
        if (room.unreadCount > 0)
          badge(
            room.unreadCount > 999 ? '999+' : '${room.unreadCount}',
            '${room.unreadCount} unread messages',
            false,
          ),
        if (room.mentionCount > 0)
          badge(
            room.mentionCount > 99 ? '@99+' : '@${room.mentionCount}',
            '${room.mentionCount} unread mentions',
            true,
          ),
      ],
    );
  }

  Widget _room(ChatRoom room) {
    final selected = widget.controller.selection.value?.id == room.id;
    final colors = BloatTheme.of(context).colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 1),
      child: Semantics(
        selected: selected,
        child: SizedBox(
          height: (MediaQuery.textScalerOf(context).scale(13) * 1.2 + 8).clamp(
            33,
            double.infinity,
          ),
          child: GestureDetector(
            onSecondaryTapDown: (details) =>
                unawaited(_roomMenu(room.id, details.globalPosition)),
            child: GlassButton(
              key: ValueKey('room-${room.id}'),
              size: GlassControlSize.small,
              borderRadius: BorderRadius.circular(6),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              style: selected
                  ? GlassButtonStyle.tinted
                  : GlassButtonStyle.plain,
              onPressed: () => unawaited(widget.controller.selectRoom(room)),
              child: Row(
                children: [
                  BloatSymbolIcon(
                    room.encrypted ? BloatSymbol.lock : BloatSymbol.channel,
                    size: 16,
                    color: selected ? colors.accent : colors.secondaryText,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      room.name,
                      textAlign: TextAlign.left,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight:
                            selected ||
                                room.unreadCount > 0 ||
                                room.markedUnread
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                  if (widget.controller.roomActions.value[room.id]?.busy ==
                      true) ...[
                    const SizedBox(width: 6),
                    CupertinoActivityIndicator(
                      key: ValueKey('room-busy-${room.id}'),
                      radius: 5,
                    ),
                  ],
                  if (room.notificationMode == RoomNotificationMode.muted) ...[
                    const SizedBox(width: 6),
                    GlassTooltip(
                      message: 'Notifications muted',
                      child: Icon(
                        CupertinoIcons.bell_slash,
                        key: ValueKey('room-muted-${room.id}'),
                        size: 13,
                        color: colors.secondaryText,
                      ),
                    ),
                  ],
                  if (_readBadges(room, colors) case final badge?) ...[
                    const SizedBox(width: 6),
                    badge,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final user = widget.controller.backend.userId
        .split(':')
        .first
        .replaceFirst('@', '');
    return GlassSurface(
      key: const ValueKey('sidebar-glass'),
      borderRadius: BorderRadius.zero,
      showBorder: false,
      shadow: false,
      child: ColoredBox(
        color: CupertinoColors.transparent,
        child: Column(
          children: [
            Container(
              key: const ValueKey('room-sidebar-header'),
              color: colors.material,
              foregroundDecoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: SizedBox(
                height: 44,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(17, 0, 9, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: ListenableBuilder(
                          listenable: Listenable.merge([
                            widget.controller.selectedSpace,
                            widget.controller.rooms,
                          ]),
                          builder: (context, _) => Text(
                            widget.controller.rooms.value
                                    .where(
                                      (r) =>
                                          r.id ==
                                          widget.controller.selectedSpace.value,
                                    )
                                    .firstOrNull
                                    ?.name ??
                                'Conversations',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                      ListenableBuilder(
                        listenable: Listenable.merge([
                          widget.controller.rooms,
                          widget.controller.selectedSpace,
                        ]),
                        builder: (context, _) => Padding(
                          padding: const EdgeInsets.only(right: 7),
                          child: Text(
                            '${widget.controller.visibleRooms.length}',
                            style: TextStyle(
                              fontSize: 10,
                              color: colors.secondaryText,
                            ),
                          ),
                        ),
                      ),
                      BloatIconButton(
                        tooltip:
                            'Quick switcher (${desktopShortcutLabel('K')})',
                        onPressed: widget.onSwitchRoom,
                        icon: const BloatSymbolIcon(
                          BloatSymbol.switcher,
                          size: 16,
                        ),
                      ),
                      BloatMenuButton<String>(
                        key: const ValueKey('new-conversation'),
                        tooltip: 'New conversation',
                        enabled: widget.onNewDirectMessage != null,
                        icon: const BloatSymbolIcon(
                          BloatSymbol.compose,
                          size: 17,
                        ),
                        onSelected: (value) => switch (value) {
                          'dm' => widget.onNewDirectMessage?.call(),
                          'create' => widget.onCreateRoom?.call(),
                          'link' => widget.onOpenMessageLink?.call(),
                          _ => widget.onJoinRoom?.call(),
                        },
                        itemBuilder: (_) => [
                          BloatMenuItem(
                            value: 'dm',
                            child: Text('New direct message…'),
                          ),
                          if (widget.onCreateRoom != null)
                            const BloatMenuItem(
                              value: 'create',
                              child: Text('Create encrypted room…'),
                            ),
                          const BloatMenuItem(
                            value: 'join',
                            child: Text('Join a room…'),
                          ),
                          BloatMenuItem(
                            value: 'link',
                            child: Text(
                              'Open message link… (${desktopShortcutLabel('L')})',
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              child: BloatTextField(
                key: const ValueKey('conversation-search'),
                controller: _search,
                onChanged: (_) => setState(() {}),
                placeholder: 'Find a conversation',
                leading: Padding(
                  padding: const EdgeInsets.all(7),
                  child: BloatSymbolIcon(
                    BloatSymbol.search,
                    size: 14,
                    color: colors.secondaryText,
                  ),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                style: const TextStyle(fontSize: 12),
              ),
            ),
            ValueListenableBuilder(
              valueListenable: widget.controller.verificationOffers,
              builder: (context, offers, _) => offers.isEmpty
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: BloatTextButton(
                        onPressed: widget.onAccountSettings,
                        child: Text(
                          'Review device verification (${offers.length})',
                        ),
                      ),
                    ),
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  widget.controller.rooms,
                  widget.controller.selectedSpace,
                  widget.controller.selection,
                  widget.controller.invitations,
                  widget.controller.invitation,
                  widget.controller.roomActions,
                ]),
                builder: (context, _) {
                  final query = _search.text.toLowerCase();
                  final rooms = widget.controller.visibleRooms
                      .where((r) => r.name.toLowerCase().contains(query))
                      .toList();
                  final invites = widget.controller.invitations.value
                      .where(
                        (i) =>
                            i.name.toLowerCase().contains(query) ||
                            i.inviterId.toLowerCase().contains(query),
                      )
                      .toList();
                  if (rooms.isEmpty && invites.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        query.isEmpty
                            ? 'Start a conversation, join a room, or accept an invitation.'
                            : 'No conversations found.',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: colors.secondaryText,
                        ),
                      ),
                    );
                  }
                  return ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount:
                        invites.length +
                        rooms.length +
                        (invites.isEmpty ? 1 : 2),
                    itemBuilder: (context, index) {
                      if (invites.isNotEmpty) {
                        if (index == 0) {
                          return _section('Invitations', invites.length);
                        }
                        if (index <= invites.length) {
                          final invite = invites[index - 1];
                          return Semantics(
                            selected:
                                widget.controller.invitation.value?.id ==
                                invite.id,
                            child: BloatListRow(
                              key: ValueKey('invitation-${invite.id}'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                              ),
                              leading: Icon(
                                CupertinoIcons.envelope,
                                size: 16,
                                color: colors.accent,
                              ),
                              title: Text(
                                invite.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                              subtitle: Text(
                                'From ${invite.inviterName}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11),
                              ),
                              onTap: () => unawaited(
                                widget.controller.selectInvitation(invite),
                              ),
                            ),
                          );
                        }
                      }
                      final offset = invites.isEmpty ? 0 : invites.length + 1;
                      if (index == offset) {
                        return invites.isEmpty
                            ? const SizedBox(height: 10)
                            : _section('Conversations', rooms.length);
                      }
                      return _room(rooms[index - offset - 1]);
                    },
                  );
                },
              ),
            ),
            ValueListenableBuilder<ConnectionStatus>(
              valueListenable: widget.controller.connection,
              builder: (context, status, _) {
                if (status == ConnectionStatus.online &&
                    !widget.controller.backend.isPreview) {
                  return const SizedBox.shrink();
                }
                final label = widget.controller.backend.isPreview
                    ? 'Local preview · no network'
                    : switch (status) {
                        ConnectionStatus.online => 'Connected',
                        ConnectionStatus.connecting => 'Connecting…',
                        ConnectionStatus.reconnecting =>
                          'Offline · reconnecting…',
                        ConnectionStatus.expired =>
                          'Session expired · sign in again',
                        ConnectionStatus.stopped => 'Disconnected',
                      };
                return Padding(
                  padding: const EdgeInsets.fromLTRB(17, 8, 12, 5),
                  child: Row(
                    children: [
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: colors.accent,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          label,
                          style: TextStyle(
                            fontSize: 10,
                            color: colors.secondaryText,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(13, 4, 8, 9),
              child: Row(
                children: [
                  BloatSymbolIcon(
                    BloatSymbol.person,
                    size: 17,
                    color: colors.secondaryText,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: GlassTooltip(
                      message: widget.controller.backend.userId,
                      child: Text(
                        user,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.secondaryText,
                        ),
                      ),
                    ),
                  ),
                  BloatIconButton(
                    tooltip: 'Account settings',
                    onPressed: widget.onAccountSettings,
                    icon: const BloatSymbolIcon(BloatSymbol.settings, size: 16),
                  ),
                  BloatIconButton(
                    tooltip: widget.onAppearanceSettings == null
                        ? 'Toggle light and dark theme'
                        : 'Appearance',
                    onPressed:
                        widget.onAppearanceSettings ?? widget.onToggleTheme,
                    icon: const BloatSymbolIcon(
                      BloatSymbol.appearance,
                      size: 16,
                    ),
                  ),
                  BloatIconButton(
                    tooltip: 'About Bloat',
                    onPressed: widget.onAbout,
                    icon: const BloatSymbolIcon(BloatSymbol.info, size: 16),
                  ),
                  BloatIconButton(
                    tooltip: 'Sign out',
                    onPressed: widget.onSignOut,
                    icon: const BloatSymbolIcon(BloatSymbol.signOut, size: 16),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
