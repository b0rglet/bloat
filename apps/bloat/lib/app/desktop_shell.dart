import 'package:flutter/foundation.dart';

import '../features/account/device_verification_notice.dart';
import '../core/room_directory_backend.dart';
import 'appearance_panel.dart';
import '../features/search/cached_search_dialog.dart';
import '../core/appearance.dart';
import 'glass_widgets.dart';

import 'dart:async';

import 'native_widgets.dart';

import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart'
    show DragStartBehavior, PointerDeviceKind;

import '../core/chat_controller.dart';
import '../core/models.dart';
import '../core/account_backend.dart';
import '../core/notification_coordinator.dart';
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
    this.appearance = const AppearancePreferences(),
    this.onAppearanceChanged,
    this.onAbout,
  });
  final ChatController controller;
  final Future<void> Function() onLogout;
  final VoidCallback onToggleTheme;
  final NotificationCoordinator? notifications;
  final AppearancePreferences appearance;
  final ValueChanged<AppearancePreferences>? onAppearanceChanged;
  final VoidCallback? onAbout;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  double _sidebarWidth = 280;
  final _timelineLayout = TimelineLayout();

  @override
  void initState() {
    super.initState();
    _sidebarWidth = widget.controller.workspace.sidebarWidth;
    _timelineLayout.resizeUsernameColumn(
      widget.controller.workspace.usernameWidth,
    );
    _timelineLayout.addListener(_saveLayout);
  }

  void _saveLayout() => widget.controller.saveLayout(
    usernameWidth: _timelineLayout.usernameWidth,
    sidebarWidth: _sidebarWidth,
  );

  @override
  void dispose() {
    _timelineLayout.removeListener(_saveLayout);
    _timelineLayout.dispose();
    super.dispose();
  }

  Future<void> _switchRoom() async {
    final reveal = widget.controller.obscureConversation();
    var query = '';
    ChatRoom? room;
    try {
      room = await showBloatDialog<ChatRoom>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) {
            final matches = widget.controller.rooms.value
                .where(
                  (room) =>
                      !room.isSpace &&
                      room.name.toLowerCase().contains(query.toLowerCase()),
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
                        onChanged: (value) => setDialogState(() => query = value),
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
                            matches[index].encrypted
                                ? CupertinoIcons.lock
                                : CupertinoIcons.number,
                            size: 19,
                          ),
                          title: Text(matches[index].name),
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
    if (room != null && mounted) unawaited(widget.controller.selectRoom(room));
  }

  Future<void> _appearanceSettings() async {
    final reveal = widget.controller.obscureConversation();
    try {
      await showBloatDialog<void>(
        context: context,
        builder: (_) => AppearancePanel(
          preferences: widget.appearance,
          onChanged: widget.onAppearanceChanged!,
        ),
      );
    } finally {
      reveal();
    }
  }

  Future<void> _accountSettings() async {
    final reveal = widget.controller.obscureConversation();
    try {
      await showBloatDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AccountPanel(
          backend: widget.controller.backend,
          controller: widget.controller,
          notifications: widget.notifications,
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
    if (widget.controller.canManageRooms) {
      unawaited(showRoomEntry(context, widget.controller));
    }
  }

  void _joinRoom() {
    if (widget.controller.canManageRooms) {
      unawaited(showRoomEntry(context, widget.controller, joining: true));
    }
  }

  void _openMessageLink() {
    unawaited(showMessageLinkDialog(context, widget.controller));
  }

  Widget _notice(String? text) => text == null
      ? const SizedBox.shrink()
      : ColoredBox(
          color: BloatTheme.of(context).colors.errorSurface,
          child: Padding(padding: const EdgeInsets.all(12), child: Text(text)),
        );

  Future<void> _signOut() async {
    final preview = widget.controller.backend.isPreview;
    final reveal = widget.controller.obscureConversation();
    bool? confirmed;
    try {
      confirmed = await showBloatDialog<bool>(
        context: context,
        builder: (context) => BloatDialog(
          title: Text(preview ? 'Leave the preview?' : 'Sign out of Bloat?'),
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
      await widget.onLogout();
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

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () =>
          showCachedSearch(context, widget.controller),
      if (defaultTargetPlatform != TargetPlatform.macOS)
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            showCachedSearch(context, widget.controller),
      const SingleActivator(LogicalKeyboardKey.keyL, meta: true):
          _openMessageLink,
      if (defaultTargetPlatform != TargetPlatform.macOS)
        const SingleActivator(LogicalKeyboardKey.keyL, control: true):
            _openMessageLink,
      const SingleActivator(LogicalKeyboardKey.keyK, meta: true): _switchRoom,
      const SingleActivator(LogicalKeyboardKey.keyN, meta: true):
          _newDirectMessage,
      if (defaultTargetPlatform != TargetPlatform.macOS)
        const SingleActivator(LogicalKeyboardKey.keyN, control: true):
            _newDirectMessage,
      const SingleActivator(LogicalKeyboardKey.comma, meta: true):
          _accountSettings,
      if (defaultTargetPlatform != TargetPlatform.macOS)
        const SingleActivator(LogicalKeyboardKey.keyK, control: true):
            _switchRoom,
    },
    child: CupertinoPageScaffold(
      child: Column(
        children: [
          if (widget.controller.backend is AccountBackend &&
              !widget.controller.backend.isPreview)
            DeviceVerificationNotice(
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
            builder: (_, warning, _) => _notice(warning),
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
                    SpacesRail(controller: widget.controller),
                    SizedBox(
                      width: _sidebarWidth,
                      child: RoomSidebar(
                        controller: widget.controller,
                        onSwitchRoom: _switchRoom,
                        onToggleTheme: widget.onToggleTheme,
                        onAppearanceSettings: widget.onAppearanceChanged == null
                            ? null
                            : _appearanceSettings,
                        onSignOut: _signOut,
                        onAccountSettings: _accountSettings,
                        onAbout: _about,
                        onNewDirectMessage: widget.controller.canManageRooms
                            ? _newDirectMessage
                            : null,
                        onOpenMessageLink: _openMessageLink,
                        onCreateRoom:
                            widget.controller.backend is RoomDirectoryBackend
                            ? () => showCreateRoom(context, widget.controller)
                            : null,
                        onJoinRoom: widget.controller.canManageRooms
                            ? _joinRoom
                            : null,
                      ),
                    ),
                    Expanded(
                      child: ConversationPanes(
                        controller: widget.controller,
                        layout: _timelineLayout,
                      ),
                    ),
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
