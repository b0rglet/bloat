import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../app/native_widgets.dart';
import '../../app/chrome.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/symbols.dart';
import '../../core/chat_controller.dart';
import '../../core/account_navigation.dart';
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
    this.navigation,
    this.onAddAccount,
    this.onAccountAction,
    this.onNewConversation,
  });
  final ChatController controller;
  final AccountNavigation? navigation;
  final VoidCallback? onAddAccount;
  final void Function(String accountId, String action)? onAccountAction;
  final void Function(String accountId, String action)? onNewConversation;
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

  Future<void> _roomMenu(
    ChatController controller,
    String roomId,
    Offset position,
  ) async {
    if (_menuOpen || !controller.canConfigureRoomNotifications) return;
    final room = controller.rooms.value
        .where((r) => r.id == roomId)
        .firstOrNull;
    if (room == null) return;
    final action = controller.roomActions.value[roomId];
    final muted = room.notificationMode == RoomNotificationMode.muted;
    _menuOpen = true;
    final reveal = widget.controller.obscureConversation();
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

  Widget _room(ChatRoom room, {AccountView? account}) {
    final owner = account?.controller ?? widget.controller;
    final navigation = widget.navigation;
    final qualified = account != null && navigation?.multiple == true;
    final ref = account == null
        ? null
        : (accountId: account.id, roomId: room.id);
    final showAccount = qualified && navigation?.grouped == false;
    final selected =
        owner.selection.value?.id == room.id &&
        (!qualified || navigation?.activeAccountId == account.id);
    final colors = BloatTheme.of(context).colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 1),
      child: Semantics(
        selected: selected,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: showAccount ? 47 : 33),
          child: GestureDetector(
            onSecondaryTapDown: (details) =>
                unawaited(_roomMenu(owner, room.id, details.globalPosition)),
            child: GlassButton(
              key: qualified ? ValueKey(ref!) : ValueKey('room-${room.id}'),
              size: GlassControlSize.small,
              borderRadius: BorderRadius.circular(
                BloatChromeScope.isMacOSOf(context) ? 8 : 6,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              style: selected
                  ? GlassButtonStyle.tinted
                  : GlassButtonStyle.plain,
              onPressed: () => _navigate(
                account == null || navigation == null
                    ? owner.selectRoom(room)
                    : navigation.openRoom((
                        accountId: account.id,
                        roomId: room.id,
                      )),
              ),
              child: Row(
                children: [
                  BloatSymbolIcon(
                    room.encrypted ? BloatSymbol.lock : BloatSymbol.channel,
                    size: 16,
                    color:
                        selected &&
                            (!BloatChromeScope.isMacOSOf(context) ||
                                BloatChromeScope.activeOf(context))
                        ? colors.accent
                        : colors.secondaryText,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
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
                        if (showAccount)
                          Text(
                            account.userId,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: colors.secondaryText,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (owner.roomActions.value[room.id]?.busy == true) ...[
                    const SizedBox(width: 6),
                    CupertinoActivityIndicator(
                      key: qualified
                          ? ValueKey(('busy', ref!))
                          : ValueKey('room-busy-${room.id}'),
                      radius: 5,
                    ),
                  ],
                  if (room.notificationMode == RoomNotificationMode.muted) ...[
                    const SizedBox(width: 6),
                    GlassTooltip(
                      message: 'Notifications muted',
                      child: Icon(
                        CupertinoIcons.bell_slash,
                        key: qualified
                            ? ValueKey(('muted', ref!))
                            : ValueKey('room-muted-${room.id}'),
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

  void _navigate(Future<void> operation) {
    unawaited(
      operation.catchError((Object error) {
        if (mounted) {
          showBloatNotice(
            context,
            error is ChatFailure
                ? error.message
                : 'Could not open this conversation. Try again.',
          );
        }
      }),
    );
  }

  Widget _accountSection(AccountView account, int count) => Row(
    children: [
      Expanded(child: _section(account.userId, count)),
      BloatMenuButton<String>(
        key: ValueKey(('account-menu', account.id)),
        tooltip: 'Manage ${account.userId}',
        icon: const Icon(CupertinoIcons.ellipsis, size: 16),
        onSelected: (action) =>
            widget.onAccountAction?.call(account.id, action),
        itemBuilder: (_) => [
          BloatMenuItem(
            value: 'select',
            enabled: account.controller != null,
            child: const Text('Open account'),
          ),
          if (account.controller != null)
            const BloatMenuItem(
              value: 'settings',
              child: Text('Account settings'),
            ),
          if (account.error != null && !account.restoring && !account.removing)
            const BloatMenuItem(
              value: 'retry',
              child: Text('Retry connection'),
            ),
          if (account.controller != null)
            const BloatMenuItem(
              value: 'signout',
              child: Text('Sign out of this account'),
            )
          else if (account.error != null &&
              !account.restoring &&
              !account.removing)
            const BloatMenuItem(
              value: 'remove',
              child: Text('Remove saved sign-in'),
            ),
        ],
      ),
    ],
  );

  Widget _multiAccountList() {
    final navigation = widget.navigation!;
    final query = _search.text.trim().toLowerCase();
    final rooms = navigation.visibleRooms
        .where(
          (entry) =>
              entry.room.name.toLowerCase().contains(query) ||
              entry.account.userId.toLowerCase().contains(query),
        )
        .toList();
    final invitations = navigation.invitations
        .where(
          (entry) =>
              entry.invitation.name.toLowerCase().contains(query) ||
              entry.invitation.inviterId.toLowerCase().contains(query) ||
              entry.account.userId.toLowerCase().contains(query),
        )
        .toList();
    final rows = <Object>[];
    if (navigation.grouped) {
      for (final account in navigation.accounts) {
        if (navigation.selectedSpace != null &&
            navigation.selectedSpace!.accountId != account.id) {
          continue;
        }
        final ownRooms = rooms
            .where((entry) => entry.account.id == account.id)
            .toList();
        final ownInvites = invitations
            .where((entry) => entry.account.id == account.id)
            .toList();
        if (query.isNotEmpty && ownRooms.isEmpty && ownInvites.isEmpty) {
          continue;
        }
        rows.add((
          account: account,
          count: ownRooms.length + ownInvites.length,
        ));
        if (account.controller == null) rows.add(account);
        rows.addAll(ownInvites);
        rows.addAll(ownRooms);
      }
    } else {
      rows.addAll(
        navigation.accounts.where((account) => account.controller == null),
      );
      if (invitations.isNotEmpty) {
        rows.add((title: 'Invitations', count: invitations.length));
        rows.addAll(invitations);
      }
      rooms.sort((a, b) {
        final byName = a.room.name.toLowerCase().compareTo(
          b.room.name.toLowerCase(),
        );
        return byName != 0
            ? byName
            : a.account.userId.compareTo(b.account.userId);
      });
      rows.addAll(rooms);
    }
    if (rows.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(20),
        child: Text('No conversations found.'),
      );
    }
    return ListView.builder(
      key: const ValueKey('account-conversation-list'),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      itemCount: rows.length,
      itemBuilder: (context, index) => switch (rows[index]) {
        AccountRoomEntry entry => _room(entry.room, account: entry.account),
        AccountInvitationEntry entry => BloatListRow(
          key: ValueKey(('invitation', entry.ref)),
          title: Text(entry.invitation.name),
          subtitle: Text(
            '${entry.account.userId} · From ${entry.invitation.inviterName}',
          ),
          leading: const Icon(CupertinoIcons.envelope, size: 16),
          onTap: () => _navigate(navigation.openInvitation(entry.ref)),
        ),
        ({AccountView account, int count}) section => _accountSection(
          section.account,
          section.count,
        ),
        ({String title, int count}) section => _section(
          section.title,
          section.count,
        ),
        AccountView account => Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!navigation.grouped) Text(account.userId),
              Text(
                account.removing
                    ? 'Removing saved sign-in…'
                    : account.restoring
                    ? 'Connecting…'
                    : account.error ?? 'Account unavailable',
                style: const TextStyle(fontSize: 12),
              ),
              if (account.error != null &&
                  !account.restoring &&
                  !account.removing)
                BloatTextButton(
                  onPressed: () =>
                      widget.onAccountAction?.call(account.id, 'retry'),
                  child: const Text('Retry'),
                ),
            ],
          ),
        ),
        _ => const SizedBox.shrink(),
      },
    );
  }

  @override
  Widget build(BuildContext context) => widget.navigation == null
      ? _build(context)
      : ListenableBuilder(
          listenable: widget.navigation!,
          builder: (context, _) => _build(context),
        );

  String? get _spaceTitle {
    final navigation = widget.navigation;
    final space = navigation?.selectedSpace;
    if (space == null) return null;
    final account = navigation!.account(space.accountId);
    final name = account?.controller?.rooms.value
        .where((room) => room.id == space.spaceId)
        .firstOrNull
        ?.name;
    return name == null
        ? 'Space'
        : navigation.multiple
        ? '${account!.userId} · $name'
        : name;
  }

  String? get _newAccountId =>
      widget.navigation?.selectedSpace?.accountId ??
      widget.navigation?.activeAccountId;

  Widget _surface(BuildContext context, {required Widget child}) =>
      BloatChromeScope.isMacOSOf(context)
      ? BloatChromeSurface(
          key: const ValueKey('sidebar-glass'),
          role: BloatChromeRole.sidebar,
          child: child,
        )
      : GlassSurface(
          key: const ValueKey('sidebar-glass'),
          borderRadius: BorderRadius.zero,
          showBorder: false,
          shadow: false,
          child: child,
        );

  Widget _build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final user = widget.controller.backend.userId
        .split(':')
        .first
        .replaceFirst('@', '');
    return _surface(
      context,
      child: ColoredBox(
        color: CupertinoColors.transparent,
        child: Column(
          children: [
            BloatChromeSurface(
              role: BloatChromeRole.toolbar,
              child: Container(
                key: const ValueKey('room-sidebar-header'),
                color: BloatChromeScope.isMacOSOf(context)
                    ? null
                    : colors.material,
                foregroundDecoration: BloatChromeScope.isMacOSOf(context)
                    ? null
                    : BoxDecoration(
                        border: Border(
                          bottom: BorderSide(color: colors.border),
                        ),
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
                              _spaceTitle ??
                                  (widget.navigation != null
                                      ? 'Conversations'
                                      : widget.controller.rooms.value
                                                .where(
                                                  (r) =>
                                                      r.id ==
                                                      widget
                                                          .controller
                                                          .selectedSpace
                                                          .value,
                                                )
                                                .firstOrNull
                                                ?.name ??
                                            'Conversations'),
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
                              '${widget.navigation?.visibleRooms.length ?? widget.controller.visibleRooms.length}',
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
                        BloatMenuButton<({String? accountId, String action})>(
                          key: const ValueKey('new-conversation'),
                          tooltip: 'New conversation',
                          enabled: widget.onNewDirectMessage != null,
                          icon: const BloatSymbolIcon(
                            BloatSymbol.compose,
                            size: 17,
                          ),
                          onSelected: (value) {
                            if (value.accountId != null &&
                                widget.onNewConversation != null) {
                              widget.onNewConversation!(
                                value.accountId!,
                                value.action,
                              );
                              return;
                            }
                            switch (value.action) {
                              case 'dm':
                                widget.onNewDirectMessage?.call();
                              case 'create':
                                widget.onCreateRoom?.call();
                              case 'link':
                                widget.onOpenMessageLink?.call();
                              default:
                                widget.onJoinRoom?.call();
                            }
                          },
                          itemBuilder: (_) => [
                            if (widget.navigation?.multiple == true) ...[
                              BloatMenuItem(
                                value: (
                                  accountId: _newAccountId,
                                  action: 'account',
                                ),
                                enabled: false,
                                child: Text(
                                  'New conversation as ${widget.navigation!.account(_newAccountId)?.userId ?? 'unavailable account'}',
                                ),
                              ),
                              const BloatMenuDivider(),
                            ],
                            BloatMenuItem(
                              value: (accountId: _newAccountId, action: 'dm'),
                              child: Text('New direct message…'),
                            ),
                            if (widget.onCreateRoom != null)
                              BloatMenuItem(
                                value: (
                                  accountId: _newAccountId,
                                  action: 'create',
                                ),
                                child: const Text('Create encrypted room…'),
                              ),
                            BloatMenuItem(
                              value: (accountId: _newAccountId, action: 'join'),
                              child: const Text('Join a room…'),
                            ),
                            BloatMenuItem(
                              value: (accountId: _newAccountId, action: 'link'),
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
                          'Review verification requests (${offers.length})',
                        ),
                      ),
                    ),
            ),
            Expanded(
              child: widget.navigation?.multiple == true
                  ? _multiAccountList()
                  : ListenableBuilder(
                      listenable: Listenable.merge([
                        widget.controller.rooms,
                        widget.controller.selectedSpace,
                        widget.controller.selection,
                        widget.controller.invitations,
                        widget.controller.invitation,
                        widget.controller.roomActions,
                      ]),
                      builder: (context, _) {
                        final query = _search.text.trim().toLowerCase();
                        final rooms =
                            (widget.navigation?.visibleRooms.map(
                                      (entry) => entry.room,
                                    ) ??
                                    widget.controller.visibleRooms)
                                .where(
                                  (r) => r.name.toLowerCase().contains(query),
                                )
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
                                      widget.controller.selectInvitation(
                                        invite,
                                      ),
                                    ),
                                  ),
                                );
                              }
                            }
                            final offset = invites.isEmpty
                                ? 0
                                : invites.length + 1;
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
                    child: widget.navigation?.multiple == true
                        ? BloatMenuButton<({String accountId, String action})>(
                            key: const ValueKey('account-selector'),
                            tooltip: 'Choose account',
                            icon: Text(
                              user,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onSelected: (value) => widget.onAccountAction?.call(
                              value.accountId,
                              value.action,
                            ),
                            itemBuilder: (_) => [
                              for (final account
                                  in widget.navigation!.accounts) ...[
                                BloatMenuItem(
                                  value: (
                                    accountId: account.id,
                                    action: 'select',
                                  ),
                                  enabled: account.controller != null,
                                  child: Text(account.userId),
                                ),
                                if (account.controller == null &&
                                    account.error != null &&
                                    !account.restoring &&
                                    !account.removing) ...[
                                  BloatMenuItem(
                                    value: (
                                      accountId: account.id,
                                      action: 'retry',
                                    ),
                                    child: Text('Retry ${account.userId}'),
                                  ),
                                  BloatMenuItem(
                                    value: (
                                      accountId: account.id,
                                      action: 'remove',
                                    ),
                                    child: Text(
                                      'Remove saved sign-in for ${account.userId}',
                                    ),
                                  ),
                                ],
                              ],
                            ],
                          )
                        : GlassTooltip(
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
                  if (widget.onAddAccount != null)
                    BloatIconButton(
                      key: const ValueKey('add-account'),
                      tooltip: 'Add account',
                      onPressed: widget.onAddAccount,
                      icon: const Icon(CupertinoIcons.person_add, size: 16),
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
                  if (defaultTargetPlatform != TargetPlatform.macOS)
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
