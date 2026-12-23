import 'package:flutter/foundation.dart' show setEquals;

import '../../app/account_navigation_scope.dart';
import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';
import '../../core/room_directory_backend.dart';
import 'room_directory_dialog.dart';

enum RoomTool { notifications, policy, pins, children, forwarding, failedSends }

Future<T?> conversationToolDialog<T>(
  BuildContext context,
  ChatController controller,
  WidgetBuilder builder,
) async {
  final restore = controller.obscureConversation();
  try {
    return await showBloatDialog<T>(context: context, builder: builder);
  } finally {
    restore();
  }
}

Future<void> showConversationTool(
  BuildContext context,
  ChatController controller,
  ChatRoom room,
  RoomTool tool, {
  ChatMessage? message,
  VoidCallback? onOpenedPin,
}) async {
  final navigation = AccountNavigationScope.maybeOf(context);
  final selected = await conversationToolDialog<String>(
    context,
    controller,
    (_) => _ConversationTools(
      controller: controller,
      room: room,
      tool: tool,
      message: message,
    ),
  );
  if (selected != null && tool == RoomTool.pins) {
    try {
      // Room details can belong to a hidden account. Only navigation reveals
      // that account; its controller alone would move out of sight.
      final owner = navigation?.accounts
          .where(
            (account) =>
                !account.removing &&
                identical(
                  account.controller?.accountBackend,
                  controller.accountBackend,
                ),
          )
          .firstOrNull;
      if (owner != null && owner.id != navigation!.activeAccountId) {
        await navigation.openRoom((
          accountId: owner.id,
          roomId: room.id,
        ), eventId: selected);
      } else {
        await controller.navigateToCachedEvent(room, selected);
      }
      onOpenedPin?.call();
    } on ChatFailure catch (error) {
      if (context.mounted) showBloatNotice(context, error.message);
    }
  }
}

String _waitingLabel(int count) =>
    count == 1 ? '1 later send is waiting.' : '$count later sends are waiting.';

String _sendTime(int? milliseconds) {
  if (milliseconds == null) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(milliseconds);
  String pad(int v) => v.toString().padLeft(2, '0');
  return '${time.year}-${pad(time.month)}-${pad(time.day)} ${pad(time.hour)}:${pad(time.minute)}';
}

/// Account and thread views share the same per-room queue.
class SendQueueBanner extends StatelessWidget {
  const SendQueueBanner({
    super.key,
    required this.controller,
    required this.room,
  });
  final ChatController controller;
  final ChatRoom room;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller.sendIssues,
    builder: (context, issues, _) {
      final issue = issues[room.id];
      if (issue == null || !issue.failed) return const SizedBox.shrink();
      final colors = BloatTheme.of(context).colors;
      final label = 'Sending blocked · Failed ${issue.kind}';
      final waiting = issue.waitingCount > 0
          ? _waitingLabel(issue.waitingCount)
          : 'New sends will wait.';
      return Semantics(
        liveRegion: true,
        child: ColoredBox(
          color: colors.error.withValues(alpha: .09),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              children: [
                Icon(
                  CupertinoIcons.exclamationmark_triangle_fill,
                  color: colors.error,
                  size: 17,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '$label\n$waiting',
                    style: TextStyle(color: colors.text, fontSize: 13),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                BloatTextButton(
                  key: ValueKey('review-queue-${room.id}'),
                  onPressed: () => showConversationTool(
                    context,
                    controller,
                    room,
                    RoomTool.failedSends,
                  ),
                  child: const Text('Review'),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// The timeline can report a failure before the room-list stream catches up.
/// Read the SDK queue for every shortcut. The native operation also checks it
/// under the room lock in case the state changes during this lookup.
Future<void> withSendReview(
  BuildContext context,
  ChatController controller,
  String roomId,
  Future<void> Function() whenUnblocked, {
  String? cancelTransaction,
}) async {
  final backend = controller.accountBackend;
  if (backend is! RoomSendRecoveryBackend) return whenUnblocked();
  final issue = await (backend as RoomSendRecoveryBackend).failedRoomSend(
    roomId,
  );
  if (!context.mounted) return;
  if (issue == null) return whenUnblocked();
  if (cancelTransaction != null && cancelTransaction != issue.transactionId) {
    final applied = await controller.recoverRoomSend(
      roomId,
      issue,
      SendRecoveryAction.cancelWaiting,
      waitingId: cancelTransaction,
    );
    if (applied || !context.mounted) return;
  }
  if (ModalRoute.of(context)?.isCurrent == false) return;
  final room = controller.rooms.value.where((r) => r.id == roomId).firstOrNull;
  if (room == null) {
    throw const ChatFailure('This room is no longer available.');
  }
  await showConversationTool(context, controller, room, RoomTool.failedSends);
}

Future<void> recoverMessageFromShortcut(
  BuildContext context,
  ChatController controller,
  String room,
  String transaction, {
  required bool retry,
}) => withSendReview(
  context,
  controller,
  room,
  () => retry
      ? controller.retryMessage(room, transaction)
      : controller.cancelMessage(room, transaction),
  cancelTransaction: retry ? null : transaction,
);

class _ConversationTools extends StatefulWidget {
  const _ConversationTools({
    required this.controller,
    required this.room,
    required this.tool,
    this.message,
  });
  final ChatController controller;
  final ChatRoom room;
  final RoomTool tool;
  final ChatMessage? message;
  @override
  State<_ConversationTools> createState() => _ConversationToolsState();
}

class _ConversationToolsState extends State<_ConversationTools> {
  ConversationToolsBackend get tools =>
      widget.controller.accountBackend as ConversationToolsBackend;
  RoomPinsBackend get pinTools =>
      widget.controller.accountBackend as RoomPinsBackend;
  String get room => widget.room.id;
  bool loading = true, saving = false, pinsLoaded = false;
  bool get busy => loading || saving;
  bool get roomPicker =>
      widget.tool == RoomTool.children || widget.tool == RoomTool.forwarding;
  String? error, chosen, permission;
  String query = '';
  ConversationPolicy? policy;
  PendingChange? failedSend;
  RoomSendRecoveryBackend get recovery =>
      widget.controller.accountBackend as RoomSendRecoveryBackend;
  bool? canPin;
  NotificationOverride? notification;
  List<String> pins = const [];
  final previews = <String, Future<String?>>{};
  final children = <String>{};
  Set<String> observedChildren = {};
  final accessRoom = TextEditingController();
  bool editingAccess = false;
  final level = TextEditingController();
  @override
  void initState() {
    super.initState();
    if (roomPicker) widget.controller.rooms.addListener(_roomsChanged);
    _load();
  }

  @override
  void dispose() {
    if (roomPicker) widget.controller.rooms.removeListener(_roomsChanged);
    accessRoom.dispose();
    level.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      switch (widget.tool) {
        case RoomTool.notifications:
          notification = await tools.notificationOverride(room);
        case RoomTool.policy:
          policy = await tools.roomPolicy(room);
        case RoomTool.failedSends:
          failedSend = await recovery.failedRoomSend(room);
        case RoomTool.pins:
          canPin = null;
          previews.clear();
          pins = await pinTools.pinnedMessages(room);
          pinsLoaded = true;
          canPin = await pinTools.canPinMessages(room);
        case RoomTool.children:
          policy = await tools.roomPolicy(room);
          final current = widget.controller.rooms.value
              .where((r) => r.id == room)
              .firstOrNull;
          observedChildren = (current ?? widget.room).spaceChildren.toSet();
          children
            ..clear()
            ..addAll(observedChildren);
        case RoomTool.forwarding:
          break;
      }
    } catch (e) {
      error = _errorText(e);
    }
    if (mounted) setState(() => loading = false);
  }

  String _errorText(Object e) => e is ChatFailure
      ? e.message
      : 'Could not complete this room action. Try again.';
  Future<void> _save(
    Future<void> Function() action, {
    bool close = false,
  }) async {
    if (busy) return;
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await action();
      if (mounted && close) {
        if (route?.isCurrent == true) {
          navigator.pop();
        } else if (route?.isActive == true) {
          navigator.removeRoute(route!);
        }
      }
    } catch (e) {
      if (mounted) setState(() => error = _errorText(e));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget _button(String label, VoidCallback? action) => BloatTextButton(
    onPressed: busy ? null : action,
    child: Align(alignment: Alignment.centerLeft, child: Text(label)),
  );

  void _queueChanged() => showBloatNotice(
    context,
    'The queue changed. Review it again before continuing.',
  );

  Future<void> _reviewPage(PendingChange entry, int offset) => _save(() async {
    final page = await recovery.failedRoomSend(room, offset: offset);
    if (!mounted) return;
    if (page == null || page.reviewToken != entry.reviewToken) {
      await _load();
      if (mounted) _queueChanged();
      return;
    }
    setState(() => failedSend = page);
  });

  Future<void> _applyRecovery(
    PendingChange entry,
    SendRecoveryAction action, {
    String? waitingId,
  }) => _save(() async {
    final applied = await widget.controller.recoverRoomSend(
      room,
      entry,
      action,
      waitingId: waitingId,
    );
    if (!mounted) return;
    if (applied && waitingId != null && entry.waitingOffset > 0) {
      final page = await recovery.failedRoomSend(
        room,
        offset: entry.waitingOffset,
      );
      if (mounted) setState(() => failedSend = page);
    } else {
      await _load();
    }
    if (!applied && mounted) _queueChanged();
  });

  Widget _queuePages(PendingChange entry) {
    final first = entry.waitingOffset;
    final last = first + entry.waiting.length;
    final range = entry.waiting.length == 1 ? '$last' : '${first + 1}–$last';
    return Wrap(
      spacing: 10,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (first > 0)
          BloatTextButton(
            onPressed: busy
                ? null
                : () => _reviewPage(entry, (first - 50).clamp(0, first)),
            child: const Text('Previous'),
          ),
        Text('$range of ${entry.waitingCount} waiting sends'),
        if (last < entry.waitingCount)
          BloatTextButton(
            onPressed: busy ? null : () => _reviewPage(entry, last),
            child: const Text('Next'),
          ),
      ],
    );
  }

  Future<void> _cancelWaiting(PendingChange entry, WaitingSend item) async {
    final cancel = await showBloatDialog<bool>(
      context: context,
      builder: (context) => BloatDialog(
        title: Text('Cancel queued ${item.kind}?'),
        content: Text(
          item.preview.isEmpty ? 'This item will not be sent.' : item.preview,
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep'),
          ),
          BloatButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Cancel send'),
          ),
        ],
      ),
    );
    if (!mounted || cancel != true) return;
    await _applyRecovery(
      entry,
      SendRecoveryAction.cancelWaiting,
      waitingId: item.transactionId,
    );
  }

  Future<void> _recoverSend(PendingChange entry, {required bool retry}) async {
    if (!retry || entry.waitingCount > 0) {
      final proceed = await showBloatDialog<bool>(
        context: context,
        builder: (context) => BloatDialog(
          title: Text('${retry ? 'Retry' : 'Discard'} failed ${entry.kind}?'),
          content: Text(
            [
              if (!retry)
                'This removes the unsent ${entry.kind} from ${widget.room.name}.',
              if (entry.waitingCount > 0)
                '${_waitingLabel(entry.waitingCount)} Once the blockage clears, Bloat will send them automatically. Review any duplicates first.',
            ].join('\n\n'),
          ),
          actions: [
            BloatTextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(retry ? 'Back' : 'Keep'),
            ),
            BloatButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(retry ? 'Retry' : 'Discard'),
            ),
          ],
        ),
      );
      if (proceed != true || !mounted) return;
    }
    await _applyRecovery(
      entry,
      retry ? SendRecoveryAction.retry : SendRecoveryAction.discard,
    );
  }

  Widget _selected(String label, bool selected, VoidCallback? action) =>
      _button('${selected ? "✓  " : ""}$label', action);
  bool _matches(ChatRoom item) =>
      item.id != room &&
      (widget.tool == RoomTool.children || !item.isSpace) &&
      (item.name.toLowerCase().contains(query) ||
          item.id.toLowerCase().contains(query));

  void _roomsChanged() {
    final rooms = widget.controller.rooms.value;
    setState(() {
      if (!rooms.any((item) => item.id == chosen && _matches(item))) {
        chosen = null;
      }
      if (widget.tool != RoomTool.children) return;
      final next =
          rooms
              .where((item) => item.id == room)
              .firstOrNull
              ?.spaceChildren
              .toSet() ??
          <String>{};
      if (!setEquals(next, observedChildren)) {
        // Apply sync's changes without reverting a separate acknowledged edit
        // that has not appeared in a sync snapshot yet.
        children.removeAll(observedChildren.difference(next));
        children.addAll(next.difference(observedChildren));
        observedChildren = next;
      }
    });
  }

  Widget _rooms() {
    final rooms = widget.controller.rooms.value;
    final candidates = widget.tool == RoomTool.children
        ? {
            for (final id in children) id: ChatRoom(id: id, name: id),
            for (final item in rooms) item.id: item,
          }.values
        : rooms;
    final options = candidates.where(_matches).toList();
    final destination = options.where((item) => item.id == chosen).firstOrNull;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        BloatTextField(
          label: 'Find a room',
          onChanged: (value) => setState(() {
            query = value.trim().toLowerCase();
            if (!rooms.any((item) => item.id == chosen && _matches(item))) {
              chosen = null;
            }
          }),
        ),
        SizedBox(
          height: 220,
          child: ListView.builder(
            itemCount: options.length,
            itemBuilder: (_, index) {
              final item = options[index];
              return _selected(
                '${item.name} · ${item.id}',
                widget.tool == RoomTool.children
                    ? children.contains(item.id)
                    : chosen == item.id,
                widget.tool == RoomTool.children
                    ? (policy?.manageChildren == true
                          ? () => _save(() async {
                              final add = !children.contains(item.id);
                              await tools.setSpaceChild(room, item.id, add);
                              if (add) {
                                children.add(item.id);
                              } else {
                                children.remove(item.id);
                              }
                            })
                          : null)
                    : () => setState(() => chosen = item.id),
              );
            },
          ),
        ),
        if (options.isEmpty) const Text('No matching rooms.'),
        if (widget.tool == RoomTool.forwarding && destination != null)
          Text(
            destination.encrypted
                ? 'The copy will be encrypted in the destination room.'
                : 'The destination room is unencrypted. Anyone with access there can read the copy.',
          ),
      ],
    );
  }

  Future<void> _setPolicy(String field, String expected, String value) async {
    final confirmed = await showBloatDialog<bool>(
      context: context,
      builder: (context) => BloatDialog(
        title: Text(switch (field) {
          'join' => 'Change who can join?',
          'restrict_to_room' => 'Restrict who can join?',
          'add_allowed_room' => 'Allow members of this room to join?',
          'remove_allowed_room' => 'Remove this room from the access list?',
          'history' => 'Change history visibility?',
          _ =>
            'Change required power level for “${RoomPermission.values.byName(field).label}”?',
        }),
        content: Text(switch (field) {
          'restrict_to_room' =>
            'Members of $value will be allowed to join. Other users will need an invitation.',
          'add_allowed_room' => 'Members of $value will be allowed to join.',
          'remove_allowed_room' =>
            'Membership in $value will no longer grant access. Existing members will stay in this room.',
          _ =>
            'Change from ${expected.replaceAll('_', ' ')} to ${value.replaceAll('_', ' ')} for this room?',
        }),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          BloatTextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Change'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _save(() async {
      await tools.changeRoomPolicy(room, field, expected, value);
      policy = null;
      permission = null;
      editingAccess = false;
      accessRoom.clear();
      final current = await tools.roomPolicy(room);
      // A successful state write can arrive before the next sync echo.
      policy = current.withAccess(
        join: field == 'join' && current.join == expected ? value : null,
        history: field == 'history' && current.history == expected
            ? value
            : null,
      );
    });
  }

  Widget _policy(ConversationPolicy p) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('Who can join · ${p.join}'),
      if (const ['restricted', 'knock_restricted'].contains(p.join))
        for (final id in p.allowedRooms)
          Row(
            children: [
              Expanded(child: Text(id)),
              if (p.editJoin)
                _button(
                  'Remove',
                  () => _setPolicy('remove_allowed_room', p.join, id),
                ),
            ],
          ),
      if (p.editJoin && const ['invite', 'knock', 'public'].contains(p.join))
        Wrap(
          children: [
            for (final v in ['invite', 'knock', 'public'])
              _selected(
                v,
                v == p.join,
                v == p.join ? null : () => _setPolicy('join', p.join, v),
              ),
          ],
        ),
      if (p.editJoin &&
          const [
            'invite',
            'knock',
            'public',
            'restricted',
            'knock_restricted',
          ].contains(p.join))
        if (editingAccess) ...[
          BloatTextField(
            controller: accessRoom,
            label: 'Allowed room ID',
            onChanged: (_) => setState(() {}),
          ),
          _button(
            'Save access rule',
            accessRoom.text.trim().startsWith('!')
                ? () => _setPolicy(
                    p.join.endsWith('restricted')
                        ? 'add_allowed_room'
                        : 'restrict_to_room',
                    p.join,
                    accessRoom.text.trim(),
                  )
                : null,
          ),
          _button(
            'Cancel',
            () => setState(() {
              editingAccess = false;
              accessRoom.clear();
            }),
          ),
        ] else
          _button(
            p.join.endsWith('restricted')
                ? 'Add allowed room…'
                : 'Restrict to members of a room…',
            () => setState(() => editingAccess = true),
          ),
      const SizedBox(height: 12),
      Text('History visibility · ${p.history}'),
      if (p.editHistory)
        Wrap(
          children: [
            for (final v in ['joined', 'invited', 'shared', 'world_readable'])
              _selected(
                v.replaceAll('_', ' '),
                v == p.history,
                v == p.history
                    ? null
                    : () => _setPolicy('history', p.history, v),
              ),
          ],
        ),
      const SizedBox(height: 12),
      const Text('Power level required'),
      for (final entry in p.levels.entries) ...[
        _button(
          '${entry.key.label} · ${entry.value}',
          p.editLevels
              ? () {
                  setState(() {
                    permission = entry.key.name;
                    level.text = entry.value.toString();
                  });
                }
              : null,
        ),
        if (permission == entry.key.name) ...[
          BloatTextField(
            controller: level,
            label: '${entry.key.label} (0–100)',
            onChanged: (_) => setState(() {}),
          ),
          _button('Save permission', switch (int.tryParse(level.text.trim())) {
            final n? when n >= 0 && n <= 100 && n != entry.value =>
              () => _setPolicy(
                entry.key.name,
                entry.value.toString(),
                n.toString(),
              ),
            _ => null,
          }),
        ],
      ],
    ],
  );

  @override
  Widget build(BuildContext context) {
    final target = widget.message?.eventId;
    final destination = chosen;
    final labels = {
      if (widget.tool == RoomTool.pins)
        for (final m in widget.controller.timeline.value.messages)
          if (m.eventId != null)
            m.eventId!: '${m.senderName} · ${m.previewBody}',
    };
    return PopScope(
      canPop: !saving,
      child: BloatDialog(
        title: Text(switch (widget.tool) {
          RoomTool.notifications => 'Room notifications',
          RoomTool.policy => 'Access and permissions',
          RoomTool.pins => 'Pinned messages',
          RoomTool.failedSends => 'Failed sends',
          RoomTool.children => 'Manage Space rooms',
          RoomTool.forwarding => 'Forward message',
        }),
        content: SizedBox(
          width: 430,
          child: SingleChildScrollView(
            key: widget.tool == RoomTool.failedSends
                ? ValueKey(failedSend?.waitingOffset)
                : null,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(widget.room.name),
                if (busy) const CupertinoActivityIndicator(),
                if (error != null) ...[
                  Text(error!),
                  _button('Refresh', () {
                    setState(() {
                      loading = true;
                      error = null;
                    });
                    _load();
                  }),
                ],
                if (widget.tool == RoomTool.notifications &&
                    notification != null)
                  for (final mode in NotificationOverride.values)
                    _selected(
                      mode.label,
                      notification == mode,
                      () => _save(
                        () => widget.controller.changeRoomNotifications(
                          room,
                          mode,
                        ),
                        close: true,
                      ),
                    ),
                if (widget.tool == RoomTool.policy && policy != null)
                  _policy(policy!),
                if (widget.tool == RoomTool.failedSends &&
                    !loading &&
                    error == null)
                  if (failedSend case final entry?) ...[
                    Text(
                      'Failed ${entry.kind}${entry.createdAtMs == null ? '' : ' · ${_sendTime(entry.createdAtMs)}'}',
                      style: BloatTheme.of(context).text.title,
                    ),
                    if (entry.reason case final reason?) Text(reason),
                    if (entry.waitingCount > 0) ...[
                      const SizedBox(height: 10),
                      Text(_waitingLabel(entry.waitingCount)),
                      const Text(
                        'These will send automatically when the blockage clears. Cancel any duplicates first.',
                      ),
                      for (final item in entry.waiting)
                        Padding(
                          key: ValueKey('queued-${item.transactionId}'),
                          padding: const EdgeInsets.only(top: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.createdAtMs == null
                                    ? item.kind
                                    : '${item.kind} · ${_sendTime(item.createdAtMs)}',
                              ),
                              if (item.preview.isNotEmpty)
                                Text(
                                  item.preview,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              _button(
                                'Cancel queued ${item.kind}…',
                                () => _cancelWaiting(entry, item),
                              ),
                            ],
                          ),
                        ),
                      if (entry.waiting.length < entry.waitingCount)
                        _queuePages(entry),
                    ],
                    const SizedBox(height: 8),
                    if (entry.canRetry)
                      _button(
                        'Retry ${entry.kind}',
                        () => _recoverSend(entry, retry: true),
                      ),
                    _button(
                      'Discard ${entry.kind}…',
                      () => _recoverSend(entry, retry: false),
                    ),
                  ] else
                    const Text('There are no failed sends in this room.'),
                if (widget.tool == RoomTool.pins && pinsLoaded) ...[
                  if (target != null && canPin == false)
                    const Text(
                      'You need pin permission to change this room’s pins.',
                    ),
                  if (target != null && canPin == true)
                    _button(
                      pins.contains(target)
                          ? 'Unpin this message'
                          : 'Pin this message',
                      () => _save(
                        () => pinTools.setMessagePin(
                          room,
                          target,
                          !pins.contains(target),
                        ),
                        close: true,
                      ),
                    ),
                  if (pins.isEmpty) const Text('No pinned messages.'),
                  SizedBox(
                    height: pins.length.clamp(0, 5) * 52.0,
                    child: ListView.builder(
                      itemCount: pins.length,
                      itemBuilder: (_, i) {
                        final event = pins[i];
                        return Row(
                          key: ValueKey(event),
                          children: [
                            Expanded(
                              child: BloatTextButton(
                                onPressed: busy
                                    ? null
                                    : () => Navigator.pop(context, event),
                                child: labels.containsKey(event)
                                    ? Text(
                                        labels[event]!,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      )
                                    : FutureBuilder<String?>(
                                        future: previews.putIfAbsent(
                                          event,
                                          () => pinTools.messagePreview(
                                            room,
                                            event,
                                          ),
                                        ),
                                        builder: (_, snapshot) => Text(
                                          snapshot.data ??
                                              (snapshot.connectionState ==
                                                      ConnectionState.done
                                                  ? 'Pinned message unavailable'
                                                  : 'Loading message…'),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                              ),
                            ),
                            if (canPin == true)
                              BloatIconButton(
                                tooltip: 'Unpin',
                                icon: const Icon(CupertinoIcons.pin_slash),
                                onPressed: busy
                                    ? null
                                    : () => _save(() async {
                                        await pinTools.setMessagePin(
                                          room,
                                          event,
                                          false,
                                        );
                                        // Keep the acknowledged removal if sync still lists it.
                                        pins = [...pins]..remove(event);
                                        pins = (await pinTools.pinnedMessages(
                                          room,
                                        )).where((id) => id != event).toList();
                                      }),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
                if (widget.tool == RoomTool.forwarding ||
                    widget.tool == RoomTool.children && policy != null)
                  _rooms(),
                if (widget.tool == RoomTool.children &&
                    widget.controller.accountBackend is RoomDirectoryBackend)
                  _button(
                    'Members and invitations',
                    () => conversationToolDialog<void>(
                      context,
                      widget.controller,
                      (_) => RoomDirectoryDialog(
                        backend:
                            widget.controller.accountBackend
                                as RoomDirectoryBackend,
                        room: widget.room,
                        controller: widget.controller,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: saving ? null : () => Navigator.pop(context),
            child: const Text('Close'),
          ),
          if (widget.tool == RoomTool.forwarding)
            BloatButton(
              onPressed: destination == null || busy
                  ? null
                  : () => _save(
                      () => widget.controller.forwardMessage(
                        room,
                        widget.message!,
                        destination,
                      ),
                      close: true,
                    ),
              child: const Text('Forward'),
            ),
        ],
      ),
    );
  }
}
