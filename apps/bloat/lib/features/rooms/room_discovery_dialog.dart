import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/room_features_backend.dart';

Future<bool?> showRoomDiscovery(
  BuildContext context, {
  required ChatController controller,
  String? spaceId,
  String? spaceName,
}) async {
  final source = controller.accountBackend;
  if (source is! RoomDiscoveryBackend) return false;
  final reveal = controller.obscureConversation();
  try {
    return await showBloatDialog<bool>(
      context: context,
      builder: (_) => RoomDiscoveryDialog(
        backend: source as RoomDiscoveryBackend,
        controller: controller,
        spaceId: spaceId,
        spaceName: spaceName,
      ),
    );
  } finally {
    reveal();
  }
}

class RoomDiscoveryDialog extends StatefulWidget {
  const RoomDiscoveryDialog({
    super.key,
    required this.backend,
    required this.controller,
    this.spaceId,
    this.spaceName,
  });
  final RoomDiscoveryBackend backend;
  final ChatController controller;
  final String? spaceId, spaceName;
  @override
  State<RoomDiscoveryDialog> createState() => _RoomDiscoveryDialogState();
}

typedef _DirectoryRequest = ({
  String query,
  String server,
  String? from,
  bool reset,
  bool back,
});

String _accessLabel(String rule) => switch (rule) {
  'public' => 'Public',
  'invite' => 'Invitation only',
  'knock' => 'Approval required',
  'restricted' => 'Restricted access',
  'knock_restricted' => 'Restricted access · approval allowed',
  'private' => 'Private',
  _ => 'Access set by the room',
};

class _RoomDiscoveryDialogState extends State<RoomDiscoveryDialog> {
  final _query = TextEditingController(), _server = TextEditingController();
  final _previous = <String?>[];
  final _joined = <String>{};
  RoomDiscoveryPage? _page;
  String? _cursor, _error, _joining;
  String _submittedQuery = '', _submittedServer = '';
  _DirectoryRequest? _failedRequest;
  DiscoveredRoom? _failedJoin;
  bool _loading = true;
  int _generation = 0, _pageNumber = 1;

  @override
  void initState() {
    super.initState();
    unawaited(_load(reset: true));
  }

  @override
  void dispose() {
    _generation++;
    _query.dispose();
    _server.dispose();
    super.dispose();
  }

  Future<void> _load({
    String? from,
    bool reset = false,
    bool back = false,
    _DirectoryRequest? retry,
  }) async {
    if (_joining != null) return;
    final generation = ++_generation;
    if (retry != null) {
      from = retry.from;
      reset = retry.reset;
      back = retry.back;
    }
    final query =
        retry?.query ?? (reset ? _query.text.trim() : _submittedQuery);
    final server =
        retry?.server ?? (reset ? _server.text.trim() : _submittedServer);
    final request = (
      query: query,
      server: server,
      from: from,
      reset: reset,
      back: back,
    );
    setState(() {
      _loading = true;
      _error = null;
      _failedRequest = null;
      _failedJoin = null;
    });
    try {
      final page = widget.spaceId == null
          ? await widget.backend.publicRooms(
              query,
              server: server.isEmpty ? null : server,
              from: from,
            )
          : await widget.backend.spaceHierarchy(widget.spaceId!, from: from);
      if (!mounted || generation != _generation) return;
      if (page.nextBatch != null &&
          (page.nextBatch == from ||
              (!reset && !back && _previous.contains(page.nextBatch)))) {
        throw const ChatFailure(
          'The homeserver repeated a page. Refresh this directory to try again.',
        );
      }
      setState(() {
        if (reset) {
          _previous.clear();
          _pageNumber = 1;
          _submittedQuery = query;
          _submittedServer = server;
        } else if (back) {
          _previous.removeLast();
          _pageNumber--;
        } else {
          _previous.add(_cursor);
          _pageNumber++;
          if (_previous.length > 64) _previous.removeAt(0);
        }
        _cursor = from;
        _page = page;
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _failedRequest = request;
          _error = error is ChatFailure
              ? error.message
              : 'Could not browse rooms. Check your connection and try again.';
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _open(DiscoveredRoom room) async {
    if (_joining != null) return;
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    setState(() {
      _joining = room.id;
      _error = null;
      _failedRequest = null;
      _failedJoin = null;
    });
    try {
      final existing = widget.controller.rooms.value
          .where((value) => value.id == room.id)
          .firstOrNull;
      if (existing != null) {
        await widget.controller.selectRoom(existing);
      } else {
        await widget.controller.joinRoom(room.joinTarget);
      }
      if (!mounted) return;
      if (room.isSpace) {
        setState(() => _joined.add(room.id));
      } else if (route?.isCurrent == true) {
        navigator.pop(true);
      } else if (route?.isActive == true) {
        navigator.removeRoute(route!, true);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _failedJoin = room;
          _error = error is ChatFailure
              ? error.message
              : 'Could not join this room. It may require an invitation.';
        });
      }
    } finally {
      if (mounted) setState(() => _joining = null);
    }
  }

  Future<void> _browse(DiscoveredRoom room) async {
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    final opened = await showRoomDiscovery(
      context,
      controller: widget.controller,
      spaceId: room.id,
      spaceName: room.name,
    );
    if (!mounted || opened != true) return;
    if (route?.isCurrent == true) {
      navigator.pop(true);
    } else if (route?.isActive == true) {
      navigator.removeRoute(route!, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = _page;
    return BloatDialog(
      title: Text(
        widget.spaceId == null
            ? 'Discover public rooms'
            : widget.spaceName ?? 'Browse Space',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 640,
        height: MediaQuery.sizeOf(context).height.clamp(400, 900) * .56,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Using ${widget.controller.backend.userId}',
              style: BloatTheme.of(context).text.small,
            ),
            if (widget.spaceId == null) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: BloatTextField(
                      key: const ValueKey('directory-query'),
                      controller: _query,
                      label: 'Search rooms',
                      enabled: _joining == null,
                      onSubmitted: (_) => _load(reset: true),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 180,
                    child: BloatTextField(
                      key: const ValueKey('directory-server'),
                      controller: _server,
                      label: 'Server (optional)',
                      placeholder: 'Your homeserver',
                      enabled: _joining == null,
                      onSubmitted: (_) => _load(reset: true),
                    ),
                  ),
                  const SizedBox(width: 6),
                  BloatTextButton(
                    onPressed: _joining == null
                        ? () => _load(reset: true)
                        : null,
                    child: const Text('Search'),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 8),
              const Text(
                'Browse rooms and subspaces, including rooms you have not joined. Some rooms require an invitation.',
              ),
            ],
            const SizedBox(height: 10),
            if (_loading || _joining != null) const BloatProgress(),
            Expanded(
              child: CustomScrollView(
                // A new page or error starts at the top so the result and its
                // failure message cannot be hidden by the previous page's offset.
                key: ValueKey((page, _error)),
                slivers: [
                  if (_error != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Semantics(
                          liveRegion: true,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _error!,
                                style: TextStyle(
                                  color: BloatTheme.of(context).colors.error,
                                ),
                              ),
                              BloatTextButton(
                                key: const ValueKey('retry-directory-request'),
                                onPressed: _loading || _joining != null
                                    ? null
                                    : () {
                                        if (_failedRequest
                                            case final request?) {
                                          unawaited(_load(retry: request));
                                        } else if (_failedJoin
                                            case final room?) {
                                          unawaited(_open(room));
                                        }
                                      },
                                child: const Text('Try again'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (page == null || page.rooms.isEmpty)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(
                        child: Text(
                          _loading
                              ? 'Loading rooms…'
                              : _error != null
                              ? 'Your search and place in the directory have been kept.'
                              : 'No rooms found.',
                        ),
                      ),
                    )
                  else
                    SliverList.builder(
                      itemCount: page.rooms.length,
                      itemBuilder: (context, index) {
                        final room = page.rooms[index];
                        final joined = room.joined || _joined.contains(room.id);
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 9),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(
                                  top: 4,
                                  right: 10,
                                ),
                                child: Icon(
                                  room.isSpace
                                      ? CupertinoIcons.square_grid_2x2
                                      : CupertinoIcons.chat_bubble_2,
                                  size: 19,
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      room.name.isEmpty ? room.id : room.name,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      '${room.members} ${room.members == 1 ? 'member' : 'members'} · ${_accessLabel(room.joinRule)}${joined ? ' · Joined' : ''}',
                                      style: BloatTheme.of(context).text.small,
                                    ),
                                    if (room.alias.isNotEmpty)
                                      Text(
                                        room.alias,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: BloatTheme.of(context)
                                            .text
                                            .small,
                                      ),
                                    if (room.topic.isNotEmpty)
                                      Text(
                                        room.topic,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                  ],
                                ),
                              ),
                              if (room.isSpace)
                                BloatTextButton(
                                  onPressed: _loading || _joining != null
                                      ? null
                                      : () => _browse(room),
                                  child: const Text('Browse'),
                                ),
                              if (!room.isSpace || !joined)
                                BloatTextButton(
                                  key: ValueKey(('directory-open', room.id)),
                                  onPressed: _loading || _joining != null
                                      ? null
                                      : () => _open(room),
                                  child: Text(
                                    _joining == room.id
                                        ? 'Joining…'
                                        : joined
                                        ? 'Open'
                                        : 'Join',
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
            Row(
              children: [
                BloatTextButton(
                  onPressed: _loading || _joining != null || _previous.isEmpty
                      ? null
                      : () => _load(from: _previous.last, back: true),
                  child: const Text('Previous'),
                ),
                BloatTextButton(
                  onPressed:
                      _loading || _joining != null || page?.nextBatch == null
                      ? null
                      : () => _load(from: page!.nextBatch),
                  child: const Text('Next'),
                ),
                if (page != null)
                  Expanded(
                    child: Text(
                      'Page $_pageNumber${_submittedServer.isEmpty ? '' : ' · $_submittedServer'}${_submittedQuery.isEmpty ? '' : ' · “$_submittedQuery”'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: BloatTheme.of(context).text.small,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: _loading || _joining != null
              ? null
              : () => _load(reset: true),
          child: const Text('Refresh'),
        ),
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
