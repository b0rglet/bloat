import '../core/account_backend.dart';
import '../core/mobile_push.dart';
import '../core/account_navigation.dart';
import '../core/chat_controller.dart';
import '../core/models.dart';
import '../core/read_state.dart';
import '../core/room_directory_backend.dart';
import '../core/room_list_filter.dart';
import '../features/account/account_panel.dart';
import '../features/account/device_verification_notice.dart';
import '../features/rooms/room_dialogs.dart';
import '../features/threads/conversation_panes.dart';
import '../features/timeline/timeline_layout.dart';
import 'chrome.dart';
import 'mobile_layout.dart';
import 'native_widgets.dart';

class MobileShell extends StatefulWidget {
  const MobileShell({
    super.key,
    required this.controller,
    required this.navigation,
    required this.onAddAccount,
    required this.onLogout,
    this.push,
    this.reveal = 0,
  });
  final MobilePushAccount? push;
  final int reveal;
  final ChatController controller;
  final AccountNavigation navigation;
  final VoidCallback onAddAccount;
  final Future<void> Function() onLogout;

  @override
  State<MobileShell> createState() => _MobileShellState();
}

class _MobileShellState extends State<MobileShell> {
  final _timeline = TimelineLayout()..resizeUsernameColumn(84);
  final _filter = TextEditingController();
  final _phoneNavigation = GlobalKey<NavigatorState>();
  bool _opened = false, _account = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _opened = widget.reveal > 0;
  }

  @override
  void didUpdateWidget(MobileShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reveal > 0 && oldWidget.reveal != widget.reveal) {
      _opened = true;
      _account = false;
    }
  }

  Future<void> _open(Future<void> Function() select) async {
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final opening = select();
      setState(() {
        _opened = true;
        _account = false;
      });
      await opening;
    } on ChatFailure catch (error) {
      if (mounted) showBloatNotice(context, error.message);
    }
  }

  Future<void> _signOut() async {
    final account = widget.controller;
    final confirm = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Sign out?'),
        content: Text(account.backend.userId),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted || widget.controller != account) return;
    try {
      await widget.onLogout();
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure ? error.message : 'Could not sign out.',
        );
      }
    }
  }

  Future<void> _accountSettings() {
    final controller = widget.controller;
    return Navigator.of(context, rootNavigator: true).push<void>(
      CupertinoPageRoute<void>(
        settings: const RouteSettings(name: 'mobile-account-settings'),
        builder: (_) => _MobileAccountSettings(controller: controller),
      ),
    );
  }

  Future<void> _newConversation() async {
    final controller = widget.controller;
    final accountId = widget.navigation.activeAccountId;
    if (accountId == null) return;
    final choice = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(controller.backend.userId),
        actions: [
          for (final action in [
            if (controller.canManageRooms) ...['Direct message', 'Join a room'],
            if (controller.backend is RoomDirectoryBackend) 'Create a room',
          ])
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, action),
              child: Text(action),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ),
    );
    if (choice == null || !mounted || widget.controller != controller) return;
    void opened() {
      if (!mounted || widget.controller != controller) return;
      widget.navigation.selectAccount(accountId, revealSelection: true);
      setState(() {
        _query = '';
        _filter.clear();
        _opened = true;
        _account = false;
      });
    }

    if (choice == 'Create a room') {
      await showCreateRoom(
        context,
        controller,
        allowSpace: false,
        onOpened: opened,
      );
    } else {
      await showRoomEntry(
        context,
        controller,
        joining: choice == 'Join a room',
        onOpened: opened,
      );
    }
  }

  @override
  void dispose() {
    _filter.dispose();
    _timeline.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MobileViewport(
    navigation: true,
    detailOpen: _opened && !_account,
    builder: (context, layout) {
      final split = layout.detail != null;
      final showChat = split || _opened && !_account;
      void back() {
        FocusManager.instance.primaryFocus?.unfocus();
        setState(() => _opened = false);
      }

      final master = _account ? _accounts() : _rooms();
      Widget conversation() => _MobileConversation(
        key: ObjectKey(widget.controller),
        controller: widget.controller,
        timeline: _timeline,
        onAccountSettings: _accountSettings,
        onBack: split ? null : back,
      );
      return Stack(
        children: [
          if (!split)
            Positioned.fromRect(
              rect: layout.primary,
              child: NavigatorPopHandler<Object?>(
                enabled: showChat,
                onPopWithResult: (_) =>
                    _phoneNavigation.currentState?.maybePop(),
                child: Navigator(
                  key: _phoneNavigation,
                  pages: [
                    CupertinoPage<void>(
                      key: const ValueKey('mobile-master'),
                      child: master,
                    ),
                    if (showChat)
                      CupertinoPage<void>(
                        key: const ValueKey('mobile-detail'),
                        child: conversation(),
                      ),
                  ],
                  onDidRemovePage: (page) {
                    if (page.key == const ValueKey('mobile-detail') &&
                        _opened &&
                        mounted) {
                      back();
                    }
                  },
                ),
              ),
            )
          else ...[
            Positioned.fromRect(
              key: const ValueKey('mobile-master'),
              rect: layout.primary,
              child: master,
            ),
            Positioned.fromRect(
              key: const ValueKey('mobile-detail'),
              rect: layout.detail!,
              child: Listener(
                onPointerDown: (_) {
                  if (!_opened || _account) {
                    setState(() {
                      _opened = true;
                      _account = false;
                    });
                  }
                },
                child: conversation(),
              ),
            ),
          ],
          if (layout.bar case final rect?)
            Positioned.fromRect(
              rect: rect,
              child: BloatChromeSurface(
                role: BloatChromeRole.toolbar,
                child: Flex(
                  direction: layout.barAxis,
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _tab('Chats', CupertinoIcons.chat_bubble_2, false),
                    _tab('Account', CupertinoIcons.person_crop_circle, true),
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );

  Widget _tab(String label, IconData icon, bool account) {
    final colors = BloatTheme.of(context).colors;
    final color = _account == account ? colors.accent : colors.secondaryText;
    return Semantics(
      selected: _account == account,
      child: CupertinoButton(
        onPressed: () => setState(() {
          _account = account;
          _opened = false;
        }),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 22),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: color, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Widget _accounts() => ListenableBuilder(
    listenable: widget.navigation,
    builder: (context, _) => ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text('Accounts', style: BloatTheme.of(context).text.largeHeading),
        const SizedBox(height: 16),
        for (final account in widget.navigation.accounts)
          CupertinoListTile(
            title: Text(account.userId),
            trailing: account.id == widget.navigation.activeAccountId
                ? const Icon(CupertinoIcons.check_mark)
                : null,
            subtitle: account.error == null ? null : Text(account.error!),
            onTap: account.controller == null
                ? null
                : () => widget.navigation.selectAccount(account.id),
          ),
        if (widget.push case final push?)
          ListenableBuilder(
            listenable: push,
            builder: (context, _) => CupertinoListTile(
              title: const Text('Background notifications'),
              subtitle: Text(push.status),
              trailing: CupertinoSwitch(
                value: push.enabled && push.service.configured,
                onChanged: push.service.configured
                    ? (v) => push.refresh(request: v, enable: v)
                    : null,
              ),
              onTap: push.denied
                  ? push.service.settings
                  : push.service.configured
                  ? () => push.refresh(request: true)
                  : null,
            ),
          ),
        if (widget.controller.backend is AccountBackend)
          CupertinoListTile(
            title: const Text('Account settings'),
            subtitle: const Text('Profile, verification and recovery'),
            onTap: _accountSettings,
          ),
        CupertinoListTile(
          title: const Text('Add account'),
          leading: const Icon(CupertinoIcons.person_add),
          onTap: widget.onAddAccount,
        ),
        CupertinoListTile(title: const Text('Sign out'), onTap: _signOut),
      ],
    ),
  );

  Widget _rooms() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                'Chats',
                style: BloatTheme.of(context).text.largeHeading,
              ),
            ),
            if (widget.controller.canManageRooms ||
                widget.controller.backend is RoomDirectoryBackend)
              CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: _newConversation,
                child: const Icon(
                  CupertinoIcons.square_pencil,
                  semanticLabel: 'New conversation',
                ),
              ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: CupertinoSearchTextField(
          controller: _filter,
          placeholder: 'Filter rooms',
          onChanged: (value) =>
              setState(() => _query = value.trim().toLowerCase()),
        ),
      ),
      Expanded(
        child: ListenableBuilder(
          listenable: widget.navigation,
          builder: (context, _) {
            final nav = widget.navigation;
            final matches = nav.allRooms.where(
              (entry) => entry.room.name.toLowerCase().contains(_query),
            );
            final rooms = nav.recentRoomsFirst
                ? (matches
                      .where(
                        (e) =>
                            e.room.notificationMode !=
                            RoomNotificationMode.muted,
                      )
                      .toList()
                    ..sort((a, b) => compareRecentActivity(a.room, b.room)))
                : favouritesFirst(
                    matches,
                    isFavourite: (entry) => entry.room.favourite,
                  );
            final invites = nav.invitations
                .where((e) => e.invitation.name.toLowerCase().contains(_query))
                .toList();
            if (rooms.isEmpty && invites.isEmpty) {
              return Center(
                child: Text(
                  _query.isNotEmpty
                      ? 'No matching rooms'
                      : widget.controller.connection.value ==
                            ConnectionStatus.connecting
                      ? 'Loading rooms…'
                      : 'No rooms',
                ),
              );
            }
            return ListView.builder(
              itemCount: invites.length + rooms.length,
              itemBuilder: (context, index) {
                if (index < invites.length) {
                  final invite = invites[index];
                  return CupertinoListTile(
                    title: Text(invite.invitation.name),
                    subtitle: const Text('Invitation'),
                    onTap: () => _open(() => nav.openInvitation(invite.ref)),
                  );
                }
                final entry = rooms[index - invites.length], room = entry.room;
                final unread = RoomListFilter.unread.includes(room);
                return CupertinoListTile(
                  key: ValueKey(entry.ref),
                  title: Text(
                    room.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: unread ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                  additionalInfo: unread
                      ? Text(
                          room.unreadCount > 0
                              ? '${room.unreadCount}'
                              : 'Unread',
                        )
                      : null,
                  subtitle: nav.multiple
                      ? Text(entry.account.userId)
                      : room.topic.isEmpty
                      ? null
                      : Text(
                          room.topic,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                  onTap: () => _open(() => nav.openRoom(entry.ref)),
                );
              },
            );
          },
        ),
      ),
    ],
  );
}

class _MobileAccountSettings extends StatefulWidget {
  const _MobileAccountSettings({required this.controller});
  final ChatController controller;
  @override
  State<_MobileAccountSettings> createState() => _MobileAccountSettingsState();
}

class _MobileAccountSettingsState extends State<_MobileAccountSettings> {
  bool _busy = false;
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: MobileViewport(
      builder: (context, layout) => Stack(
        children: [
          Positioned.fromRect(
            rect: layout.primary,
            child: CupertinoPageScaffold(
              navigationBar: CupertinoNavigationBar(
                automaticallyImplyLeading: false,
                middle: const Text('Account settings'),
                trailing: CupertinoButton(
                  padding: EdgeInsets.zero,
                  onPressed: _busy
                      ? null
                      : () => Navigator.of(context).maybePop(),
                  child: const Text('Done'),
                ),
              ),
              child: SafeArea(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    AccountContent(
                      backend: widget.controller.backend,
                      controller: widget.controller,
                      onBusyChanged: (value) => setState(() => _busy = value),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _MobileConversation extends StatefulWidget {
  const _MobileConversation({
    super.key,
    required this.controller,
    required this.timeline,
    required this.onAccountSettings,
    this.onBack,
  });
  final ChatController controller;
  final TimelineLayout timeline;
  final Future<void> Function() onAccountSettings;
  final VoidCallback? onBack;

  @override
  State<_MobileConversation> createState() => _MobileConversationState();
}

class _MobileConversationState extends State<_MobileConversation> {
  @override
  void dispose() {
    // A cached SDK timeline can remain selected while only Chats is visible.
    for (final pane in [
      widget.controller,
      ?widget.controller.threadPanel.value,
    ]) {
      pane.visibility.value = const ConversationVisibility();
      pane.supplementalVisibility.value = const ConversationVisibility();
      pane.viewAtLiveEnd.value = false;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.controller.selection,
      widget.controller.invitation,
    ]),
    builder: (context, _) {
      final room = widget.controller.selection.value;
      final title = widget.controller.invitation.value?.name ?? room?.name;
      return Column(
        children: [
          BloatChromeSurface(
            role: BloatChromeRole.toolbar,
            child: Row(
              children: [
                if (widget.onBack != null)
                  CupertinoButton(
                    key: const ValueKey('back-to-chats'),
                    padding: const EdgeInsets.all(10),
                    onPressed: widget.onBack,
                    child: const Icon(
                      CupertinoIcons.chevron_back,
                      semanticLabel: 'Back to chats',
                    ),
                  ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      title ?? 'Conversation',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                if (room != null && widget.controller.canUseThreads)
                  CupertinoButton(
                    padding: const EdgeInsets.all(10),
                    onPressed: widget.controller.showThreads,
                    child: const Icon(
                      CupertinoIcons.bubble_left_bubble_right,
                      semanticLabel: 'Threads',
                    ),
                  ),
              ],
            ),
          ),
          if (widget.controller.backend case final AccountBackend account
              when room != null && !widget.controller.backend.isPreview)
            DeviceVerificationNotice(
              key: ObjectKey(account),
              account: account,
              connection: widget.controller.connection,
              onManage: widget.onAccountSettings,
            ),
          Expanded(
            child: title == null
                ? const Center(child: Text('Choose a room'))
                : ConversationPanes(
                    controller: widget.controller,
                    layout: widget.timeline,
                    showRoomHeader: false,
                  ),
          ),
        ],
      );
    },
  );
}
