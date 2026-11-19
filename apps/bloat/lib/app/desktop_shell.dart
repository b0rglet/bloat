import '../platform/desktop_shortcuts.dart';

import '../features/account/device_verification_notice.dart';
import '../core/room_directory_backend.dart';
import 'appearance_panel.dart';
import 'settings_panel.dart';
import 'chrome.dart';
import '../features/search/cached_search_dialog.dart';
import '../core/appearance.dart';
import 'glass_widgets.dart';

import 'dart:async';

import 'native_widgets.dart';

import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart'
    show DragStartBehavior, PointerDeviceKind;

import '../core/chat_controller.dart';
import '../core/account_navigation.dart';
import '../core/models.dart';
import '../core/account_backend.dart';
import '../core/notification_coordinator.dart';
import '../core/read_coordinator.dart';
import '../features/account/account_panel.dart';
import '../features/about/licenses_panel.dart';
import '../features/rooms/room_sidebar.dart';
import '../features/rooms/spaces_rail.dart';
import '../features/rooms/room_dialogs.dart';
import '../features/rooms/message_link_dialog.dart';
import '../features/threads/conversation_panes.dart';
import '../features/timeline/timeline_layout.dart';

class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    required this.controller,
    required this.onLogout,
    required this.onToggleTheme,
    this.notifications,
    this.reads,
    this.appearance = const AppearancePreferences(),
    this.onAppearanceChanged,
    this.onAbout,
    this.onSettings,
    this.navigation,
    this.onAddAccount,
    this.onLogoutAccount,
    this.onRemoveAccount,
    this.onRetryAccount,
    this.notificationsForAccount,
    this.sidebarWidth,
    this.usernameWidth,
    this.onLayoutChanged,
  });
  final ChatController controller;
  final Future<void> Function() onLogout;
  final VoidCallback onToggleTheme;
  final NotificationCoordinator? notifications;
  final ReadCoordinator? reads;
  final AppearancePreferences appearance;
  final ValueChanged<AppearancePreferences>? onAppearanceChanged;
  final VoidCallback? onAbout;
  final void Function(SettingsSection section, String? accountId)? onSettings;
  final AccountNavigation? navigation;
  final VoidCallback? onAddAccount;
  final Future<void> Function(String accountId)? onLogoutAccount;
  final Future<void> Function(String accountId)? onRemoveAccount;
  final void Function(String accountId)? onRetryAccount;
  final NotificationCoordinator? Function(String accountId)?
  notificationsForAccount;
  final double? sidebarWidth, usernameWidth;
  final void Function({
    required double sidebarWidth,
    required double usernameWidth,
  })?
  onLayoutChanged;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  double _sidebarWidth = 280;
  final _timelineLayout = TimelineLayout();

  @override
  void initState() {
    super.initState();
    _sidebarWidth =
        widget.sidebarWidth ?? widget.controller.workspace.sidebarWidth;
    _timelineLayout.resizeUsernameColumn(
      widget.usernameWidth ?? widget.controller.workspace.usernameWidth,
    );
    _timelineLayout.addListener(_saveLayout);
  }

  void _saveLayout() {
    final save = widget.onLayoutChanged ?? widget.controller.saveLayout;
    save(
      usernameWidth: _timelineLayout.usernameWidth,
      sidebarWidth: _sidebarWidth,
    );
  }

  @override
  void didUpdateWidget(DesktopShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sidebarWidth != oldWidget.sidebarWidth &&
        widget.sidebarWidth != null) {
      _sidebarWidth = widget.sidebarWidth!;
    }
    if (widget.usernameWidth != oldWidget.usernameWidth &&
        widget.usernameWidth != null) {
      _timelineLayout.removeListener(_saveLayout);
      _timelineLayout.resizeUsernameColumn(widget.usernameWidth!);
      _timelineLayout.addListener(_saveLayout);
    }
  }

  @override
  void dispose() {
    _timelineLayout.removeListener(_saveLayout);
    _timelineLayout.dispose();
    super.dispose();
  }

  Future<void> _switchRoom() async {
    final controller = widget.controller;
    final navigation = widget.navigation;
    final reveal = controller.obscureConversation();
    var query = '';
    AccountRoomEntry? entry;
    try {
      entry = await showBloatDialog<AccountRoomEntry>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) {
            final entries =
                navigation?.allRooms ??
                [
                  for (final room in controller.rooms.value.where(
                    (room) => !room.isSpace,
                  ))
                    AccountRoomEntry(
                      AccountView(
                        id: '',
                        userId: controller.backend.userId,
                        controller: controller,
                      ),
                      room,
                    ),
                ];
            final matches = entries
                .where(
                  (entry) =>
                      entry.room.name.toLowerCase().contains(
                        query.toLowerCase(),
                      ) ||
                      entry.account.userId.toLowerCase().contains(
                        query.toLowerCase(),
                      ),
                )
                .toList();
            return BloatDialog(
              content: SizedBox(
                width: 480,
                height: 420,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: BloatTextField(
                        autofocus: true,
                        placeholder: 'Go to a conversation…',
                        leading: Icon(CupertinoIcons.search),
                        onChanged: (value) =>
                            setDialogState(() => query = value),
                        onSubmitted: (_) {
                          if (matches.isNotEmpty) {
                            Navigator.pop(context, matches.first);
                          }
                        },
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        itemCount: matches.length,
                        itemBuilder: (context, index) => BloatListRow(
                          leading: Icon(
                            matches[index].room.encrypted
                                ? CupertinoIcons.lock
                                : CupertinoIcons.number,
                            size: 19,
                          ),
                          title: Text(matches[index].room.name),
                          subtitle: navigation?.multiple == true
                              ? Text(matches[index].account.userId)
                              : null,
                          onTap: () => Navigator.pop(context, matches[index]),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      );
    } finally {
      reveal();
    }
    if (entry == null || !mounted) return;
    try {
      if (navigation == null) {
        await controller.selectRoom(entry.room);
      } else {
        await navigation.openRoom(entry.ref);
      }
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not open this conversation.',
        );
      }
    }
  }

  Future<void> _appearanceSettings() async {
    if (widget.onSettings case final open?) {
      open(SettingsSection.appearance, null);
      return;
    }
    final reveal = widget.controller.obscureConversation();
    try {
      await showBloatDialog<void>(
        context: context,
        builder: (_) => AppearancePanel(
          preferences: widget.appearance,
          onChanged: widget.onAppearanceChanged!,
          groupedConversations: widget.navigation?.grouped ?? true,
          onGroupingChanged: widget.navigation?.multiple == true
              ? widget.navigation!.setGrouped
              : null,
        ),
      );
    } finally {
      reveal();
    }
  }

  Future<void> _accountSettings([String? accountId]) async {
    if (widget.onSettings case final open?) {
      open(SettingsSection.accounts, accountId);
      return;
    }
    final controller = accountId == null
        ? widget.controller
        : widget.navigation?.account(accountId)?.controller;
    if (controller == null) return;
    final notifications = accountId == null
        ? widget.notifications
        : widget.notificationsForAccount?.call(accountId);
    final reveal = widget.controller.obscureConversation();
    try {
      await showBloatDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountPanel(
          backend: controller.backend,
          controller: controller,
          notifications: notifications,
        ),
      );
    } finally {
      reveal();
    }
  }

  Future<void> _about() async {
    if (widget.onAbout case final callback?) {
      callback();
      return;
    }
    final reveal = widget.controller.obscureConversation();
    try {
      await showLicensesPanel(context);
    } finally {
      reveal();
    }
  }

  void _newDirectMessage() {
    final accountId =
        widget.navigation?.selectedSpace?.accountId ??
        widget.navigation?.activeAccountId;
    if (accountId != null) {
      _newConversation(accountId, 'dm');
      return;
    }
    final controller = _roomActionController;
    if (controller != null && controller.canManageRooms) {
      unawaited(showRoomEntry(context, controller));
    }
  }

  void _joinRoom() {
    final accountId =
        widget.navigation?.selectedSpace?.accountId ??
        widget.navigation?.activeAccountId;
    if (accountId != null) {
      _newConversation(accountId, 'join');
      return;
    }
    final controller = _roomActionController;
    if (controller != null && controller.canManageRooms) {
      unawaited(showRoomEntry(context, controller, joining: true));
    }
  }

  void _openMessageLink() {
    unawaited(showMessageLinkDialog(context, widget.controller));
  }

  void _searchMessages() {
    unawaited(
      showCachedSearch(
        context,
        widget.controller,
        navigation: widget.navigation,
      ),
    );
  }

  ChatController? get _roomActionController {
    final space = widget.navigation?.selectedSpace;
    return space == null
        ? widget.controller
        : widget.navigation!.account(space.accountId)?.controller;
  }

  void _newConversation(String accountId, String action) {
    final controller = widget.navigation?.account(accountId)?.controller;
    if (controller == null) {
      showBloatNotice(
        context,
        'This account is not available. Retry its connection first.',
      );
      return;
    }
    final priorSpace = controller.selectedSpace.value;
    void opened() {
      final navigation = widget.navigation;
      final room = controller.selection.value;
      if (!mounted ||
          navigation == null ||
          !identical(navigation.account(accountId)?.controller, controller)) {
        return;
      }
      final space = controller.selectedSpace.value;
      if (action == 'create' && space != null && space != priorSpace) {
        navigation.selectAccount(accountId);
        navigation.selectSpace((accountId: accountId, spaceId: space));
      } else if (room != null) {
        navigation.selectAccount(accountId, revealSelection: true);
      }
    }

    switch (action) {
      case 'create':
        unawaited(showCreateRoom(context, controller, onOpened: opened));
      case 'link':
        unawaited(showMessageLinkDialog(context, controller, onOpened: opened));
      default:
        unawaited(
          showRoomEntry(
            context,
            controller,
            joining: action == 'join',
            onOpened: opened,
          ),
        );
    }
  }

  Widget _notice(String? text, {VoidCallback? onRetry}) => text == null
      ? const SizedBox.shrink()
      : ColoredBox(
          color: BloatTheme.of(context).colors.errorSurface,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(child: Text(text)),
                if (onRetry != null)
                  BloatTextButton(
                    onPressed: onRetry,
                    child: const Text('Retry syncing'),
                  ),
              ],
            ),
          ),
        );

  Widget _conversationBody(BuildContext context) {
    final panes = ConversationPanes(
      key: const ValueKey('conversation-pane-layout'),
      controller: widget.controller,
      layout: _timelineLayout,
      onSearch: _searchMessages,
    );
    // Account catalog changes must not recreate the active pane's staged files
    // or inspector forms. Keep its parent and slot stable as the banner changes.
    return Column(
      children: [
        if (widget.navigation?.multiple == true)
          Container(
            key: const ValueKey('sending-account'),
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            color: BloatTheme.of(context).colors.surface,
            child: Text(
              'Sending as ${widget.controller.backend.userId}',
              style: TextStyle(
                fontSize: 11,
                color: BloatTheme.of(context).colors.secondaryText,
              ),
            ),
          ),
        Expanded(key: const ValueKey('conversation-panes'), child: panes),
      ],
    );
  }

  Future<void> _signOut([String? accountId]) async {
    final id = accountId ?? widget.navigation?.activeAccountId;
    final account = widget.navigation?.account(id);
    final controller = account?.controller ?? widget.controller;
    final preview = controller.backend.isPreview;
    final logout = id != null && widget.onLogoutAccount != null
        ? () => widget.onLogoutAccount!(id)
        : widget.onLogout;
    final reveal = widget.controller.obscureConversation();
    bool? confirmed;
    try {
      confirmed = await showBloatDialog<bool>(
        context: context,
        builder: (context) => BloatDialog(
          title: Text(
            preview
                ? 'Leave the preview?'
                : widget.navigation?.multiple == true
                ? 'Sign out of ${account?.userId ?? controller.backend.userId}?'
                : 'Sign out of Bloat?',
          ),
          content: Text(
            preview ? 'Preview messages are kept only for this session.' : 'Queued messages will stop sending and unsent drafts will be lost. Local encryption data will be retained on this device.',
          ),
          actions: [
            BloatTextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            BloatButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(preview ? 'Leave preview' : 'Sign out'),
            ),
          ],
        ),
      );
    } finally {
      reveal();
    }
    if (confirmed != true || !mounted) return;
    try {
      await logout();
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not sign out. Please try again.',
        );
      }
    }
  }

  Future<void> _removeSavedAccount(String id) async {
    final account = widget.navigation?.account(id);
    final remove = widget.onRemoveAccount;
    if (account == null ||
        account.controller != null ||
        account.restoring ||
        account.error == null ||
        remove == null) {
      return;
    }
    final reveal = widget.controller.obscureConversation();
    bool? confirmed;
    try {
      confirmed = await showBloatDialog<bool>(
        context: context,
        builder: (context) => BloatDialog(
          title: Text('Remove saved sign-in for ${account.userId}?'),
          content: const Text(
            'Bloat will stop opening this account automatically. Encrypted local history will remain on this device, and other accounts will stay signed in. This only removes the saved sign-in on this device; it does not revoke the session on the server.',
          ),
          actions: [
            BloatTextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            BloatButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Remove saved sign-in'),
            ),
          ],
        ),
      );
    } finally {
      reveal();
    }
    if (confirmed != true || !mounted) return;
    try {
      await remove(id);
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not remove this saved sign-in. Please try again.',
        );
      }
    }
  }

  void _accountAction(String id, String action) {
    switch (action) {
      case 'settings':
        unawaited(_accountSettings(id));
      case 'signout':
        unawaited(_signOut(id));
      case 'remove':
        unawaited(_removeSavedAccount(id));
      case 'retry':
        widget.onRetryAccount?.call(id);
      default:
        widget.navigation?.selectAccount(id);
    }
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      desktopShortcut(LogicalKeyboardKey.keyF): _searchMessages,
      desktopShortcut(LogicalKeyboardKey.keyL): _openMessageLink,
      desktopShortcut(LogicalKeyboardKey.keyK): _switchRoom,
      desktopShortcut(LogicalKeyboardKey.keyN): _newDirectMessage,
      if (widget.onSettings == null)
        desktopShortcut(LogicalKeyboardKey.comma): _accountSettings,
    },
    child: CupertinoPageScaffold(
      backgroundColor: BloatChromeScope.nativeBackdropOf(context)
          ? CupertinoColors.transparent
          : null,
      child: Column(
        children: [
          if (widget.controller.backend is AccountBackend &&
              !widget.controller.backend.isPreview)
            DeviceVerificationNotice(
              key: ValueKey(widget.controller.backend),
              account: widget.controller.backend as AccountBackend,
              connection: widget.controller.connection,
              onManage: _accountSettings,
            ),
          ValueListenableBuilder<String?>(
            valueListenable: widget.controller.workspaceWarning,
            builder: (_, warning, _) => _notice(warning),
          ),

          ValueListenableBuilder<String?>(
            valueListenable: widget.controller.readWarning,
            builder: (_, warning, _) => _notice(
              warning,
              onRetry: widget.reads?.canRetry == true
                  ? widget.reads!.retry
                  : null,
            ),
          ),
          if (widget.controller.backend is AccountBackend)
            ValueListenableBuilder<String?>(
              valueListenable:
                  (widget.controller.backend as AccountBackend).accountWarning,
              builder: (_, warning, _) => _notice(warning),
            ),
          if (widget.notifications != null)
            ValueListenableBuilder<String?>(
              valueListenable: widget.notifications!.notice,
              builder: (_, warning, _) => _notice(warning),
            ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SpacesRail(
                      controller: widget.controller,
                      navigation: widget.navigation,
                    ),
                    SizedBox(
                      width: _sidebarWidth,
                      child: RoomSidebar(
                        controller: widget.controller,
                        navigation: widget.navigation,
                        onAddAccount: widget.onAddAccount,
                        onAccountAction: _accountAction,
                        onNewConversation: _newConversation,
                        onSwitchRoom: _switchRoom,
                        onToggleTheme: widget.onToggleTheme,
                        onAppearanceSettings: widget.onAppearanceChanged == null
                            ? null
                            : _appearanceSettings,
                        onSignOut: _signOut,
                        onAccountSettings: _accountSettings,
                        onAbout: _about,
                        onNewDirectMessage:
                            _roomActionController?.canManageRooms == true
                            ? _newDirectMessage
                            : null,
                        onOpenMessageLink: _openMessageLink,
                        onCreateRoom:
                            _roomActionController?.backend
                                is RoomDirectoryBackend
                            ? () => showCreateRoom(
                                context,
                                _roomActionController!,
                              )
                            : null,
                        onJoinRoom:
                            _roomActionController?.canManageRooms == true
                            ? _joinRoom
                            : null,
                      ),
                    ),
                    Expanded(child: _conversationBody(context)),
                  ],
                ),
                Positioned(
                  left: SpacesRail.width + _sidebarWidth - 3,
                  top: 0,
                  bottom: 0,
                  width: 6,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.resizeColumn,
                    opaque: false,
                    hitTestBehavior: HitTestBehavior.translucent,
                    child: GestureDetector(
                      supportedDevices: const {
                        PointerDeviceKind.mouse,
                        PointerDeviceKind.touch,
                        PointerDeviceKind.stylus,
                      },
                      dragStartBehavior: DragStartBehavior.down,
                      behavior: HitTestBehavior.translucent,
                      onHorizontalDragUpdate: (details) => setState(() {
                        _sidebarWidth = (_sidebarWidth + details.delta.dx)
                            .clamp(220, 380);
                        _saveLayout();
                      }),
                      child: SizedBox.expand(
                        key: const ValueKey('sidebar-resize'),
                        child: Center(
                          child: SizedBox(
                            width: 1,
                            child: ColoredBox(
                              color: BloatTheme.of(context).colors.border,
                              child: const SizedBox.expand(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
