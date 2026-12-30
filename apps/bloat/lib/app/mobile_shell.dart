import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:fold_layout/fold_layout.dart';

import '../core/account_backend.dart';
import '../core/mobile_push.dart';
import '../core/maintenance_backend.dart';
import '../core/account_navigation.dart';
import '../core/call_coordinator.dart';
import '../core/chat_controller.dart';
import '../core/thread_backend.dart';
import '../core/models.dart';
import '../core/read_state.dart';
import '../core/room_directory_backend.dart';
import '../core/room_list_filter.dart';
import '../features/calls/call_bar.dart';
import '../features/rooms/mobile_spaces.dart';
import '../features/rooms/room_avatar.dart';
import '../features/search/mobile_search_button.dart';
import 'settings_panel.dart';
import '../features/account/device_verification_notice.dart';
import '../features/account/verification_requests.dart';
import '../features/rooms/room_dialogs.dart';
import '../features/threads/conversation_panes.dart';
import '../features/threads/mobile_thread_header.dart';
import '../features/timeline/timeline_layout.dart';
import 'glass_widgets.dart';
import 'mobile_layout.dart';
import 'mobile_sheet.dart';
import 'mobile_side_navigation.dart';
import 'mobile_push_tile.dart';
import 'native_widgets.dart';

class MobileShell extends StatefulWidget {
  const MobileShell({
    super.key,
    required this.controller,
    required this.navigation,
    required this.onAddAccount,
    required this.onLogout,
    required this.onSettings,
    this.onRetryAccount,
    this.onRemoveAccount,
    this.retryReadForAccount,
    this.push,
    this.reveal = 0,
  });
  final MobilePushAccount? push;
  final int reveal;
  final ChatController controller;
  final AccountNavigation navigation;

  /// Opens settings at [section], for the account with ID `accountId` when
  /// given, otherwise for the active one.
  final void Function(
    SettingsSection? section,
    ValueChanged<MobileDestination> onDestination, [
    String? accountId,
  ])
  onSettings;
  final VoidCallback onAddAccount;
  final ValueChanged<String>? onRetryAccount, onRemoveAccount;
  final VoidCallback? Function(String)? retryReadForAccount;
  final Future<void> Function() onLogout;

  @override
  State<MobileShell> createState() => _MobileShellState();
}

class _MobileShellState extends State<MobileShell> {
  final _timeline = TimelineLayout()..resizeUsernameColumn(84);
  final _filter = TextEditingController();
  final _railSpaceMenu = MenuController();
  // Move the live pane between the phone route and the wide split on a fold.
  var _conversation = GlobalKey();
  var _threadHeader = GlobalKey<MobileThreadHeaderState>();
  final _phoneNavigation = GlobalKey<NavigatorState>();
  bool _opened = false, _account = false, _split = false;
  void _showConversation() {
    if (!_opened && !_split) {
      _conversation = GlobalKey();
      _threadHeader = GlobalKey<MobileThreadHeaderState>();
    }
    _opened = true;
  }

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
      _showConversation();
      _account = false;
    }
  }

  Future<void> _open(Future<void> Function() select) async {
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final opening = select();
      setState(() {
        _showConversation();
        _account = false;
      });
      await opening;
    } on ChatFailure catch (error) {
      if (mounted) showBloatNotice(context, error.message);
    }
  }

  /// The joined room's own call controls disappear when the person goes
  /// back to Chats, opens a thread, or switches accounts.
  Widget _backgroundCall(AccountView account, bool showingChat) {
    final owner = account.controller;
    final calls = owner?.calls;
    if (owner == null || calls == null || !calls.canJoin) {
      return const SizedBox.shrink();
    }
    return ValueListenableBuilder<ActiveCall?>(
      key: ObjectKey(owner),
      valueListenable: calls.active,
      builder: (context, call, _) {
        if (call == null) return const SizedBox.shrink();
        return ListenableBuilder(
          listenable: Listenable.merge([
            owner.threadSidebarOpen,
            owner.inspectorBusy,
          ]),
          builder: (context, _) {
            if (showingChat &&
                owner == widget.controller &&
                owner.selection.value?.id == call.roomId &&
                owner.invitation.value == null &&
                !owner.threadSidebarOpen.value) {
              return const SizedBox.shrink();
            }
            final room = owner.rooms.value
                .where((room) => room.id == call.roomId)
                .firstOrNull;
            final name = room?.name ?? call.roomId;
            return BackgroundCallBar(
              calls: calls,
              call: call,
              label: widget.navigation.multiple
                  ? '$name · ${account.userId}'
                  : name,
              onReturn: room == null || owner.inspectorBusy.value
                  ? null
                  : () => _open(() {
                      final opening = widget.navigation.openRoom((
                        accountId: account.id,
                        roomId: room.id,
                      ));
                      owner.revealCallRoom(room);
                      return opening;
                    }),
            );
          },
        );
      },
    );
  }

  Future<void> _signOut(BuildContext source) async {
    final account = widget.controller;
    final confirm = await showBloatDialog<bool>(
      context: source,
      barrierDismissible: false,
      builder: (context) => BloatDialog(
        title: const Text('Sign out?'),
        content: SizedBox(width: 260, child: Text(account.backend.userId)),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          BloatTextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              'Sign out',
              style: TextStyle(color: BloatTheme.of(context).colors.error),
            ),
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

  Future<void> _accountSettings() async =>
      widget.onSettings(SettingsSection.accounts, _selectDestination);

  void _selectDestination(MobileDestination destination) {
    if (!mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    if (destination == MobileDestination.settings) {
      widget.onSettings(null, _selectDestination);
      return;
    }
    setState(() {
      _account = destination == MobileDestination.account;
      _opened = false;
    });
  }

  Future<void> _sortConversations(BuildContext source) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final recentFirst = widget.navigation.recentRoomsFirst;
    final choice = await showBloatActionSheet<bool>(
      context: source,
      builder: (sheet) => MobileChoiceSheet(
        title: 'Sort conversations',
        message: 'Recent activity hides muted conversations.',
        actions: [
          for (final recent in [true, false])
            MobileSheetAction(
              recent ? 'Recent activity' : 'Favourites first',
              icon: recent ? CupertinoIcons.clock : CupertinoIcons.star,
              selected: recentFirst == recent,
              onPressed: () => Navigator.pop(sheet, recent),
            ),
        ],
      ),
    );
    if (mounted && choice != null) {
      widget.navigation.setRecentRoomsFirst(choice);
    }
  }

  Future<void> _newConversation(
    BuildContext source,
    AccountView account,
  ) async {
    final controller = account.controller;
    if (controller == null) return;
    final accountId = account.id;
    final priorSpace = controller.selectedSpace.value;
    final choice = await showBloatActionSheet<String>(
      context: source,
      builder: (context) => MobileChoiceSheet(
        title: 'New conversation',
        message: controller.backend.userId,
        actions: [
          for (final (action, icon) in [
            if (controller.canManageRooms) ...[
              ('Direct message', CupertinoIcons.person),
              ('Join a room', CupertinoIcons.link),
            ],
            if (controller.backend is RoomDirectoryBackend)
              ('Create a room', CupertinoIcons.plus_bubble),
          ])
            MobileSheetAction(
              action,
              icon: icon,
              onPressed: () => Navigator.pop(context, action),
            ),
        ],
      ),
    );
    if (choice == null ||
        !mounted ||
        widget.navigation.account(accountId)?.controller != controller) {
      return;
    }
    // Folding can rebuild the initiating button while the sheet stays open.
    final presenter = source.mounted ? source : context;
    if (!presenter.mounted) return;
    void opened() {
      if (!mounted ||
          widget.navigation.account(accountId)?.controller != controller) {
        return;
      }
      final space = controller.selectedSpace.value;
      final openSpace = space != null && space != priorSpace;
      widget.navigation.selectAccount(accountId, revealSelection: !openSpace);
      if (openSpace) {
        widget.navigation.selectSpace((accountId: accountId, spaceId: space));
      }

      setState(() {
        _query = '';
        _filter.clear();
        if (openSpace) {
          _opened = false;
        } else {
          _showConversation();
        }
        _account = false;
      });
    }

    if (choice == 'Create a room') {
      await showCreateRoom(presenter, controller, onOpened: opened);
    } else {
      await showRoomEntry(
        presenter,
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
      final split = _split = layout.detail != null;
      final sideBySide = split && layout.primary.right <= layout.detail!.left;
      final showChat = split || _opened && !_account;
      final chatSideBar = showChat && layout.hasSideBar;
      final secondSideAction = showChat && layout.fitsSideActions(2);
      final roomBackInRail = !split && chatSideBar;
      final roomBackSlots = split ? 0 : 1;
      final hasThreads = widget.controller.canUseThreadSidebar;
      final roomThreadsInRail =
          showChat && hasThreads && layout.fitsSideActions(roomBackSlots + 1);
      final supportsSearch = widget.controller.backend is CachedSearchBackend;
      final roomSearchInRail =
          showChat &&
          supportsSearch &&
          layout.fitsSideActions(roomBackSlots + (hasThreads ? 2 : 1));
      final threadSearchInRail =
          showChat && supportsSearch && layout.fitsSideActions(3);

      void search({String? threadRoot}) {
        final pane = _conversation.currentContext;
        if (pane != null) {
          showMobileConversationSearch(
            pane,
            widget.controller,
            threadRoot: threadRoot,
          );
        }
      }

      void back() {
        FocusManager.instance.primaryFocus?.unfocus();
        setState(() => _opened = false);
      }

      final spaceColumn = sideBySide && layout.primary.width >= 296;
      final display = View.of(context).display;
      final phoneDrawer =
          !split &&
          display.size.shortestSide / display.devicePixelRatio < 600 &&
          layout.barAxis == Axis.horizontal &&
          (defaultTargetPlatform != TargetPlatform.iOS ||
              FoldLayoutScope.of(context).hingeStatus ==
                  FoldHingeStatus.unknown);
      // Let the edge gesture start at the glass edge in landscape. The
      // controls on both pages still sit inside the system's safe area.
      final leftInset = phoneDrawer ? layout.primary.left : 0.0;
      Widget rooms([VoidCallback? openDrawer]) => LayoutBuilder(
        builder: (context, constraints) => _rooms(
          showSelection: split,
          railMenu: spaceColumn || phoneDrawer ? _railSpaceMenu : null,
          paneHeight: constraints.maxHeight,
          openDrawer: openDrawer,
        ),
      );
      final master = _account
          ? Padding(
              padding: EdgeInsets.only(left: leftInset),
              child: _accounts(),
            )
          : phoneDrawer
          ? ListenableBuilder(
              listenable: widget.navigation,
              builder: (context, _) => PhoneSpacesDrawer(
                navigation: widget.navigation,
                enabled:
                    !showChat &&
                    widget.navigation.accounts.any(
                      (a) => a.controller?.joinedSpaces.isNotEmpty == true,
                    ),
                paneTop: layout.primary.top,
                leftInset: leftInset,
                onShowNames: _railSpaceMenu.open,
                rooms: rooms,
              ),
            )
          : spaceColumn
          ? Row(
              textDirection: TextDirection.ltr,
              children: [
                MobileSpacesColumn(
                  navigation: widget.navigation,
                  paneTop: layout.primary.top,
                  onShowNames: _railSpaceMenu.open,
                ),
                Expanded(child: rooms()),
              ],
            )
          : rooms();
      Widget conversation() => MobileThreadNavigation(
        key: _conversation,
        headerKey: _threadHeader,
        bottomInset: layout.chatBottomInset,
        backInRail: chatSideBar,
        moreInRail: secondSideAction,
        searchInRail: threadSearchInRail,
        child: _MobileConversation(
          key: ObjectKey(widget.controller),
          controller: widget.controller,
          timeline: _timeline,
          onAccountSettings: _accountSettings,
          threadsInHeader: !roomThreadsInRail,
          searchInRail: roomSearchInRail,
          onBack: split || roomBackInRail ? null : back,
        ),
      );
      final pane = layout.detail ?? layout.primary;
      final chatBounds = Rect.fromLTRB(
        pane.left,
        pane.top,
        pane.right,
        pane.bottom + layout.chatBottomInset,
      );
      Widget withCalls(Widget child) => Column(
        children: [
          Padding(
            padding: EdgeInsets.only(left: leftInset),
            child: ListenableBuilder(
              listenable: widget.navigation,
              builder: (context, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final account in widget.navigation.accounts)
                    _backgroundCall(account, showChat),
                ],
              ),
            ),
          ),
          Expanded(child: child),
        ],
      );
      return Stack(
        children: [
          if (sideBySide)
            Positioned(
              top: 0,
              bottom: 0,
              left: layout.primary.left,
              width: layout.primary.width,
              child: ColoredBox(color: BloatTheme.of(context).colors.surface),
            ),
          if (!split)
            Positioned.fromRect(
              rect: Rect.fromLTRB(
                chatBounds.left - leftInset,
                chatBounds.top,
                chatBounds.right,
                chatBounds.bottom,
              ),
              child: withCalls(
                NavigatorPopHandler<Object?>(
                  enabled: showChat,
                  onPopWithResult: (_) =>
                      _phoneNavigation.currentState?.maybePop(),
                  child: Navigator(
                    key: _phoneNavigation,
                    pages: [
                      CupertinoPage<void>(
                        key: const ValueKey('mobile-master'),
                        child: Padding(
                          padding: EdgeInsets.only(
                            bottom: layout.chatBottomInset,
                          ),
                          child: master,
                        ),
                      ),
                      if (showChat)
                        CupertinoPage<void>(
                          key: ObjectKey(_conversation),
                          child: ValueListenableBuilder<bool>(
                            valueListenable: widget.controller.inspectorBusy,
                            child: Padding(
                              padding: EdgeInsets.only(left: leftInset),
                              child: conversation(),
                            ),
                            builder: (_, busy, child) =>
                                PopScope(canPop: !busy, child: child!),
                          ),
                        ),
                    ],
                    onDidRemovePage: (page) {
                      if (page.key == ObjectKey(_conversation) &&
                          _opened &&
                          mounted) {
                        back();
                      }
                    },
                  ),
                ),
              ),
            )
          else ...[
            Positioned.fromRect(
              key: const ValueKey('mobile-master'),
              rect: layout.primary,
              child: sideBySide
                  ? master
                  : ColoredBox(
                      color: BloatTheme.of(context).colors.surface,
                      child: master,
                    ),
            ),
            Positioned.fromRect(
              key: const ValueKey('mobile-detail'),
              rect: chatBounds,
              child: withCalls(
                Listener(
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
            ),
          ],
          if (layout.bar case final rect?)
            Positioned.fromRect(
              rect: rect,
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  widget.controller.selection,
                  widget.controller.invitation,
                  widget.controller.threadSidebarOpen,
                  widget.controller.inspectorPage,
                  widget.controller.inspectorBusy,
                  widget.controller.threadSidebarPage,
                  widget.controller.threadTargetRoot,
                ]),
                builder: (context, _) {
                  final controller = widget.controller;
                  final actions = <MobileSideAction>[];
                  if (roomBackInRail &&
                      (!controller.threadSidebarOpen.value ||
                          controller.invitation.value != null ||
                          controller.selection.value == null)) {
                    actions.add((
                      label: 'Back to chats',
                      icon: CupertinoIcons.chevron_back,
                      onPressed: back,
                    ));
                  }
                  if (chatSideBar &&
                      controller.selection.value != null &&
                      controller.invitation.value == null) {
                    if (!controller.threadSidebarOpen.value) {
                      if (roomSearchInRail) {
                        actions.add((
                          label: 'Search room',
                          icon: CupertinoIcons.search,
                          onPressed: () => search(),
                        ));
                      }
                      if (roomThreadsInRail) {
                        actions.add((
                          label: 'Threads',
                          icon: CupertinoIcons.bubble_left_bubble_right,
                          onPressed: controller.showThreads,
                        ));
                      }
                    } else if (controller.inspectorPage.value ==
                        ConversationInspectorPage.threads) {
                      actions.add((
                        label: mobileThreadBackLabel(controller),
                        icon: CupertinoIcons.chevron_back,
                        onPressed: () => mobileThreadBack(controller),
                      ));
                      final root = controller.threadTargetRoot.value;
                      if (threadSearchInRail &&
                          controller.threadSidebarPage.value ==
                              ThreadSidebarPage.thread &&
                          root != null) {
                        actions.add((
                          label: 'Search thread',
                          icon: CupertinoIcons.search,
                          onPressed: () => search(threadRoot: root),
                        ));
                      }
                      if (secondSideAction) {
                        actions.add((
                          label: 'Thread options',
                          icon: CupertinoIcons.ellipsis,
                          onPressed: () =>
                              _threadHeader.currentState?.showOptions(),
                        ));
                      }
                    } else {
                      actions.add((
                        label: mobileRoomInfoBackLabel(controller),
                        icon: CupertinoIcons.chevron_back,
                        onPressed: controller.inspectorBusy.value
                            ? null
                            : controller.backFromRoomInfo,
                      ));
                    }
                  }
                  return MobileSideNavigation(
                    onLeft: rect.right <= layout.primary.left,
                    axis: layout.barAxis,
                    selected: _account
                        ? MobileDestination.account
                        : MobileDestination.chats,
                    onSelected: _selectDestination,
                    actions: actions,
                  );
                },
              ),
            ),
        ],
      );
    },
  );

  /// A row above the chats for each signed-in account with pending
  /// verification requests, opening that account's settings. Requests expire
  /// after ten minutes, and Settings is otherwise the only place they show.
  Widget _verificationRequests() => ListenableBuilder(
    listenable: widget.navigation,
    builder: (context, _) => VerificationRequests(
      accounts: verificationAccounts(widget.navigation, widget.controller),
      builder: (context, prompts) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final prompt in prompts)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: CupertinoButton(
                key: ValueKey('verification-requests-${prompt.accountId}'),
                color: BloatTheme.of(context).colors.mutedSurface,
                borderRadius: BorderRadius.circular(16),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                onPressed: () => widget.onSettings(
                  SettingsSection.accounts,
                  _selectDestination,
                  prompt.accountId,
                ),
                child: Text(
                  prompt.label,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: BloatTheme.of(context).colors.accent),
                ),
              ),
            ),
        ],
      ),
    ),
  );

  Widget _accounts() => ListenableBuilder(
    listenable: widget.navigation,
    builder: (context, _) {
      final colors = BloatTheme.of(context).colors;
      Widget group(List<Widget> rows) => CupertinoListSection.insetGrouped(
        topMargin: 0,
        margin: EdgeInsets.zero,
        backgroundColor: CupertinoColors.transparent,
        decoration: BoxDecoration(
          color: colors.mutedSurface,
          borderRadius: BorderRadius.circular(16),
        ),
        clipBehavior: Clip.antiAlias,
        hasLeading: false,
        children: rows,
      );
      return ListView(
        key: const PageStorageKey('mobile-account-list'),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
        children: [
          Text('Accounts', style: BloatTheme.of(context).text.largeHeading),
          const SizedBox(height: 16),
          group([
            for (final account in widget.navigation.accounts) ...[
              Semantics(
                selected: account.id == widget.navigation.activeAccountId,
                child: CupertinoListTile(
                  title: Text(account.userId),
                  trailing: account.id == widget.navigation.activeAccountId
                      ? const Icon(CupertinoIcons.check_mark)
                      : null,
                  subtitle: account.error == null ? null : Text(account.error!),
                  onTap: account.controller == null
                      ? null
                      : () => widget.navigation.selectAccount(account.id),
                ),
              ),
              if (account.error != null &&
                  account.controller == null &&
                  !account.restoring &&
                  !account.removing) ...[
                if (widget.onRetryAccount case final retry?)
                  CupertinoListTile(
                    title: const Text('Retry sign-in'),
                    onTap: () => retry(account.id),
                  ),
                if (widget.onRemoveAccount case final remove?)
                  CupertinoListTile(
                    title: const Text('Remove saved sign-in'),
                    onTap: () => remove(account.id),
                  ),
              ],
              if (account.controller case final controller?)
                for (final warning in [
                  controller.workspaceWarning,
                  controller.readWarning,
                  if (controller.backend case final AccountBackend backend)
                    backend.accountWarning,
                ])
                  ValueListenableBuilder<String?>(
                    valueListenable: warning,
                    builder: (_, text, _) {
                      if (text == null) return const SizedBox.shrink();
                      final retry = identical(warning, controller.readWarning)
                          ? widget.retryReadForAccount?.call(account.id)
                          : null;
                      return CupertinoListTile(
                        title: Text(text),
                        trailing: retry == null
                            ? null
                            : CupertinoButton(
                                onPressed: retry,
                                child: const Text('Retry'),
                              ),
                      );
                    },
                  ),
            ],
            CupertinoListTile(
              title: const Text('Add account'),
              leading: const Icon(CupertinoIcons.person_add),
              onTap: widget.onAddAccount,
            ),
          ]),
          if (widget.push != null ||
              widget.controller.backend is AccountBackend) ...[
            const SizedBox(height: 16),
            group([
              if (widget.push case final push?) MobilePushTile(push: push),
              if (widget.controller.backend is AccountBackend)
                CupertinoListTile(
                  title: const Text('Account settings'),
                  subtitle: const Text('Profile, verification and recovery'),
                  trailing: const CupertinoListTileChevron(),
                  onTap: _accountSettings,
                ),
            ]),
          ],
          const SizedBox(height: 16),
          group([
            CupertinoListTile(
              title: Text('Sign out', style: TextStyle(color: colors.error)),
              onTap: () => _signOut(context),
            ),
          ]),
        ],
      );
    },
  );

  Widget _rooms({
    required bool showSelection,
    required MenuController? railMenu,
    required double paneHeight,
    VoidCallback? openDrawer,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      // A call and landscape keyboard can leave only enough room for the
      // focused filter and one result. Keep the filter mounted throughout.
      if (paneHeight >= 3 * MobileToolbarButton.extent + 36) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 16, 12),
          child: ListenableBuilder(
            listenable: widget.navigation,
            builder: (context, _) {
              final nav = widget.navigation;
              final selected = nav.selectedSpace;
              final owner = nav.account(
                selected?.accountId ?? nav.activeAccountId,
              );
              final controller = owner?.controller;
              final space = selected == null
                  ? null
                  : controller?.rooms.value
                        .where((r) => r.id == selected.spaceId)
                        .firstOrNull;
              return Row(
                children: [
                  Expanded(
                    child: MobileSpacesTitle(
                      navigation: nav,
                      title: space?.name ?? 'Chats',
                      paneHeight: paneHeight,
                      railMenu: railMenu,
                      openDrawer: openDrawer,
                    ),
                  ),
                  MobileToolbarButton(
                    key: const ValueKey('conversation-sort'),
                    onPressed: () => _sortConversations(context),
                    icon: CupertinoIcons.arrow_up_arrow_down,
                    label: 'Sort conversations',
                  ),
                  if (owner != null &&
                      controller != null &&
                      (controller.canManageRooms ||
                          controller.backend is RoomDirectoryBackend)) ...[
                    const SizedBox(width: 4),
                    Builder(
                      builder: (source) => MobileToolbarButton(
                        onPressed: () => _newConversation(source, owner),
                        icon: CupertinoIcons.square_pencil,
                        label: 'New conversation',
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
        _verificationRequests(),
      ],
      Padding(
        key: const ValueKey('mobile-room-filter'),
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: CupertinoSearchTextField(
          controller: _filter,
          style: TextStyle(
            fontSize: 16,
            color: BloatTheme.of(context).colors.text,
          ),
          borderRadius: BorderRadius.circular(24),
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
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
            final matches = nav.visibleRooms.where(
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
              if (nav.recentRoomsFirst && matches.isNotEmpty) {
                return Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Muted conversations are hidden from Recent activity.',
                          textAlign: TextAlign.center,
                        ),
                        CupertinoButton(
                          onPressed: () => nav.setRecentRoomsFirst(false),
                          child: const Text('Switch to Favourites first'),
                        ),
                      ],
                    ),
                  ),
                );
              }
              return Center(
                child: Text(
                  _query.isNotEmpty
                      ? 'No matching rooms'
                      : widget.controller.connection.value ==
                            ConnectionStatus.connecting
                      ? 'Loading rooms…'
                      : nav.selectedSpace != null
                      ? 'No rooms in this Space'
                      : 'No rooms',
                ),
              );
            }
            return ListView.builder(
              key: _query.isEmpty
                  ? PageStorageKey(('mobile-room-list', nav.selectedSpace))
                  : ValueKey((nav.selectedSpace, _query)),
              padding: const EdgeInsets.symmetric(horizontal: 10),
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
                final selected =
                    showSelection &&
                    entry.account.id == nav.activeAccountId &&
                    widget.controller.selection.value?.id == room.id;
                return Semantics(
                  key: ValueKey(entry.ref),
                  selected: showSelection ? selected : null,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: CupertinoListTile(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      leadingSize: 36,
                      leadingToTitle: 10,
                      leading: ExcludeSemantics(
                        child: roomAvatar(
                          entry.account.controller ?? widget.controller,
                          room,
                          size: 36,
                          radius: 18,
                          fallback: DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: BloatTheme.of(context).colors.accent
                                  .withValues(alpha: .24),
                            ),
                            child: Center(
                              child: Text(
                                room.name
                                        .trim()
                                        .characters
                                        .firstOrNull
                                        ?.toUpperCase() ??
                                    '#',
                                textScaler: TextScaler.noScaling,
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: BloatTheme.of(context).colors.text,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      backgroundColor: selected
                          ? BloatTheme.of(context).colors.selection
                          : null,
                      title: Text(
                        room.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: unread
                              ? FontWeight.bold
                              : FontWeight.normal,
                        ),
                      ),
                      additionalInfo: unread ? _MobileUnreadBadge(room) : null,
                      subtitle: nav.multiple
                          ? Text(entry.account.userId)
                          : room.topic.isEmpty
                          ? null
                          : Text(
                              room.topic,
                              style: const TextStyle(fontSize: 13),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                      onTap: () => _open(() => nav.openRoom(entry.ref)),
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    ],
  );
}

class _MobileUnreadBadge extends StatelessWidget {
  const _MobileUnreadBadge(this.room);
  final ChatRoom room;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final count = room.unreadCount, threads = room.unreadThreadCount;
    final mention = RoomListFilter.mentions.includes(room);
    final color = mention ? colors.error : colors.accent;
    final icon = mention
        ? CupertinoIcons.at
        : count > 0
        ? null
        : threads > 0
        ? CupertinoIcons.bubble_left_bubble_right
        : CupertinoIcons.bookmark;
    return Semantics(
      label: [
        if (count > 0) '$count unread ${count == 1 ? 'message' : 'messages'}',
        if (threads > 0)
          '$threads unread ${threads == 1 ? 'thread' : 'threads'}',
        if (mention) 'Unread mention',
        if (room.markedUnread) 'Marked unread',
      ].join(', '),
      child: ExcludeSemantics(
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: color.withValues(alpha: .14),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) Icon(icon, color: color, size: 14),
                if (count > 0) ...[
                  if (icon != null) const SizedBox(width: 3),
                  Text(
                    count > 999 ? '999+' : '$count',
                    style: TextStyle(
                      color: color,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MobileConversation extends StatefulWidget {
  const _MobileConversation({
    super.key,
    required this.controller,
    required this.timeline,
    required this.onAccountSettings,
    required this.threadsInHeader,
    required this.searchInRail,
    this.onBack,
  });
  final ChatController controller;
  final TimelineLayout timeline;
  final Future<void> Function() onAccountSettings;
  final VoidCallback? onBack;
  final bool threadsInHeader, searchInRail;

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
      widget.controller.threadSidebarOpen,
    ]),
    builder: (context, _) {
      final room = widget.controller.selection.value;
      final invite = widget.controller.invitation.value;
      final title = invite?.name ?? room?.name;
      final headerThreads =
          widget.threadsInHeader &&
          room != null &&
          invite == null &&
          widget.controller.canUseThreadSidebar;
      final canSearch =
          room != null &&
          invite == null &&
          widget.controller.backend is CachedSearchBackend;
      final name = Text(
        title ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: BloatTheme.of(context).text.title.copyWith(fontSize: 17),
      );
      final header = MobileConversationHeader(
        back: widget.onBack == null
            ? null
            : MobileToolbarButton(
                key: const ValueKey('back-to-chats'),
                onPressed: widget.onBack,
                icon: CupertinoIcons.chevron_back,
                label: 'Back to chats',
              ),
        title: room == null || invite != null
            ? name
            : MobileGlassTitle(
                child: Semantics(
                  label: 'Room details for ${room.name}',
                  button: true,
                  child: CupertinoButton(
                    key: const ValueKey('mobile-room-title'),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    onPressed: () => openMobileRoomDetails(widget.controller),
                    child: ExcludeSemantics(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(child: name),
                          const SizedBox(width: 6),
                          Icon(
                            CupertinoIcons.info_circle,
                            size: 17,
                            color: BloatTheme.of(context).colors.secondaryText,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
        actions: [
          if (room != null &&
              invite == null &&
              !room.isSpace &&
              room.encrypted &&
              widget.controller.calls?.canJoin == true)
            MobileCallButton(calls: widget.controller.calls!, roomId: room.id),
          if (canSearch && !widget.searchInRail)
            MobileSearchButton(controller: widget.controller),
          if (headerThreads)
            MobileToolbarButton(
              onPressed: widget.controller.showThreads,
              icon: CupertinoIcons.bubble_left_bubble_right,
              label: 'Threads',
            ),
        ],
      );
      return Column(
        children: [
          if (!widget.controller.threadSidebarOpen.value &&
              (room == null || invite != null))
            header,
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
                    mobileHeader: header,
                    expandInspector: true,
                  ),
          ),
        ],
      );
    },
  );
}
