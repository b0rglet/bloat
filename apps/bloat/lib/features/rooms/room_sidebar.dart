import '../../core/conversation_tools_backend.dart';
import 'conversation_tools_dialog.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../core/read_state.dart';
import '../../core/room_directory_backend.dart';
import 'room_avatar.dart';
import 'room_dialogs.dart';
import 'room_directory_dialog.dart';

import '../../app/native_widgets.dart';
import '../../app/chrome.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/symbols.dart';
import '../../core/chat_controller.dart';
import '../../core/account_navigation.dart';
import '../../core/models.dart';
import '../../core/maintenance_backend.dart';
import '../../core/room_features_backend.dart';
import '../../core/room_list_filter.dart';
import '../../platform/desktop_shortcuts.dart';
import 'room_discovery_dialog.dart';
import 'room_highlights_dialog.dart';
import '../account/verification_requests.dart';
import '../threads/unread_threads_dialog.dart';

class RoomSidebar extends StatefulWidget {
  const RoomSidebar({
    super.key,
    required this.controller,
    required this.onSwitchRoom,
    this.onRoomSelected,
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
  final void Function(ChatController owner, String roomId)? onRoomSelected;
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
  bool _localRecentFirst = false;
  bool get _recentFirst =>
      widget.navigation?.recentRoomsFirst ?? _localRecentFirst;
  bool _includedInSort(ChatRoom room) =>
      !_recentFirst || room.notificationMode != RoomNotificationMode.muted;
  void _setRecentFirst(bool recent) {
    final navigation = widget.navigation;
    if (navigation != null) {
      navigation.setRecentRoomsFirst(recent);
    } else {
      setState(() => _localRecentFirst = recent);
    }
  }

  Iterable<ChatRoom> get _scopedRooms =>
      widget.navigation?.visibleRooms.map((e) => e.room) ??
      widget.controller.visibleRooms;
  List<T> _orderRooms<T>(Iterable<T> rows, ChatRoom Function(T) room) =>
      _recentFirst
      ? (rows.toList()..sort((a, b) => compareRecentActivity(room(a), room(b))))
      : favouritesFirst(rows, isFavourite: (row) => room(row).favourite);
  RoomListFilter _filter = RoomListFilter.all;

  /// One button per signed-in account with pending verification requests,
  /// each opening that account's settings.
  Widget _verificationRequests() {
    Widget requests() => VerificationRequests(
      accounts: verificationAccounts(widget.navigation, widget.controller),
      builder: (context, prompts) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final prompt in prompts)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: BloatTextButton(
                key: ValueKey('verification-requests-${prompt.accountId}'),
                onPressed:
                    prompt.accountId.isNotEmpty &&
                        widget.onAccountAction != null
                    ? () =>
                          widget.onAccountAction!(prompt.accountId, 'settings')
                    : widget.onAccountSettings,
                child: Text(prompt.label),
              ),
            ),
        ],
      ),
    );
    final navigation = widget.navigation;
    return navigation == null
        ? requests()
        : ListenableBuilder(
            listenable: navigation,
            builder: (_, _) => requests(),
          );
  }

  final _favouritePending = <(ChatController, String)>{};

  void _toggleUnread() {
    if (_filter == RoomListFilter.unread) {
      setState(() => _filter = RoomListFilter.all);
    } else {
      _showUnread();
    }
  }

  void _showUnread() {
    final navigation = widget.navigation;
    if (navigation != null) {
      navigation.selectSpace(null);
    } else {
      widget.controller.selectSpace(null);
    }
    setState(() {
      _search.clear();
      _filter = RoomListFilter.unread;
    });
  }

  Widget _filterSummary(BuildContext context) {
    final rooms =
        widget.navigation?.allRooms.map((entry) => entry.room) ??
        widget.controller.rooms.value.where((room) => !room.isSpace);
    final unread = rooms
        .where(_includedInSort)
        .where(RoomListFilter.unread.includes)
        .length;
    final title = Text(_filter.label, style: BloatTheme.of(context).text.small);
    final threadCount = rooms.fold<int>(
      0,
      (count, room) => count + room.unreadThreadCount,
    );
    // The unread bubble toggles the Unread filter. While the filter is on it
    // stays visible, even at zero, so the way back is always one click.
    final filtering = _filter == RoomListFilter.unread;
    if (unread == 0 && threadCount == 0 && !filtering) return title;
    final conversations = unread == 1 ? 'conversation' : 'conversations';
    return Wrap(
      spacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        title,
        if (unread > 0 || filtering)
          GlassTooltip(
            message: filtering
                ? 'Show all conversations'
                : 'Show $unread unread $conversations across all spaces',
            child: Semantics(
              toggled: filtering,
              child: GlassButton(
                key: const ValueKey('show-unread-conversations'),
                semanticLabel: filtering
                    ? 'Showing $unread unread $conversations. Show all conversations'
                    : 'Show $unread unread $conversations across all spaces',
                size: GlassControlSize.small,
                style: filtering
                    ? GlassButtonStyle.filled
                    : GlassButtonStyle.tinted,
                shadow: false,
                padding: const EdgeInsets.symmetric(horizontal: 5),
                onPressed: _toggleUnread,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        '$unread unread',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                    if (filtering) ...[
                      const SizedBox(width: 3),
                      const BloatSymbolIcon(BloatSymbol.close, size: 9),
                    ],
                  ],
                ),
              ),
            ),
          ),
        if (threadCount > 0)
          GlassButton(
            key: const ValueKey('show-unread-threads'),
            semanticLabel:
                'Show $threadCount unread ${threadCount == 1 ? 'thread' : 'threads'} across all spaces',
            size: GlassControlSize.small,
            style: GlassButtonStyle.tinted,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            onPressed: () => _navigate(_showUnreadThreads()),
            child: Text(
              'Unread threads · $threadCount',
              style: const TextStyle(fontSize: 11),
            ),
          ),
      ],
    );
  }

  Future<void> _showUnreadThreads({
    AccountView? account,
    ChatRoom? room,
  }) async {
    final navigation = widget.navigation;
    final owner = widget.controller;
    final singleAccount =
        navigation?.active ??
        AccountView(
          id: owner.accountBackend.userId,
          userId: owner.accountBackend.userId,
          controller: owner,
        );
    final entry = room == null
        ? null
        : AccountRoomEntry(account ?? singleAccount, room);
    final hit = entry != null && entry.room.unreadThreads.length == 1
        ? (entry: entry, root: entry.room.unreadThreads.single.root)
        : await conversationToolDialog<UnreadThreadTarget>(
            context,
            owner,
            (_) => UnreadThreadsDialog(
              navigation: navigation,
              fallback: singleAccount,
              scope: entry?.ref,
            ),
          );
    if (hit == null || !mounted) return;
    if (navigation != null) {
      if (!identical(
        navigation.account(hit.entry.account.id)?.controller,
        hit.entry.account.controller,
      )) {
        return;
      }
      await navigation.openRoom(hit.entry.ref, threadRoot: hit.root);
    } else if (identical(widget.controller, owner)) {
      final current = owner.rooms.value
          .where((room) => room.id == hit.entry.room.id)
          .firstOrNull;
      if (current != null) await owner.openThread(current, hit.root);
    }
  }

  Future<void> _roomMenu(
    ChatController controller,
    String roomId,
    Offset position,
    AccountView? account,
  ) async {
    final administration = controller.accountBackend;
    if (_menuOpen) return;
    final room = controller.rooms.value
        .where((r) => r.id == roomId)
        .firstOrNull;
    if (room == null) return;
    final action = controller.roomActions.value[roomId];
    final muted = room.notificationMode == RoomNotificationMode.muted;
    final unread =
        room.unreadCount > 0 || room.mentionCount > 0 || room.markedUnread;
    bool targetAvailable() =>
        mounted &&
        (account == null
            ? identical(widget.controller, controller)
            : identical(
                widget.navigation?.account(account.id)?.controller,
                controller,
              )) &&
        controller.rooms.value.any((r) => r.id == roomId);
    _menuOpen = true;
    final reveal = widget.controller.obscureConversation();
    try {
      String? desired;
      try {
        desired = await showBloatMenu<String>(
          context: context,
          position: position,
          items: [
            if (administration is ReadStateBackend)
              BloatMenuItem(
                value: 'read',
                child: Text(unread ? 'Mark as read' : 'Mark as unread'),
              ),
            if (administration is RoomHighlightsBackend)
              const BloatMenuItem(
                value: 'highlights',
                child: Text('Mentions and highlights'),
              ),
            if (controller.canConfigureRoomNotifications)
              BloatMenuItem(
                value: 'mute',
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
            if (administration is RoomAdministrationBackend)
              BloatMenuItem(
                value: 'favourite',
                enabled: !_favouritePending.contains((controller, roomId)),
                child: Text(
                  _favouritePending.contains((controller, roomId))
                      ? 'Updating favourites…'
                      : room.favourite
                      ? 'Remove from favourites'
                      : 'Add to favourites',
                ),
              ),
            if (administration is ConversationToolsBackend)
              const BloatMenuItem(
                value: 'notifications',
                child: Text('Notification settings…'),
              ),
            const BloatMenuDivider(),
            if (administration is RoomDirectoryBackend)
              const BloatMenuItem(
                value: 'invite',
                child: Text('Invite people…'),
              ),
            const BloatMenuItem(value: 'share', child: Text('Copy room link')),
            const BloatMenuItem(value: 'details', child: Text('Room details…')),
            if (controller.canManageRooms) ...[
              const BloatMenuDivider(),
              BloatMenuItem(
                value: 'leave',
                child: Text(
                  'Leave room…',
                  style: TextStyle(color: BloatTheme.of(context).colors.error),
                ),
              ),
            ],
          ],
        );
      } finally {
        _menuOpen = false;
        reveal();
      }
      if (!mounted || !targetAvailable() || desired == null) return;
      final current = controller.rooms.value.firstWhere((r) => r.id == roomId);
      switch (desired) {
        case 'read':
          if (unread) {
            await controller.markRead(current);
          } else {
            await controller.markUnread(current);
          }
        case 'notifications':
          await showConversationTool(
            context,
            controller,
            current,
            RoomTool.notifications,
          );
        case 'invite':
          await conversationToolDialog<void>(
            context,
            widget.controller,
            (_) => RoomDirectoryDialog(
              room: current,
              backend: administration as RoomDirectoryBackend,
              controller: controller,
              inviteOnly: true,
            ),
          );
        case 'share':
          final user = administration.userId;
          final separator = user.indexOf(':');
          final via = separator >= 0 && separator + 1 < user.length
              ? '?via=${Uri.encodeComponent(user.substring(separator + 1))}'
              : '';
          await Clipboard.setData(
            ClipboardData(
              text: 'https://matrix.to/#/${Uri.encodeComponent(roomId)}$via',
            ),
          );
          if (mounted) showBloatNotice(context, 'Room link copied.');
        case 'details':
          if (identical(widget.controller, controller)) {
            await showRoomDetails(context, controller, current);
          } else {
            await conversationToolDialog<void>(
              context,
              widget.controller,
              (_) => RoomDetailsDialog(controller: controller, room: current),
            );
          }
        case 'leave':
          final leave = await confirmLeaveRoom(
            context,
            widget.controller,
            current,
          );
          if (leave == true && targetAvailable()) {
            await controller.leaveRoom(current);
          }
        case 'highlights':
          await _showHighlights(controller, room, account);
        case 'mute':
          await controller.setRoomMuted(roomId, !muted);
        case 'favourite':
          setState(() => _favouritePending.add((controller, roomId)));
          try {
            await (administration as RoomAdministrationBackend)
                .setRoomFavourite(roomId, !room.favourite);
          } finally {
            if (mounted) {
              setState(() => _favouritePending.remove((controller, roomId)));
            }
          }
      }
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not update this conversation. Try again.',
        );
      }
    }
  }

  Future<void> _showHighlights(
    ChatController owner,
    ChatRoom room,
    AccountView? account,
  ) async {
    final source = owner.accountBackend;
    if (source is! RoomHighlightsBackend) return;
    final navigation = widget.navigation;
    final hit = await conversationToolDialog<RoomHighlight>(
      context,
      widget.controller,
      (_) => RoomHighlightsDialog(
        room: room,
        backend: source as RoomHighlightsBackend,
      ),
    );
    if (!mounted || hit == null) return;
    if (account != null && navigation != null) {
      if (!identical(navigation.account(account.id)?.controller, owner)) return;
      await navigation.openRoom(
        (accountId: account.id, roomId: room.id),
        eventId: hit.eventId,
        threadRoot: hit.threadRoot,
        searchResult: true,
      );
    } else if (identical(widget.controller, owner)) {
      final current = owner.rooms.value
          .where((r) => r.id == room.id)
          .firstOrNull;
      if (current != null) {
        await owner.navigateToCachedEvent(
          current,
          hit.eventId,
          threadRoot: hit.threadRoot,
          searchResult: true,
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
  List<({Widget child, double width})> _readBadges(
    ChatRoom room,
    BloatColors colors,
    VoidCallback? openHighlights,
  ) {
    if (room.unreadCount == 0 && room.mentionCount == 0 && !room.markedUnread) {
      return const [];
    }
    ({Widget child, double width}) badge(
      String label,
      String hint,
      bool highlight,
    ) {
      final style = DefaultTextStyle.of(context).style.copyWith(
        fontSize: 10,
        fontWeight: FontWeight.w500,
        fontFeatures: const [FontFeature.tabularFigures()],
        color: highlight ? colors.accentText : colors.text,
      );
      final painter = TextPainter(
        text: TextSpan(text: label, style: style),
        textScaler: MediaQuery.textScalerOf(context),
        textDirection: Directionality.of(context),
        locale: Localizations.maybeLocaleOf(context),
      )..layout();
      final width = painter.width + 10;
      painter.dispose();
      final chip = Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: highlight ? colors.accent : colors.text.withValues(alpha: .08),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(label, style: style),
      );
      final actionable = highlight && openHighlights != null;
      return (
        width: actionable
            ? width.clamp(
                GlassControlSize.small.minimumDimension(context),
                double.infinity,
              )
            : width,
        child: GlassTooltip(
          message: hint,
          excludeFromSemantics: actionable,
          child: actionable
              ? GlassButton(
                  size: GlassControlSize.small,
                  style: GlassButtonStyle.plain,
                  padding: EdgeInsets.zero,
                  semanticLabel: hint,
                  onPressed: openHighlights,
                  child: chip,
                )
              : chip,
        ),
      );
    }

    return [
      if (room.markedUnread)
        (
          width: 13,
          child: GlassTooltip(
            message: 'Unread reminder',
            child: Icon(
              CupertinoIcons.bookmark,
              key: ValueKey('unread-reminder-${room.id}'),
              size: 13,
              color: colors.accent,
            ),
          ),
        ),
      if (room.unreadCount > 0)
        badge(
          room.unreadCount > 999 ? '999+' : '${room.unreadCount}',
          '${room.unreadCount} unread ${room.unreadCount == 1 ? 'message' : 'messages'}',
          false,
        ),
      if (room.mentionCount > 0)
        badge(
          room.mentionCount > 99 ? '@99+' : '@${room.mentionCount}',
          '${room.mentionCount} unread ${room.mentionCount == 1 ? 'highlight' : 'highlights'}'
          '${openHighlights == null ? '' : ' · Show mentions and highlights'}',
          true,
        ),
    ];
  }

  Widget _room(ChatRoom room, {AccountView? account, bool? isSelected}) =>
      ValueListenableBuilder(
        valueListenable: (account?.controller ?? widget.controller).sendIssues,
        builder: (context, issues, _) => _roomWithQueue(
          room,
          blocked: issues[room.id]?.failed == true,
          account: account,
          isSelected: isSelected,
        ),
      );

  Widget _roomWithQueue(
    ChatRoom room, {
    required bool blocked,
    AccountView? account,
    bool? isSelected,
  }) {
    final owner = account?.controller ?? widget.controller;
    final navigation = widget.navigation;
    final qualified = account != null && navigation?.multiple == true;
    final ref = account == null
        ? null
        : (accountId: account.id, roomId: room.id);
    final showAccount = qualified && navigation?.grouped == false;
    final selected =
        isSelected ??
        owner.selection.value?.id == room.id &&
            (!qualified || navigation?.activeAccountId == account.id);
    final colors = BloatTheme.of(context).colors;
    final indicators = <({Widget child, double width})>[
      if (blocked)
        (
          width: 15,
          child: GlassTooltip(
            message: 'Sending blocked. Review failed sends in Room details.',
            child: Icon(
              CupertinoIcons.exclamationmark_triangle_fill,
              key: ValueKey('send-blocked-${room.id}'),
              size: 15,
              color: colors.error,
              semanticLabel: 'Sending blocked',
            ),
          ),
        ),
      if (owner.roomActions.value[room.id]?.busy == true ||
          _favouritePending.contains((owner, room.id)))
        (
          width: 10,
          child: CupertinoActivityIndicator(
            key: qualified
                ? ValueKey(('busy', ref!))
                : ValueKey('room-busy-${room.id}'),
            radius: 5,
          ),
        ),
      if (room.favourite)
        (
          width: 12,
          child: GlassTooltip(
            message: 'Favourite',
            child: Icon(
              CupertinoIcons.star_fill,
              size: 12,
              color: colors.accent,
            ),
          ),
        ),
      if (room.notificationMode == RoomNotificationMode.muted)
        (
          width: 13,
          child: GlassTooltip(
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
        ),
      if (room.unreadThreads.isNotEmpty)
        (
          width: GlassControlSize.small.minimumDimension(context),
          child: BloatIconButton(
            icon: Icon(
              CupertinoIcons.chat_bubble_2_fill,
              size: 13,
              color: colors.accent,
            ),
            tooltip: room.unreadThreads.length == 1
                ? 'Open unread thread in ${room.name}'
                : 'Show unread threads in ${room.name}',
            onPressed: () =>
                _navigate(_showUnreadThreads(account: account, room: room)),
          ),
        ),
      ..._readBadges(
        room,
        colors,
        owner.accountBackend is RoomHighlightsBackend
            ? () => _navigate(_showHighlights(owner, room, account))
            : null,
      ),
    ];
    final indicatorWidth =
        indicators.fold<double>(
          0,
          (width, indicator) => width + indicator.width,
        ) +
        (indicators.isEmpty ? 0 : (indicators.length - 1) * 6);
    return Padding(
      padding: const EdgeInsets.only(bottom: 1),
      child: Semantics(
        selected: selected,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: showAccount ? 47 : 33),
          child: BloatContextMenuRegion(
            onOpen: (position) =>
                unawaited(_roomMenu(owner, room.id, position, account)),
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
              onPressed: () {
                _navigate(
                  account == null || navigation == null
                      ? owner.selectRoom(room)
                      : navigation.openRoom((
                          accountId: account.id,
                          roomId: room.id,
                        )),
                );
                widget.onRoomSelected?.call(owner, room.id);
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // Keep most of the row available for its title. Crowded status
                  // indicators move below it and wrap at the user's text size.
                  final stacked =
                      indicators.isNotEmpty &&
                      indicatorWidth + 6 > (constraints.maxWidth - 49) * .45;
                  final symbolColor =
                      selected &&
                          (!BloatChromeScope.isMacOSOf(context) ||
                              BloatChromeScope.activeOf(context))
                      ? colors.accent
                      : colors.secondaryText;
                  final symbol = BloatSymbolIcon(
                    room.encrypted ? BloatSymbol.lock : BloatSymbol.channel,
                    size: 16,
                    color: symbolColor,
                  );
                  return Row(
                    children: [
                      if (room.avatar == null)
                        SizedBox.square(
                          dimension: 20,
                          child: Center(child: symbol),
                        )
                      else
                        SizedBox.square(
                          key: ValueKey('room-avatar-${room.id}'),
                          dimension: 20,
                          child: roomAvatar(
                            owner,
                            room,
                            size: 20,
                            fallback: Center(child: symbol),
                            badge: room.encrypted
                                ? Positioned(
                                    right: -4,
                                    bottom: -4,
                                    child: Container(
                                      padding: const EdgeInsets.all(1.5),
                                      decoration: BoxDecoration(
                                        color: colors.surface,
                                        shape: BoxShape.circle,
                                      ),
                                      child: BloatSymbolIcon(
                                        BloatSymbol.lock,
                                        size: 8,
                                        color: symbolColor,
                                      ),
                                    ),
                                  )
                                : null,
                          ),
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
                                        RoomListFilter.unread.includes(room)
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
                            if (stacked) ...[
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  for (final indicator in indicators)
                                    indicator.child,
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (!stacked)
                        for (final indicator in indicators) ...[
                          const SizedBox(width: 6),
                          indicator.child,
                        ],
                      Builder(
                        builder: (buttonContext) => GlassTooltip(
                          message: 'Conversation options',
                          child: GlassButton(
                            size: GlassControlSize.small,
                            padding: const EdgeInsets.symmetric(horizontal: 3),
                            style: GlassButtonStyle.plain,
                            semanticLabel: 'Options for ${room.name}',
                            onPressed: () => _roomMenu(
                              owner,
                              room.id,
                              BloatContextMenuRegion.anchor(buttonContext),
                              account,
                            ),
                            child: Icon(
                              CupertinoIcons.ellipsis,
                              size: 16,
                              color: selected
                                  ? colors.text
                                  : colors.secondaryText,
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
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
              _includedInSort(entry.room) &&
              _filter.includes(entry.room) &&
              (entry.room.name.toLowerCase().contains(query) ||
                  entry.account.userId.toLowerCase().contains(query)),
        )
        .toList();
    final invitations = navigation.invitations
        .where(
          (entry) =>
              _filter.includesInvitations &&
              (entry.invitation.name.toLowerCase().contains(query) ||
                  entry.invitation.inviterId.toLowerCase().contains(query) ||
                  entry.account.userId.toLowerCase().contains(query)),
        )
        .toList();
    if (rooms.isEmpty &&
        invitations.isEmpty &&
        navigation.accounts.every((account) => account.controller != null)) {
      return _emptyConversations(query);
    }
    final rows = <Object>[];
    if (navigation.grouped) {
      for (final account in navigation.accounts) {
        if (navigation.selectedSpace != null &&
            navigation.selectedSpace!.accountId != account.id) {
          continue;
        }
        final ownRooms = _orderRooms(
          rooms.where((entry) => entry.account.id == account.id),
          (entry) => entry.room,
        );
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
        final byRoom = _recentFirst
            ? compareRecentActivity(a.room, b.room)
            : compareRoomFavourites(a.room, b.room);
        if (byRoom != 0) return byRoom;
        final byAccount = a.account.userId.compareTo(b.account.userId);
        return byAccount != 0
            ? byAccount
            : a.account.id.compareTo(b.account.id);
      });
      rows.addAll(rooms);
    }
    if (rows.isEmpty) {
      return _emptyConversations(query);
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

  Widget _emptyConversations(String query) {
    final filtered = _filter != RoomListFilter.all;
    final hiddenByMute =
        _recentFirst &&
        query.isEmpty &&
        _scopedRooms.any((r) => !_includedInSort(r) && _filter.includes(r));
    final message = query.isNotEmpty
        ? 'No conversations found.'
        : hiddenByMute
        ? 'Muted conversations are hidden from Recent activity.'
        : switch (_filter) {
            RoomListFilter.unread => 'No unread conversations.',
            RoomListFilter.mentions => 'No conversations with mentions.',
            RoomListFilter.favourites => 'No favourites here yet. Right-click a conversation to add it to your favourites.',
            RoomListFilter.all when _spaceTitle != null => 'No joined conversations in this Space. Browse its rooms to find one to join.',
            RoomListFilter.all =>
              'Start a conversation, join a room, or accept an invitation.',
          };
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            message,
            style: TextStyle(
              fontSize: 12,
              height: 1.5,
              color: BloatTheme.of(context).colors.secondaryText,
            ),
          ),
          if (hiddenByMute) ...[
            const SizedBox(height: 8),
            BloatTextButton(
              onPressed: () => _setRecentFirst(false),
              child: const Text('Switch to Favourites first'),
            ),
          ],
          if (filtered || query.isNotEmpty) ...[
            const SizedBox(height: 8),
            BloatTextButton(
              key: const ValueKey('clear-conversation-filter'),
              onPressed: () => setState(() {
                _search.clear();
                _filter = RoomListFilter.all;
              }),
              child: Text(
                query.isNotEmpty
                    ? filtered
                          ? 'Clear search and filter'
                          : 'Clear search'
                    : 'Show all conversations',
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.navigation ?? widget.controller.selectedSpace,
    builder: (context, _) => _build(context),
  );

  String? get _spaceTitle {
    final navigation = widget.navigation;
    if (navigation == null) {
      return widget.controller.rooms.value
          .where(
            (room) =>
                room.isSpace &&
                room.id == widget.controller.selectedSpace.value,
          )
          .firstOrNull
          ?.name;
    }
    final space = navigation.selectedSpace;
    if (space == null) return null;
    final account = navigation.account(space.accountId);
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
                              '${_scopedRooms.where(_includedInSort).length}',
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
                                'Open Matrix link… (${desktopShortcutLabel('L')})',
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
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: ListenableBuilder(
                      listenable: widget.navigation ?? widget.controller.rooms,
                      builder: (context, _) => _filterSummary(context),
                    ),
                  ),
                  if (_spaceTitle != null &&
                      (widget.navigation
                                  ?.account(
                                    widget.navigation?.selectedSpace?.accountId,
                                  )
                                  ?.controller
                                  ?.accountBackend ??
                              widget.controller.accountBackend)
                          is ConversationToolsBackend)
                    BloatIconButton(
                      tooltip: 'Manage Space rooms',
                      icon: const Icon(CupertinoIcons.folder_badge_plus),
                      onPressed: () {
                        final selected = widget.navigation?.selectedSpace;
                        final owner = selected == null
                            ? widget.controller
                            : widget.navigation
                                  ?.account(selected.accountId)
                                  ?.controller;
                        final space = owner?.rooms.value
                            .where(
                              (r) =>
                                  r.id ==
                                  (selected?.spaceId ??
                                      owner.selectedSpace.value),
                            )
                            .firstOrNull;
                        if (owner != null && space != null) {
                          showConversationTool(
                            context,
                            owner,
                            space,
                            RoomTool.children,
                          );
                        }
                      },
                    ),
                  if (_spaceTitle != null &&
                      (widget.navigation
                                  ?.account(
                                    widget.navigation?.selectedSpace?.accountId,
                                  )
                                  ?.controller
                                  ?.accountBackend ??
                              widget.controller.accountBackend)
                          is RoomDiscoveryBackend)
                    BloatIconButton(
                      tooltip: 'Browse Space rooms',
                      onPressed: () async {
                        final selected = widget.navigation?.selectedSpace;
                        final controller = selected == null
                            ? widget.controller
                            : widget.navigation!
                                  .account(selected.accountId)
                                  ?.controller;
                        final space =
                            selected?.spaceId ??
                            controller?.selectedSpace.value;
                        if (controller == null || space == null) return;
                        final opened = await showRoomDiscovery(
                          context,
                          controller: controller,
                          spaceId: space,
                          spaceName: _spaceTitle,
                        );
                        if (mounted && opened == true && selected != null) {
                          widget.navigation?.selectAccount(
                            selected.accountId,
                            revealSelection: true,
                          );
                        }
                      },
                      icon: const Icon(
                        CupertinoIcons.square_grid_2x2,
                        size: 16,
                      ),
                    ),
                  BloatMenuButton<bool>(
                    key: const ValueKey('conversation-sort'),
                    tooltip: 'Sort conversations',
                    icon: const Icon(
                      CupertinoIcons.arrow_up_arrow_down,
                      size: 16,
                    ),
                    onSelected: _setRecentFirst,
                    itemBuilder: (_) => [
                      for (final recent in [true, false])
                        BloatMenuItem(
                          value: recent,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 22,
                                child: _recentFirst == recent
                                    ? const Icon(
                                        CupertinoIcons.check_mark,
                                        size: 14,
                                      )
                                    : null,
                              ),
                              Text(
                                recent ? 'Recent activity' : 'Favourites first',
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  BloatMenuButton<RoomListFilter>(
                    key: const ValueKey('conversation-filter'),
                    tooltip: 'Filter conversations',
                    icon: const Icon(
                      CupertinoIcons.line_horizontal_3_decrease,
                      size: 16,
                    ),
                    onSelected: (value) => setState(() => _filter = value),
                    itemBuilder: (_) => [
                      for (final filter in RoomListFilter.values)
                        BloatMenuItem(
                          value: filter,
                          searchLabel: filter.label,
                          child: Semantics(
                            selected: filter == _filter,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 18,
                                  child: filter == _filter
                                      ? const Icon(
                                          CupertinoIcons.check_mark,
                                          size: 14,
                                        )
                                      : null,
                                ),
                                const SizedBox(width: 6),
                                Text(filter.label),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            _verificationRequests(),
            Expanded(
              child: widget.navigation?.multiple == true
                  ? _multiAccountList()
                  : ListenableBuilder(
                      listenable: Listenable.merge([
                        widget.controller.rooms,
                        widget.controller.selectedSpace,
                        // Rows follow the selection themselves, so choosing
                        // a room rebuilds two rows rather than the list.
                        widget.controller.invitations,
                        widget.controller.invitation,
                        widget.controller.roomActions,
                      ]),
                      builder: (context, _) {
                        final query = _search.text.trim().toLowerCase();
                        final rooms = _orderRooms(
                          _scopedRooms.where(
                            (r) =>
                                _includedInSort(r) &&
                                _filter.includes(r) &&
                                r.name.toLowerCase().contains(query),
                          ),
                          (room) => room,
                        );
                        final invites = widget.controller.invitations.value
                            .where(
                              (i) =>
                                  _filter.includesInvitations &&
                                  (i.name.toLowerCase().contains(query) ||
                                      i.inviterId.toLowerCase().contains(
                                        query,
                                      )),
                            )
                            .toList();
                        if (rooms.isEmpty && invites.isEmpty) {
                          return _emptyConversations(query);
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
                            final room = rooms[index - offset - 1];
                            final selection = widget.controller.selection;
                            return _SelectedRoom(
                              selection: selection,
                              selected: () => selection.value?.id == room.id,
                              builder: (selected) =>
                                  _room(room, isSelected: selected),
                            );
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
                        ConnectionStatus.reconnecting => 'Reconnecting…',
                        ConnectionStatus.expired => 'Sync paused',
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
                      if (status == ConnectionStatus.expired)
                        BloatIconButton(
                          tooltip: 'Retry connection',
                          onPressed: widget.controller.retryRoomSync,
                          icon: const Icon(
                            CupertinoIcons.arrow_clockwise,
                            size: 15,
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
                  if (widget.controller.accountBackend
                      case final SearchIndexStatusBackend source)
                    ValueListenableBuilder<ConnectionStatus>(
                      valueListenable: widget.controller.connection,
                      builder: (context, status, indicator) =>
                          status == ConnectionStatus.expired ||
                              status == ConnectionStatus.stopped
                          ? const SizedBox.shrink()
                          : indicator!,
                      child: _SearchIndexIndicator(
                        key: ObjectKey(source),
                        source: source,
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

class _SearchIndexIndicator extends StatefulWidget {
  const _SearchIndexIndicator({super.key, required this.source});
  final SearchIndexStatusBackend source;

  @override
  State<_SearchIndexIndicator> createState() => _SearchIndexIndicatorState();
}

class _SearchIndexIndicatorState extends State<_SearchIndexIndicator> {
  late final _updates = widget.source.watchSearchIndex();

  @override
  Widget build(BuildContext context) => StreamBuilder<SearchIndexStatus>(
    stream: _updates,
    builder: (context, snapshot) {
      final status = snapshot.data;
      if (!snapshot.hasError &&
          (snapshot.connectionState == ConnectionState.done ||
              status == null ||
              status == SearchIndexStatus.ready)) {
        return const SizedBox.shrink();
      }
      final busy = status == SearchIndexStatus.indexing && !snapshot.hasError;
      final message = snapshot.hasError
          ? 'Search indexing status is unavailable.'
          : busy
          ? 'Indexing cached messages. Searches may take longer while Bloat catches up.'
          : 'Search indexing paused. Bloat will retry automatically.';
      return GlassTooltip(
        message: message,
        excludeFromSemantics: true,
        child: Semantics(
          label: message,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: busy
                ? const CupertinoActivityIndicator(radius: 7)
                : Icon(
                    CupertinoIcons.exclamationmark_circle,
                    size: 15,
                    color: BloatTheme.of(context).colors.secondaryText,
                  ),
          ),
        ),
      );
    },
  );
}

/// A room row that rebuilds when the room becomes or stops being the
/// selected one, not whenever another room is selected.
class _SelectedRoom extends StatefulWidget {
  const _SelectedRoom({
    required this.selection,
    required this.selected,
    required this.builder,
  });
  final Listenable selection;
  final bool Function() selected;
  final Widget Function(bool selected) builder;

  @override
  State<_SelectedRoom> createState() => _SelectedRoomState();
}

class _SelectedRoomState extends State<_SelectedRoom> {
  late bool _selected = widget.selected();

  void _changed() {
    final selected = widget.selected();
    if (selected != _selected) setState(() => _selected = selected);
  }

  @override
  void initState() {
    super.initState();
    widget.selection.addListener(_changed);
  }

  @override
  void didUpdateWidget(_SelectedRoom oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selection != widget.selection) {
      oldWidget.selection.removeListener(_changed);
      widget.selection.addListener(_changed);
    }
    _selected = widget.selected();
  }

  @override
  void dispose() {
    widget.selection.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_selected);
}
