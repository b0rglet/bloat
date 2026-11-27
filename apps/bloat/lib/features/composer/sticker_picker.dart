import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import '../../app/native_widgets.dart';
import '../../core/avatar_image.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/picker_recents.dart';
import '../../core/sticker_backend.dart';

/// Shares in-flight thumbnails and retains a bounded amount of encoded image
/// data while the picker is open. The SDK owns the disk cache.
class StickerPreviews {
  StickerPreviews(this.controller, this.roomId);
  static const _maxConcurrent = 4;
  static const _maxBytes = 8 * 1024 * 1024;
  static const _maxEntries = 256;
  final ChatController controller;
  final String roomId;
  final _pending = <String, Future<Uint8List?>>{};
  final _cached = <String, ({int bytes, Future<Uint8List?> value})>{};
  final _waiting = Queue<Completer<void>>();
  int _running = 0;
  int _bytes = 0;
  bool _closed = false;

  Future<Uint8List?> preview(String url) {
    final cached = _cached.remove(url);
    if (cached != null) {
      _cached[url] = cached;
      return cached.value;
    }
    return _pending.putIfAbsent(
      url,
      () => _load(url).whenComplete(() {
        _pending.remove(url);
      }),
    );
  }

  Future<Uint8List?> _load(String url) async {
    if (_closed) return null;
    if (_running == _maxConcurrent) {
      final slot = Completer<void>();
      _waiting.add(slot);
      await slot.future;
      if (_closed) return null;
    } else {
      _running++;
    }
    try {
      final bytes = await controller.stickerThumbnail(roomId, url);
      if (!_closed) {
        final size = bytes?.lengthInBytes ?? 0;
        _cached[url] = (bytes: size, value: Future.value(bytes));
        _bytes += size;
        while (_bytes > _maxBytes || _cached.length > _maxEntries) {
          _bytes -= _cached.remove(_cached.keys.first)!.bytes;
        }
      }
      return bytes;
    } catch (_) {
      return null; // A later request can retry a failed preview.
    } finally {
      if (_waiting.isEmpty) {
        _running--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  void close() {
    _closed = true;
    _cached.clear();
    _bytes = 0;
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

/// Browses the room catalog supplied by the picker.
class StickerBrowser extends StatefulWidget {
  const StickerBrowser({
    super.key,
    required this.catalog,
    required this.previews,
    required this.recent,
    required this.onChoose,
    required this.busy,
  });
  final Future<StickerCatalogChoice> catalog;
  final StickerPreviews previews;

  /// Recently sent stickers as they were when the picker opened.
  final List<RecentSticker> recent;
  final bool busy;
  final void Function(StickerPackChoice, StickerChoice) onChoose;

  @override
  State<StickerBrowser> createState() => _StickerBrowserState();
}

class _StickerBrowserState extends State<StickerBrowser> {
  final _search = TextEditingController();
  String? _selected;
  // The catalog and recents are snapshots for the lifetime of this browser.
  late final _loaded = widget.catalog.then(
    (catalog) => (groups: _groups(catalog.packs), notices: catalog.notices),
  );

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// Recently used first, when any of them are still offered, then each pack.
  List<_StickerGroup> _groups(List<StickerPackChoice> packs) {
    final groups = [
      for (final pack in packs)
        (
          key: 'pack:${pack.id}',
          name: pack.name,
          stickers: [for (final sticker in pack.stickers) (pack, sticker)],
        ),
    ];
    if (widget.recent.isEmpty) return groups;
    final offered = {
      for (final group in groups)
        for (final entry in group.stickers)
          (entry.$1.id, entry.$2.shortcode): entry,
    };
    final recent = [
      for (final key in widget.recent)
        if (offered[(key.pack, key.shortcode)] case final entry?)
          if (key.url == null || key.url == entry.$2.url) entry,
    ];
    return [
      if (recent.isNotEmpty)
        (key: 'recent', name: 'Recently used', stickers: recent),
      ...groups,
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

  Widget _tiles(List<(StickerPackChoice, StickerChoice)> items) {
    if (items.isEmpty) {
      return const SliverToBoxAdapter(
        child: Center(child: Text('No stickers match your search.')),
      );
    }
    return SliverGrid.builder(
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
          onPressed: widget.busy ? null : () => widget.onChoose(pack, sticker),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return FutureBuilder(
      future: _loaded,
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
        final groups = catalog.groups;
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
        if (groups.isEmpty) {
          return ListView(
            shrinkWrap: true,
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
        final query = _search.text.trim().toLowerCase();
        final current =
            groups.where((group) => group.key == _selected).firstOrNull ??
            groups.first;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BloatTextField(
              key: const ValueKey('sticker-search'),
              controller: _search,
              autofocus: defaultTargetPlatform != TargetPlatform.iOS,
              enabled: !widget.busy,
              onChanged: (_) => setState(() {}),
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
            Expanded(
              child: CustomScrollView(
                key: ValueKey(('sticker-grid', current.key, query)),
                slivers: [
                  if (notices.isNotEmpty) SliverList.list(children: notices),
                  _tiles(
                    query.isEmpty
                        ? current.stickers
                        : [
                            for (final group in groups)
                              if (group.key != 'recent')
                                for (final entry in group.stickers)
                                  if (entry.$2.body.toLowerCase().contains(
                                        query,
                                      ) ||
                                      entry.$2.shortcode.toLowerCase().contains(
                                        query,
                                      ))
                                    entry,
                          ],
                  ),
                ],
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
                // Pack entries are room state. Check encoded dimensions before
                // decoding, and fit both sides so a tall strip stays small.
                return Image(
                  image: BoundedImage(bytes, width: 160, height: 160),
                  fit: BoxFit.contain,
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
