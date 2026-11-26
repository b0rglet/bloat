import '../../app/glass_widgets.dart';
import '../../app/loading_overlay.dart';

import '../../app/native_widgets.dart';

import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/room_directory_backend.dart';
import '../../core/room_features_backend.dart';
import '../../core/thread_backend.dart';
import 'room_directory_dialog.dart';
import 'mobile_room_details.dart';
import 'conversation_tools_dialog.dart';
import '../../core/conversation_tools_backend.dart';
import 'room_discovery_dialog.dart';

Future<T?> _roomDialog<T>(
  BuildContext context,
  ChatController controller,
  WidgetBuilder builder,
) async {
  final reveal = controller.obscureConversation();
  try {
    return await showBloatDialog<T>(
      context: context,
      barrierDismissible: false,
      builder: builder,
    );
  } finally {
    reveal();
  }
}

Future<void> showRoomEntry(
  BuildContext context,
  ChatController controller, {
  bool joining = false,
  VoidCallback? onOpened,
}) => _roomDialog<void>(
  context,
  controller,
  (_) => RoomEntryDialog(
    controller: controller,
    joining: joining,
    onOpened: onOpened,
  ),
);

Future<void> showRoomDetails(
  BuildContext context,
  ChatController controller,
  ChatRoom room,
) async {
  if (controller.canUseThreadSidebar &&
      controller.selection.value?.id == room.id) {
    controller.showInspector(ConversationInspectorPage.details);
    return;
  }
  await _roomDialog<void>(
    context,
    controller,
    (_) => RoomDetailsDialog(controller: controller, room: room),
  );
}

Future<bool?> confirmLeaveRoom(
  BuildContext context,
  ChatController controller,
  ChatRoom room,
) => _roomDialog<bool>(
  context,
  controller,
  (context) => BloatDialog(
    title: Text('Leave ${room.name}?'),
    content: const Text(
      'Any unsent draft will be discarded. You may need another invitation to return to a private room.',
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Cancel'),
      ),
      BloatButton(
        onPressed: () => Navigator.pop(context, true),
        child: const Text('Leave room'),
      ),
    ],
  ),
);

Future<void> showCreateRoom(
  BuildContext context,
  ChatController controller, {
  VoidCallback? onOpened,
  bool allowSpace = true,
}) => _roomDialog<void>(
  context,
  controller,
  (_) => CreateRoomDialog(
    controller: controller,
    onOpened: onOpened,
    allowSpace: allowSpace,
  ),
);

class RoomEntryDialog extends StatefulWidget {
  const RoomEntryDialog({
    super.key,
    required this.controller,
    this.joining = false,
    this.onOpened,
  });
  final ChatController controller;
  final bool joining;
  final VoidCallback? onOpened;
  @override
  State<RoomEntryDialog> createState() => _RoomEntryDialogState();
}

class _RoomEntryDialogState extends State<RoomEntryDialog> {
  final _input = TextEditingController();
  final _form = GlobalKey<FormState>();
  bool _busy = false;
  String? _error;
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.joining) {
        await widget.controller.joinRoom(_input.text);
      } else {
        await widget.controller.startDirectMessage(_input.text);
      }
      if (mounted) {
        widget.onOpened?.call();
        // About can cover this operation while the server is responding.
        if (route?.isCurrent == true) {
          navigator.pop();
        } else if (route?.isActive == true) {
          navigator.removeRoute(route!);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not open the conversation. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: BloatDialog(
      title: Text(
        widget.joining ? 'Join a room' : 'New encrypted conversation',
      ),
      content: SizedBox(
        width: 440,
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.joining
                    ? 'Enter a room alias or ID, or paste a Matrix room link. Private rooms may require an invitation.'
                    : 'Enter a Matrix user ID or user link. An existing encrypted conversation will be opened when available.',
              ),
              const SizedBox(height: 20),
              BloatTextFormField(
                key: const ValueKey('room-target'),
                controller: _input,
                enabled: !_busy,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                label: widget.joining
                    ? 'Room alias, ID or link'
                    : 'Matrix user ID or link',
                placeholder: widget.joining
                    ? '#room:example.org'
                    : '@name:example.org',
                validator: (value) => value == null || value.trim().isEmpty
                    ? 'Enter an address.'
                    : null,
                onFieldSubmitted: (_) => _submit(),
              ),
              if (widget.joining &&
                  widget.controller.accountBackend is RoomDiscoveryBackend)
                BloatTextButton(
                  key: const ValueKey('browse-public-rooms'),
                  onPressed: _busy
                      ? null
                      : () async {
                          final navigator = Navigator.of(context);
                          final route = ModalRoute.of(context);
                          final opened = await showRoomDiscovery(
                            context,
                            controller: widget.controller,
                          );
                          if (!mounted || opened != true) return;
                          widget.onOpened?.call();
                          if (route?.isCurrent == true) {
                            navigator.pop();
                          } else if (route?.isActive == true) {
                            navigator.removeRoute(route!);
                          }
                        },
                  child: const Text('Browse public rooms…'),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      key: const ValueKey('room-entry-error'),
                      style: TextStyle(
                        color: BloatTheme.of(context).colors.error,
                      ),
                    ),
                  ),
                ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.only(top: 18),
                  child: BloatProgress(),
                ),
            ],
          ),
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        BloatButton(
          key: const ValueKey('room-submit'),
          onPressed: _busy ? null : _submit,
          child: Text(widget.joining ? 'Join room' : 'Start conversation'),
        ),
      ],
    ),
  );
}

class RoomDetailsDialog extends StatefulWidget {
  const RoomDetailsDialog({
    super.key,
    required this.controller,
    required this.room,
    this.embedded = false,
    this.mobile = false,
    this.onThreads,
    this.onMembers,
    this.onMedia,
    this.onBeginOperation,
  });
  final ChatController controller;
  final ChatRoom room;
  final bool embedded, mobile;
  final VoidCallback? onThreads, onMembers, onMedia;
  final VoidCallback Function()? onBeginOperation;
  @override
  State<RoomDetailsDialog> createState() => _RoomDetailsDialogState();
}

class _RoomDetailsDialogState extends State<RoomDetailsDialog> {
  bool _busy = false;
  String? _error;
  Future<void> _leave() async {
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    final confirmed = await confirmLeaveRoom(
      context,
      widget.controller,
      widget.room,
    );
    if (confirmed != true || !mounted) return;
    final finish = widget.onBeginOperation?.call();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.leaveRoom(widget.room);
      if (mounted && !widget.embedded) {
        if (route?.isCurrent == true) {
          navigator.pop();
        } else if (route?.isActive == true) {
          navigator.removeRoute(route!);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not leave this room. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      finish?.call();
    }
  }

  Widget _frame({required Widget content, required List<Widget> actions}) =>
      widget.embedded
      ? Column(
          children: [
            Expanded(
              child: BloatLoadingOverlay(
                loading: _busy,
                label: 'Leaving room',
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 24, 16, 16),
                  child: content,
                ),
              ),
            ),
            if (actions.any((w) => w.key == const ValueKey('leave-room')))
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: actions
                      .where((w) => w.key == const ValueKey('leave-room'))
                      .toList(),
                ),
              ),
          ],
        )
      : BloatDialog(
          title: Text(widget.room.name),
          content: BloatLoadingOverlay(
            loading: _busy,
            label: 'Leaving room',
            child: content,
          ),
          actions: actions,
        );

  Widget _navigationRow({
    required String id,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) => widget.mobile
      ? CupertinoListTile(
          key: ValueKey('room-info-$id'),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
          leading: Icon(
            icon,
            size: 20,
            color: BloatTheme.of(context).colors.accent,
          ),
          title: Text(
            title,
            style: BloatTheme.of(context).text.body.copyWith(fontSize: 16),
          ),
          trailing: const CupertinoListTileChevron(),
          onTap: _busy ? null : onTap,
        )
      : BloatListRow(
          key: ValueKey('room-info-$id'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          leading: Icon(icon, size: 20),
          title: Text(
            title,
            textAlign: TextAlign.start,
            style: BloatTheme.of(context).text.title,
          ),
          subtitle: Text(
            subtitle,
            textAlign: TextAlign.start,
            style: BloatTheme.of(context).text.small
                .copyWith(fontWeight: FontWeight.w400, height: 1.4),
          ),
          trailing: Icon(
            CupertinoIcons.chevron_right,
            size: 13,
            color: BloatTheme.of(context).colors.secondaryText,
          ),
          onTap: _busy ? null : onTap,
        );

  List<Widget> _links(BuildContext context) => [
    if (widget.onThreads != null)
      _navigationRow(
        id: 'threads',
        icon: CupertinoIcons.bubble_left_bubble_right,
        title: 'Threads',
        subtitle: 'Browse conversations in this room',
        onTap: widget.onThreads!,
      ),
    if (widget.controller.accountBackend is ConversationToolsBackend) ...[
      _navigationRow(
        id: 'notifications',
        icon: CupertinoIcons.bell,
        title: 'Room notifications',
        subtitle: 'Messages, mentions and mute',
        onTap: () => showConversationTool(
          context,
          widget.controller,
          widget.room,
          RoomTool.notifications,
        ),
      ),
      _navigationRow(
        id: 'policy',
        icon: CupertinoIcons.lock,
        title: 'Access and permissions',
        subtitle: 'Membership, history and power levels',
        onTap: () => showConversationTool(
          context,
          widget.controller,
          widget.room,
          RoomTool.policy,
        ),
      ),
    ],
    if (widget.controller.accountBackend is RoomSendRecoveryBackend &&
        !widget.room.isSpace)
      _navigationRow(
        id: 'failed-sends',
        icon: CupertinoIcons.exclamationmark_circle,
        title: 'Failed sends',
        subtitle: 'Recover a message or change waiting to send',
        onTap: () => showConversationTool(
          context,
          widget.controller,
          widget.room,
          RoomTool.failedSends,
        ),
      ),
    if (widget.controller.accountBackend is RoomPinsBackend)
      _navigationRow(
        id: 'pins',
        icon: CupertinoIcons.pin,
        title: 'Pinned messages',
        subtitle: 'Open a shared room pin',
        onTap: () => showConversationTool(
          context,
          widget.controller,
          widget.room,
          RoomTool.pins,
          onOpenedPin: () {
            if (!mounted || widget.embedded) return;
            final route = ModalRoute.of(context);
            if (route == null || route.isFirst || !route.isActive) {
              return;
            }
            final navigator = Navigator.of(context);
            if (route.isCurrent) {
              navigator.pop();
            } else {
              navigator.removeRoute(route);
            }
          },
        ),
      ),
    if (widget.controller.backend is RoomDirectoryBackend) ...[
      _navigationRow(
        id: 'members',
        icon: CupertinoIcons.person_2,
        title: widget.embedded ? 'People' : 'Members and room settings…',
        subtitle: 'Members and room settings',
        onTap:
            widget.onMembers ??
            () => _roomDialog<void>(
              context,
              widget.controller,
              (_) => RoomDirectoryDialog(
                controller: widget.controller,
                backend: widget.controller.backend as RoomDirectoryBackend,
                room: widget.room,
              ),
            ),
      ),
    ],
    if (widget.onMedia != null)
      _navigationRow(
        id: 'media',
        icon: CupertinoIcons.photo_on_rectangle,
        title: 'Shared media',
        subtitle: 'Photos, videos and files',
        onTap: widget.onMedia!,
      ),
  ];

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: widget.mobile
        ? MobileRoomDetails(
            room: widget.room,
            links: _links(context),
            busy: _busy,
            error: _error,
            onLeave: widget.controller.canManageRooms ? _leave : null,
          )
        : _desktopDetails(context),
  );

  Widget _desktopDetails(BuildContext context) => _frame(
    content: SizedBox(
      width: 440,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.embedded) ...[
              Center(
                child: Container(
                  width: 60,
                  height: 60,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: BloatTheme.of(context).colors.accent
                        .withValues(alpha: .12),
                  ),
                  child: Icon(
                    CupertinoIcons.bubble_left_bubble_right,
                    color: BloatTheme.of(context).colors.accent,
                    size: 28,
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Center(
                child: Text(
                  widget.room.name,
                  textAlign: TextAlign.center,
                  style: BloatTheme.of(context).text.heading,
                ),
              ),
              const SizedBox(height: 20),
            ],
            if (widget.room.topic.isNotEmpty) ...[
              Text(widget.room.topic),
              const SizedBox(height: 16),
            ],
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  widget.room.encrypted
                      ? CupertinoIcons.lock
                      : CupertinoIcons.lock_open,
                  size: 16,
                  color: BloatTheme.of(context).colors.secondaryText,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    widget.room.encrypted
                        ? 'This room uses end-to-end encryption.'
                        : 'This room is not end-to-end encrypted.',
                    style: BloatTheme.of(context).text.small
                        .copyWith(height: 1.5),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
            ..._links(context),
            const SizedBox(height: 24),
            Text('Room ID', style: BloatTheme.of(context).text.small),
            const SizedBox(height: 6),
            BloatSelectableText(
              widget.room.id,
              style: BloatTheme.of(context).text.small
                  .copyWith(fontSize: 11, height: 1.5),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: BloatTheme.of(context).colors.error,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      if (widget.controller.canManageRooms)
        BloatTextButton.icon(
          key: const ValueKey('leave-room'),
          onPressed: _busy ? null : _leave,
          icon: const Icon(CupertinoIcons.arrow_right_square, size: 18),
          label: const Text('Leave room'),
        ),
      BloatTextButton(
        onPressed: _busy ? null : () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
