import 'package:flutter/foundation.dart' show setEquals;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';
import '../../core/room_directory_backend.dart';
import 'room_directory_dialog.dart';

enum RoomTool { notifications, policy, pins, children, forwarding }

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
      await controller.navigateToCachedEvent(room, selected);
      onOpenedPin?.call();
    } on ChatFailure catch (error) {
      if (context.mounted) showBloatNotice(context, error.message);
    }
  }
}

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
  bool? canPin;
  NotificationOverride? notification;
  List<String> pins = const [];
  final previews = <String, Future<String?>>{};
  final children = <String>{};
  Set<String> observedChildren = {};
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

  Future<void> _setPolicy(String field, String expected, String value) =>
      _save(() async {
        await tools.changeRoomPolicy(room, field, expected, value);
        policy = null;
        permission = null;
        final current = await tools.roomPolicy(room);
        // A successful state write can arrive before the next sync echo.
        policy = current.withAccess(
          join: field == 'join' && current.join == expected ? value : null,
          history: field == 'history' && current.history == expected
              ? value
              : null,
        );
      });
  Widget _policy(ConversationPolicy p) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('Who can join · ${p.join}'),
      if (p.editJoin)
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
          if (m.eventId != null) m.eventId!: '${m.senderName} · ${m.body}',
    };
    return PopScope(
      canPop: !saving,
      child: BloatDialog(
        title: Text(switch (widget.tool) {
          RoomTool.notifications => 'Room notifications',
          RoomTool.policy => 'Access and permissions',
          RoomTool.pins => 'Pinned messages',
          RoomTool.children => 'Manage Space rooms',
          RoomTool.forwarding => 'Forward message',
        }),
        content: SizedBox(
          width: 430,
          child: SingleChildScrollView(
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
