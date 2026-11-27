import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/picker_recents.dart';
import '../../core/sticker_backend.dart';

/// Sticker previews for one open picker. The SDK owns the disk cache; this
/// keeps decoded bytes only while the picker is open and bounds concurrency.
class StickerPreviews {
  StickerPreviews(this.controller, this.roomId);
  static const _concurrent = 4;
  final ChatController controller;
  final String roomId;
  final _previews = <String, Future<Uint8List?>>{};
  final _waiting = Queue<Completer<void>>();
  int _running = 0;
  bool _closed = false;

  Future<Uint8List?> preview(String url) =>
      _previews.putIfAbsent(url, () async {
        if (_running >= _concurrent) {
          final slot = Completer<void>();
          _waiting.add(slot);
          await slot.future;
        }
        _running++;
        try {
          if (_closed) return null;
          return await controller.stickerThumbnail(roomId, url);
        } catch (_) {
          // Let a later rebuild retry this preview.
          _previews.remove(url);
          return null;
        } finally {
          _running--;
          if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
        }
      });

  void close() {
    _closed = true;
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    }
  }
}

typedef _StickerGroup = ({
  String key,
  String name,
  List<(StickerPackChoice, StickerChoice)> stickers,
});

/// Browses the room's sticker packs. A chosen sticker is queued through the
/// SDK send queue, in [threadRootId]'s thread when set, and the picker closes.
class StickerBrowser extends StatefulWidget {
  const StickerBrowser({
    super.key,
    required this.controller,
    required this.roomId,
    required this.catalog,
    required this.previews,
    required this.recent,
    required this.onBusy,
    this.threadRootId,
  });
  final ChatController controller;
  final String roomId;
  final String? threadRootId;
  final Future<StickerCatalogChoice> catalog;
  final StickerPreviews previews;

  /// Recently sent stickers as they were when the picker opened.
  final List<RecentSticker> recent;
  final ValueChanged<bool> onBusy;

  @override
  State<StickerBrowser> createState() => _StickerBrowserState();
}

class _StickerBrowserState extends State<StickerBrowser> {
  final _search = TextEditingController();
  String? _selected;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _setBusy(bool value) {
    setState(() => _busy = value);
    widget.onBusy(value);
  }

  Future<void> _send(StickerPackChoice pack, StickerChoice sticker) async {
    if (_busy) return;
    _error = null;
    _setBusy(true);
    try {
      await widget.controller.sendSticker(
        widget.roomId,
        pack,
        sticker,
        threadRootId: widget.threadRootId,
      );
      widget.controller.useSticker(pack, sticker);
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (!mounted) return;
      _error = error is ChatFailure
          ? error.message
          : 'Could not send the sticker. Try again.';
      _setBusy(false);
    }
  }

  /// Recently used first, when any of them are still offered, then each pack.
  List<_StickerGroup> _groups(List<StickerPackChoice> packs) {
    final offered = {
      for (final pack in packs)
        for (final sticker in pack.stickers)
          (pack: pack.id, shortcode: sticker.shortcode): (pack, sticker),
    };
    final recent = [for (final key in widget.recent) ?offered[key]];
    return [
      if (recent.isNotEmpty)
        (key: 'recent', name: 'Recently used', stickers: recent),
      for (final pack in packs)
        (
          key: 'pack:${pack.id}',
          name: pack.name,
          stickers: [for (final sticker in pack.stickers) (pack, sticker)],
        ),
    ];
  }

  List<(StickerPackChoice, StickerChoice)> _visible(
    List<StickerPackChoice> packs,
    _StickerGroup group,
  ) {
    final query = _search.text.trim().toLowerCase();
    if (query.isEmpty) return group.stickers;
    return [
      for (final pack in packs)
        for (final sticker in pack.stickers)
          if (sticker.body.toLowerCase().contains(query) ||
              sticker.shortcode.toLowerCase().contains(query))
            (pack, sticker),
    ];
  }

  Widget _groupChips(
    List<_StickerGroup> groups,
    _StickerGroup current,
    BloatThemeData theme,
  ) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (final group in groups)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Semantics(
              selected: group.key == current.key,
              button: true,
              child: CupertinoButton(
                key: ValueKey('sticker-group-${group.key}'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                minimumSize: const Size(0, 28),
                borderRadius: BorderRadius.circular(6),
                color: group.key == current.key
                    ? theme.colors.mutedSurface
                    : null,
                onPressed: () => setState(() {
                  _selected = group.key;
                  _search.clear();
                }),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (group.key == 'recent') ...[
                      Icon(
                        CupertinoIcons.clock,
                        size: 13,
                        color: group.key == current.key
                            ? theme.colors.text
                            : theme.colors.secondaryText,
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      group.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: group.key == current.key
                            ? theme.colors.text
                            : theme.colors.secondaryText,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Widget _grid(String group, List<(StickerPackChoice, StickerChoice)> items) {
    if (items.isEmpty) {
      return const Center(child: Text('No stickers match your search.'));
    }
    return GridView.builder(
      key: ValueKey(('sticker-grid', group, _search.text)),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 84,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final (pack, sticker) = items[index];
        return _StickerTile(
          key: ValueKey((pack.id, sticker.shortcode)),
          sticker: sticker,
          preview: widget.previews.preview(sticker.url),
          onPressed: _busy ? null : () => _send(pack, sticker),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return FutureBuilder<StickerCatalogChoice>(
      future: widget.catalog,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          final error = snapshot.error;
          return Center(
            child: Text(
              error is ChatFailure
                  ? error.message
                  : 'Could not load your sticker packs.',
              style: TextStyle(color: theme.colors.error),
            ),
          );
        }
        final catalog = snapshot.data;
        if (catalog == null) {
          return const Center(child: BloatActivityIndicator());
        }
        final packs = catalog.packs;
        final notices = [
          for (final notice in catalog.notices)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    CupertinoIcons.exclamationmark_triangle,
                    size: 14,
                    color: theme.colors.secondaryText,
                  ),
                  const SizedBox(width: 6),
                  Expanded(child: Text(notice, style: theme.text.small)),
                ],
              ),
            ),
        ];
        if (packs.isEmpty) {
          return Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              ...notices,
              Text(
                'You have no sticker packs yet. Packs from Element\'s '
                'sticker picker, image packs from clients such as Cinny '
                'or FluffyChat, and this room\'s packs appear here.',
                textAlign: TextAlign.center,
                style: theme.text.small,
              ),
            ],
          );
        }
        final groups = _groups(packs);
        final current =
            groups.where((group) => group.key == _selected).firstOrNull ??
            groups.first;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ...notices,
            BloatTextField(
              key: const ValueKey('sticker-search'),
              controller: _search,
              autofocus: true,
              enabled: !_busy,
              label: 'Search stickers',
              showLabel: false,
              placeholder: 'Search stickers',
              leading: const Icon(CupertinoIcons.search, size: 16),
            ),
            const SizedBox(height: 8),
            if (_search.text.trim().isEmpty && groups.length > 1) ...[
              _groupChips(groups, current, theme),
              const SizedBox(height: 8),
            ],
            Expanded(child: _grid(current.key, _visible(packs, current))),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    error,
                    style: TextStyle(color: theme.colors.error),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _StickerTile extends StatelessWidget {
  const _StickerTile({
    super.key,
    required this.sticker,
    required this.preview,
    required this.onPressed,
  });
  final StickerChoice sticker;
  final Future<Uint8List?> preview;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    return GlassTooltip(
      message: sticker.body,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        label: 'Send sticker: ${sticker.body}',
        child: CupertinoButton(
          padding: const EdgeInsets.all(4),
          minimumSize: Size.zero,
          borderRadius: BorderRadius.circular(6),
          onPressed: onPressed,
          child: FutureBuilder<Uint8List?>(
            future: preview,
            builder: (context, snapshot) {
              final bytes = snapshot.data;
              if (bytes != null) {
                return Image.memory(
                  bytes,
                  fit: BoxFit.contain,
                  cacheWidth: 160,
                  gaplessPlayback: true,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) =>
                      Icon(CupertinoIcons.photo, color: colors.secondaryText),
                );
              }
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: BloatActivityIndicator());
              }
              return Icon(CupertinoIcons.photo, color: colors.secondaryText);
            },
          ),
        ),
      ),
    );
  }
}
