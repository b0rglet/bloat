import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/models.dart';
import '../../core/room_features_backend.dart';

class RoomHighlightsDialog extends StatefulWidget {
  const RoomHighlightsDialog({
    super.key,
    required this.room,
    required this.backend,
  });
  final ChatRoom room;
  final RoomHighlightsBackend backend;
  @override
  State<RoomHighlightsDialog> createState() => _RoomHighlightsDialogState();
}

class _RoomHighlightsDialogState extends State<RoomHighlightsDialog> {
  final _events = <String, RoomHighlight>{};
  final _visited = <String>{};
  String? _cursor, _error;
  bool _busy = false, _finished = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load(initial: true));
  }

  Future<void> _load({bool initial = false}) async {
    if (_busy || _finished) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (initial) {
        final cached = await widget.backend.roomHighlights(
          widget.room.id,
          cached: true,
        );
        if (!mounted) return;
        for (final hit in cached.events) {
          _events[hit.eventId] = hit;
        }
        if (_events.isNotEmpty) return;
      }
      // Continue through empty or overlapping pages, with bounded work per click.
      for (var i = 0; i < 5; i++) {
        final page = await widget.backend.roomHighlights(
          widget.room.id,
          cached: false,
          from: _cursor,
        );
        if (!mounted) return;
        final previous = _events.length;
        for (final hit in page.events) {
          _events[hit.eventId] = hit;
        }
        _cursor = page.next;
        _finished = _cursor == null || !_visited.add(_cursor!);
        if (_finished || _events.length > previous) break;
      }
    } catch (error) {
      if (mounted) {
        _error = error is ChatFailure
            ? error.message
            : 'Could not load mentions. Try again.';
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final events = _events.values.toList()
      ..sort((a, b) {
        final time = b.timestampMs.compareTo(a.timestampMs);
        return time != 0 ? time : a.eventId.compareTo(b.eventId);
      });
    return BloatDialog(
      title: Text('Mentions and highlights · ${widget.room.name}'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.room.mentionCount > 0
                  ? '${widget.room.mentionCount} unread ${widget.room.mentionCount == 1 ? 'highlight' : 'highlights'}. This list includes personal mentions, room mentions and keyword matches, including ones you’ve read.'
                  : 'Recent personal mentions, room mentions and keyword highlights.',
            ),
            if (events.isNotEmpty)
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: events.length,
                  itemBuilder: (context, index) {
                    final hit = events[index];
                    final stamp =
                        hit.timestampMs == 0 ||
                            !isKnownMatrixTimestamp(hit.timestampMs)
                        ? 'Time unavailable'
                        : bloatTimestamp(
                            context,
                            matrixTimestamp(hit.timestampMs),
                            showDate: true,
                          );
                    return BloatListRow(
                      key: ValueKey(hit.eventId),
                      title: Text(hit.sender),
                      subtitle: Text(
                        hit.threadRoot == null
                            ? stamp
                            : 'Thread reply · $stamp',
                      ),
                      trailing: const Icon(
                        CupertinoIcons.chevron_right,
                        size: 14,
                      ),
                      onTap: () => Navigator.pop(context, hit),
                    );
                  },
                ),
              ),
            if (_busy)
              const Padding(
                padding: EdgeInsets.only(top: 10),
                child: CupertinoActivityIndicator(),
              ),
            if (_error != null) Text(_error!),
            if (!_busy && _error == null && events.isEmpty)
              Text(
                _finished
                    ? 'No matching message was found in accessible history. Removed messages and messages without decryption keys may be unavailable.'
                    : 'No matches in the messages checked so far.',
              ),
          ],
        ),
      ),
      actions: [
        if (!_finished)
          BloatTextButton(
            onPressed: _busy ? null : _load,
            child: Text(_error != null ? 'Retry' : 'Search older messages'),
          ),
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
