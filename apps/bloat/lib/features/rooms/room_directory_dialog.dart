import 'dart:async';

import '../../app/loading_overlay.dart';
import '../../app/native_widgets.dart';

import '../../app/account_navigation_scope.dart';
import '../../app/glass_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/chat_backend.dart';
import '../../core/models.dart';
import '../../core/room_directory_backend.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/room_features_backend.dart';
import '../account/user_verification.dart';
import 'member_safety_dialog.dart';

class RoomDirectoryDialog extends StatefulWidget {
  const RoomDirectoryDialog({
    super.key,
    required this.backend,
    required this.room,
    this.embedded = false,
    this.inviteOnly = false,
    this.onBeginOperation,
    this.controller,
  });
  final RoomDirectoryBackend backend;
  final ChatRoom room;
  final bool embedded, inviteOnly;
  final VoidCallback Function()? onBeginOperation;
  final ChatController? controller;
  @override
  State<RoomDirectoryDialog> createState() => _RoomDirectoryDialogState();
}

class _RoomDirectoryDialogState extends State<RoomDirectoryDialog> {
  final _search = TextEditingController(),
      _name = TextEditingController(),
      _topic = TextEditingController(),
      _invite = TextEditingController();
  RoomDirectory? _directory;
  final _pageCursors = <String?>[null];
  int _page = 0;
  String? _error, _notice;
  String _savedName = '', _savedTopic = '';
  Timer? _debounce;
  int _generation = 0;
  bool _loading = true, _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load({int page = 0}) async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final backend = widget.backend;
      final value = backend is PagedRoomDirectoryBackend
          ? await (backend as PagedRoomDirectoryBackend).roomDirectoryPage(
              widget.room.id,
              query: _search.text,
              from: _pageCursors[page],
            )
          : await backend.roomDirectory(widget.room.id, query: _search.text);
      if (!mounted || generation != _generation) return;
      setState(() {
        final previous = _directory;
        if (previous?.name != value.name) {
          if (_name.text == _savedName) _name.text = value.name;
          _savedName = value.name;
        }
        if (previous?.topic != value.topic) {
          if (_topic.text == _savedTopic) _topic.text = value.topic;
          _savedTopic = value.topic;
        }
        _directory = value;
        _page = page;
        _pageCursors.removeRange(page + 1, _pageCursors.length);
        if (value.nextCursor case final cursor?) _pageCursors.add(cursor);
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not load room members. Try again.',
        );
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  /// Opens the direct conversation with [user], starting one if needed, and
  /// closes this dialog on the way there.
  Future<void> _message(ChatController controller, String user) async {
    if (_busy) return;
    final finish = widget.onBeginOperation?.call();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await controller.startDirectMessage(user, fromMembers: widget.embedded);
      if (mounted &&
          !widget.embedded &&
          ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context);
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not open a conversation with $user. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      finish?.call();
    }
  }

  /// The signed-in user of this dialog's account, whose own row has no
  /// Message button.
  String? get _ownUserId =>
      AccountNavigationScope.maybeOf(context)?.accounts
          .where((account) => identical(account.controller, widget.controller))
          .firstOrNull
          ?.userId;

  Future<void> _change(Future<void> Function() action, String notice) async {
    if (_busy) return;
    final finish = widget.onBeginOperation?.call();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
      if (mounted) setState(() => _notice = notice);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not update the room. Your input has been kept.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      finish?.call();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _generation++;
    for (final c in [_search, _name, _topic, _invite]) {
      c.dispose();
    }
    super.dispose();
  }

  Widget _setting(
    String label,
    TextEditingController controller,
    bool allowed,
    bool changed,
    Future<void> Function() save, {
    int maxLines = 1,
  }) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: BloatTextField(
            key: ValueKey('room-${label.toLowerCase()}'),
            controller: controller,
            readOnly: !allowed || _busy,
            maxLines: maxLines,
            onChanged: (_) => setState(() {}),
            label: label,
            helper: allowed
                ? null
                : 'You do not have permission to change this.',
          ),
        ),
        if (allowed) ...[
          const SizedBox(width: 8),
          BloatTextButton(
            key: ValueKey('save-room-${label.toLowerCase()}'),
            onPressed: _busy || !changed ? null : save,
            child: const Text('Save'),
          ),
        ],
      ],
    ),
  );

  Widget _inviteField(RoomDirectory value) => value.canInvite
      ? Row(
          children: [
            Expanded(
              child: BloatTextField(
                key: const ValueKey('invite-member'),
                controller: _invite,
                autofocus: widget.inviteOnly,
                enabled: !_busy,
                label: 'Invite a person',
                placeholder: '@name:example.org',
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(width: 8),
            BloatButton(
              key: const ValueKey('invite-member-submit'),
              onPressed: _busy || _invite.text.trim().isEmpty
                  ? null
                  : () => _change(() async {
                      await widget.backend.inviteRoomMember(
                        widget.room.id,
                        _invite.text.trim(),
                      );
                      if (mounted) _invite.clear();
                    }, 'Invitation sent.'),
              child: const Text('Invite'),
            ),
          ],
        )
      : const Text('You do not have permission to invite people.');

  Widget _frame({required Widget content, required List<Widget> actions}) =>
      widget.embedded
      ? BloatLoadingOverlay(
          loading: _loading || _busy,
          label: _busy ? 'Saving room changes' : 'Loading room members',
          child: Padding(padding: const EdgeInsets.all(12), child: content),
        )
      : BloatDialog(
          title: Text(
            widget.inviteOnly
                ? 'Invite people to ${widget.room.name}'
                : 'Members and room settings',
          ),
          content: BloatLoadingOverlay(
            loading: _loading || _busy,
            label: _busy ? 'Saving room changes' : 'Loading room members',
            child: content,
          ),
          actions: actions,
        );

  @override
  Widget build(BuildContext context) {
    final value = _directory;
    final safety = widget.controller?.accountBackend ?? widget.backend;
    return PopScope(
      canPop: !_busy,
      child: _frame(
        content: SizedBox(
          width: 540,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .68,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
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
                  if (_notice != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Semantics(liveRegion: true, child: Text(_notice!)),
                    ),
                  if (widget.inviteOnly) ...[
                    if (value != null) _inviteField(value),
                    if (!_loading && value == null)
                      BloatTextButton(
                        onPressed: _load,
                        child: const Text('Retry'),
                      ),
                  ] else ...[
                    Row(
                      children: [
                        Expanded(
                          child: BloatTextField(
                            key: const ValueKey('member-search'),
                            controller: _search,
                            enabled: !_busy,
                            autofocus: true,
                            placeholder: 'Find a member by name or Matrix ID',
                            onChanged: (_) {
                              _debounce?.cancel();
                              _generation++;
                              // Existing page cursors belong to the old query.
                              setState(() {
                                _loading = true;
                                _page = 0;
                                _pageCursors
                                  ..clear()
                                  ..add(null);
                              });
                              _debounce = Timer(
                                const Duration(milliseconds: 200),
                                _load,
                              );
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        BloatTextButton(
                          onPressed: _loading || _busy ? null : _load,
                          child: const Text('Refresh'),
                        ),
                      ],
                    ),
                    if (value != null) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '${value.total} members · ${value.matched} matching${_pageCursors.length > 1 ? ' · page ${_page + 1}' : ''}',
                          style: BloatTheme.of(context).text.small,
                        ),
                      ),
                      SizedBox(
                        height: 200,
                        child: ListView.builder(
                          itemCount: value.members.length,
                          itemBuilder: (context, index) {
                            final person = value.members[index];
                            final accountBackend =
                                widget.controller?.accountBackend ??
                                (widget.backend is ChatBackend
                                    ? widget.backend as ChatBackend
                                    : null);
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '${person.name}${person.membership == 'invite'
                                              ? ' · Invited'
                                              : person.membership == 'ban'
                                              ? ' · Banned'
                                              : ''}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        BloatSelectableText(
                                          person.id,
                                          style: BloatTheme.of(context)
                                              .text
                                              .small,
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (widget.controller case final controller?
                                      when person.membership == 'join' &&
                                          controller.canManageRooms &&
                                          person.id != _ownUserId)
                                    BloatTextButton(
                                      key: ValueKey('message-${person.id}'),
                                      onPressed: _busy
                                          ? null
                                          : () =>
                                                _message(controller, person.id),
                                      child: const Text('Message'),
                                    ),
                                  if (person.membership == 'join' &&
                                      canVerifyUser(accountBackend, person.id))
                                    BloatTextButton(
                                      onPressed: () => showUserVerification(
                                        context,
                                        backend: accountBackend!,
                                        userId: person.id,
                                        controller: widget.controller,
                                      ),
                                      child: const Text('Verify user…'),
                                    ),
                                  if (safety is RoomAdministrationBackend)
                                    BloatIconButton(
                                      tooltip: 'Actions for ${person.id}',
                                      onPressed: _busy
                                          ? null
                                          : () async {
                                              await showMemberSafety(
                                                context,
                                                onIgnoreChanged: widget
                                                    .controller
                                                    ?.invalidateConversationCache,
                                                backend: safety,
                                                roomId: widget.room.id,
                                                userId: person.id,
                                              );
                                              if (mounted) await _load();
                                            },
                                      icon: const Icon(
                                        CupertinoIcons.ellipsis,
                                        size: 18,
                                      ),
                                    ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                      if (_pageCursors.length > 1)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            BloatTextButton(
                              onPressed: _loading || _busy || _page == 0
                                  ? null
                                  : () => _load(page: _page - 1),
                              child: const Text('Previous'),
                            ),
                            BloatTextButton(
                              onPressed:
                                  _loading ||
                                      _busy ||
                                      _page + 1 >= _pageCursors.length
                                  ? null
                                  : () => _load(page: _page + 1),
                              child: const Text('Next'),
                            ),
                          ],
                        ),
                      const BloatDivider(),
                      if (safety is RoomAdministrationBackend)
                        BloatTextButton(
                          onPressed: _busy
                              ? null
                              : () => showIgnoredUsers(context, safety),
                          child: const Text('Manage ignored users…'),
                        ),
                      _setting(
                        'Name',
                        _name,
                        value.canSetName,
                        _name.text.trim().isNotEmpty &&
                            _name.text != _savedName,
                        () => _change(() async {
                          final text = _name.text;
                          await widget.backend.setRoomName(
                            widget.room.id,
                            text,
                          );
                          _savedName = text;
                        }, 'Room name saved.'),
                      ),
                      _setting(
                        'Topic',
                        _topic,
                        value.canSetTopic,
                        _topic.text != _savedTopic,
                        () => _change(() async {
                          final text = _topic.text;
                          await widget.backend.setRoomTopic(
                            widget.room.id,
                            text,
                          );
                          _savedTopic = text;
                        }, 'Room topic saved.'),
                        maxLines: 3,
                      ),
                      const SizedBox(height: 16),
                      _inviteField(value),
                    ],
                  ],
                ],
              ),
            ),
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }
}

class CreateRoomDialog extends StatefulWidget {
  const CreateRoomDialog({
    super.key,
    required this.controller,
    this.onOpened,
    this.allowSpace = true,
  });
  final bool allowSpace;
  final ChatController controller;
  final VoidCallback? onOpened;
  @override
  State<CreateRoomDialog> createState() => _CreateRoomDialogState();
}

class _CreateRoomDialogState extends State<CreateRoomDialog> {
  final _name = TextEditingController(), _topic = TextEditingController();
  final _alias = TextEditingController();
  bool _busy = false, _public = false, _space = false, _encrypted = true;
  bool get _options =>
      widget.controller.accountBackend is ConversationToolsBackend;
  String? _error;
  @override
  void dispose() {
    _alias.dispose();
    _name.dispose();
    _topic.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    if (_busy || _name.text.trim().isEmpty) return;
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_options) {
        await widget.controller.createConversation(
          _name.text,
          _topic.text,
          public: _public,
          space: _space,
          encrypted: _encrypted,
          alias: _alias.text,
        );
      } else {
        await widget.controller.createPrivateRoom(_name.text, _topic.text);
      }
      if (mounted) {
        widget.onOpened?.call();
        // Close this successful form without dismissing a newer About route.
        if (route?.isCurrent == true) {
          navigator.pop();
        } else if (route?.isActive == true) {
          navigator.removeRoute(route!);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure ? error.message : 'Could not create the room. Check your room list before retrying.',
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
        _options
            ? (_space ? 'Create a Space' : 'Create a room')
            : 'Create an encrypted room',
      ),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_options) ...[
                if (widget.allowSpace)
                  BloatSwitchTile(
                    dense: true,
                    title: const Text('Create a Space'),
                    value: _space,
                    onChanged: _busy ? null : (v) => setState(() => _space = v),
                  ),
                BloatSwitchTile(
                  dense: true,
                  title: const Text('Public and listed in the room directory'),
                  value: _public,
                  onChanged: _busy ? null : (v) => setState(() => _public = v),
                ),
                if (!_space)
                  BloatSwitchTile(
                    dense: true,
                    title: const Text('End-to-end encryption'),
                    value: _encrypted,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => _encrypted = v),
                  ),
                BloatTextField(
                  controller: _alias,
                  enabled: !_busy,
                  label: 'Local room address (optional)',
                ),
              ] else
                const Text(
                  'The room is private and end-to-end encrypted. Invite people from room details after creating it.',
                ),
              const SizedBox(height: 16),
              BloatTextField(
                key: const ValueKey('create-room-name'),
                controller: _name,
                enabled: !_busy,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                label: 'Room name',
              ),
              const SizedBox(height: 12),
              BloatTextField(
                key: const ValueKey('create-room-topic'),
                controller: _topic,
                enabled: !_busy,
                maxLines: 3,
                label: 'Topic (optional)',
              ),
              if (_busy) const BloatProgress(),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Semantics(liveRegion: true, child: Text(_error!)),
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
          key: const ValueKey('create-room-submit'),
          onPressed: _busy || _name.text.trim().isEmpty ? null : _create,
          child: Text(_space ? 'Create Space' : 'Create room'),
        ),
      ],
    ),
  );
}
