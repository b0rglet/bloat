import 'dart:async';

import '../../app/native_widgets.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/symbols.dart';
import '../../core/chat_controller.dart';
import '../../core/maintenance_backend.dart';
import '../../core/models.dart';

Future<void> showCachedSearch(
  BuildContext context,
  ChatController controller,
) async {
  final backend = controller.backend;
  if (backend is! CachedSearchBackend) return;
  final reveal = controller.obscureConversation();
  CachedMessageMatch? match;
  try {
    match = await showBloatDialog<CachedMessageMatch>(
      context: context,
      builder: (_) => CachedSearchDialog(
        backend: backend as CachedSearchBackend,
        room: controller.timeline.value.room,
      ),
    );
  } finally {
    reveal();
  }
  if (match == null) return;
  final rooms = controller.rooms.value.where(
    (room) => room.id == match!.roomId,
  );
  if (rooms.isNotEmpty) {
    await controller.navigateToCachedEvent(rooms.first, match.eventId);
  }
}

class CachedSearchDialog extends StatefulWidget {
  const CachedSearchDialog({super.key, required this.backend, this.room});
  final CachedSearchBackend backend;
  final ChatRoom? room;
  @override
  State<CachedSearchDialog> createState() => _CachedSearchDialogState();
}

class _CachedSearchDialogState extends State<CachedSearchDialog> {
  final _input = TextEditingController();
  Timer? _debounce;
  StreamSubscription<CachedSearchSnapshot>? _subscription;
  CachedSearchSnapshot? _snapshot;
  String? _error;
  bool _allRooms = false, _searching = false;
  int _generation = 0;
  @override
  void initState() {
    super.initState();
    _allRooms = widget.room == null;
  }

  @override
  void dispose() {
    _generation++;
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    _input.dispose();
    super.dispose();
  }

  void _changed(String _) {
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    _subscription = null;
    final generation = ++_generation;
    setState(() {
      _snapshot = null;
      _error = null;
      _searching = _input.text.trim().runes.length >= 2;
    });
    if (!_searching) return;
    _debounce = Timer(const Duration(milliseconds: 250), () {
      _subscription = widget.backend
          .searchCachedMessages(
            _input.text.trim(),
            roomId: _allRooms ? null : widget.room?.id,
          )
          .listen(
            (snapshot) {
              if (mounted && generation == _generation) {
                setState(() {
                  _snapshot = snapshot;
                  _searching = false;
                });
              }
            },
            onError: (Object error) {
              if (mounted && generation == _generation) {
                setState(() {
                  _searching = false;
                  _snapshot = null;
                  _error = error is ChatFailure
                      ? error.message
                      : 'Could not search cached messages. Try again.';
                });
              }
            },
          );
    });
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Search messages'),
    content: SizedBox(
      width: 620,
      height: 470,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BloatTextField(
            key: const ValueKey('cached-search-query'),
            controller: _input,
            autofocus: true,
            maxLength: 256,
            padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            placeholder: 'Search cached messages…',
            leading: BloatSymbolIcon(BloatSymbol.search, size: 16),
            onChanged: _changed,
          ),
          const SizedBox(height: 10),
          if (widget.room != null)
            GlassSegmentedControl<bool>(
              selected: _allRooms,
              segments: {
                false: Text(
                  widget.room!.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                true: const Text('All rooms'),
              },
              onChanged: (value) {
                setState(() => _allRooms = value);
                _changed(_input.text);
              },
            ),
          const SizedBox(height: 10),
          const Text(
            'Search stays on this device and covers cached text. Older history and messages without keys may be missing.',
            style: TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 12),
          if (_searching) const BloatProgress(),
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: TextStyle(color: BloatTheme.of(context).colors.error),
              ),
            ),
          if (_snapshot case final snapshot?)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '${snapshot.results.length} matches · ${snapshot.scannedEvents} cached events · ${snapshot.scannedRooms} rooms${snapshot.limited ? ' · Limit reached; narrow your search' : ''}',
                key: const ValueKey('cached-search-coverage'),
                style: BloatTheme.of(context).text.small,
              ),
            ),
          Expanded(
            child: _snapshot == null
                ? const SizedBox.shrink()
                : _snapshot!.results.isEmpty
                ? const Center(child: Text('No matches in cached messages'))
                : ListView.separated(
                    itemCount: _snapshot!.results.length,
                    separatorBuilder: (_, _) => const BloatDivider(height: 1),
                    itemBuilder: (context, index) {
                      final match = _snapshot!.results[index];
                      return GlassButton(
                        borderRadius: BorderRadius.circular(6),
                        style: GlassButtonStyle.plain,
                        onPressed: () => Navigator.pop(context, match),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${match.roomName} · ${match.senderId}',
                                textAlign: TextAlign.left,
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 4),
                              if (match.authenticity.warning
                                  case final warning?)
                                Text(
                                  warning,
                                  style: TextStyle(
                                    color: BloatTheme.of(context).colors.error,
                                    fontSize: 12,
                                  ),
                                ),
                              Text(
                                match.body,
                                textAlign: TextAlign.left,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                match.timestampKnown
                                    ? '${CupertinoLocalizations.of(context).datePickerMediumDate(match.timestamp.toLocal())} ${bloatTime(context, match.timestamp.toLocal())}'
                                    : 'Unknown message time',
                                style: BloatTheme.of(context).text.small,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
