import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/sticker_backend.dart';

/// Opens the sticker picker for [roomId]. A chosen sticker is queued through
/// the SDK send queue, in [threadRootId]'s thread when set.
Future<void> showStickerPicker(
  BuildContext context,
  ChatController controller,
  String roomId, {
  String? threadRootId,
}) async {
  controller.recordComposerInteraction();
  await showBloatDialog<void>(
    context: context,
    builder: (_) => StickerPicker(
      controller: controller,
      roomId: roomId,
      threadRootId: threadRootId,
    ),
  );
}

class StickerPicker extends StatefulWidget {
  const StickerPicker({
    super.key,
    required this.controller,
    required this.roomId,
    this.threadRootId,
  });
  final ChatController controller;
  final String roomId;
  final String? threadRootId;
  @override
  State<StickerPicker> createState() => _StickerPickerState();
}

class _StickerPickerState extends State<StickerPicker> {
  static const _concurrentPreviews = 4;
  final _search = TextEditingController();
  late final Future<StickerCatalogChoice> _catalog = widget.controller
      .stickerPacks(widget.roomId);
  int _selected = 0;
  bool _busy = false;
  String? _error;

  // Previews live only as long as the picker. The SDK owns the disk cache.
  final _previews = <String, Future<Uint8List?>>{};
  final _waiting = Queue<Completer<void>>();
  int _running = 0;

  Future<Uint8List?> _preview(String url) =>
      _previews.putIfAbsent(url, () async {
        if (_running >= _concurrentPreviews) {
          final slot = Completer<void>();
          _waiting.add(slot);
          await slot.future;
        }
        _running++;
        try {
          if (!mounted) return null;
          return await widget.controller.stickerThumbnail(widget.roomId, url);
        } catch (_) {
          // Let a later rebuild retry this preview.
          _previews.remove(url);
          return null;
        } finally {
          _running--;
          if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
        }
      });

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _search.dispose();
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    }
    super.dispose();
  }

  Future<void> _send(StickerPackChoice pack, StickerChoice sticker) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.sendSticker(
        widget.roomId,
        pack,
        sticker,
        threadRootId: widget.threadRootId,
      );
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error is ChatFailure
            ? error.message
            : 'Could not send the sticker. Try again.';
      });
    }
  }

  List<(StickerPackChoice, StickerChoice)> _visible(
    List<StickerPackChoice> packs,
  ) {
    final query = _search.text.trim().toLowerCase();
    if (query.isEmpty) {
      final pack = packs[_selected.clamp(0, packs.length - 1)];
      return [for (final sticker in pack.stickers) (pack, sticker)];
    }
    return [
      for (final pack in packs)
        for (final sticker in pack.stickers)
          if (sticker.body.toLowerCase().contains(query) ||
              sticker.shortcode.toLowerCase().contains(query))
            (pack, sticker),
    ];
  }

  Widget _packChips(List<StickerPackChoice> packs, BloatThemeData theme) =>
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (index, pack) in packs.indexed)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Semantics(
                  selected: index == _selected,
                  button: true,
                  child: CupertinoButton(
                    key: ValueKey('sticker-pack-$index'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    minimumSize: const Size(0, 28),
                    borderRadius: BorderRadius.circular(6),
                    color: index == _selected
                        ? theme.colors.mutedSurface
                        : null,
                    onPressed: () => setState(() {
                      _selected = index;
                      _search.clear();
                    }),
                    child: Text(
                      pack.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: index == _selected
                            ? theme.colors.text
                            : theme.colors.secondaryText,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );

  Widget _grid(List<(StickerPackChoice, StickerChoice)> stickers) {
    if (stickers.isEmpty) {
      return const Center(child: Text('No stickers match your search.'));
    }
    return GridView.builder(
      key: ValueKey(('sticker-grid', _selected, _search.text)),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 84,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
      ),
      itemCount: stickers.length,
      itemBuilder: (context, index) {
        final (pack, sticker) = stickers[index];
        return _StickerTile(
          key: ValueKey((pack.id, sticker.shortcode)),
          sticker: sticker,
          preview: _preview(sticker.url),
          onPressed: _busy ? null : () => _send(pack, sticker),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return PopScope(
      canPop: !_busy,
      child: BloatDialog(
        title: const Text('Stickers'),
        content: SizedBox(
          width: 460,
          height: 400,
          child: FutureBuilder<StickerCatalogChoice>(
            future: _catalog,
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
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ...notices,
                  BloatTextField(
                    key: const ValueKey('sticker-search'),
                    controller: _search,
                    autofocus: true,
                    enabled: !_busy,
                    placeholder: 'Search stickers',
                  ),
                  const SizedBox(height: 8),
                  if (_search.text.trim().isEmpty && packs.length > 1) ...[
                    _packChips(packs, theme),
                    const SizedBox(height: 8),
                  ],
                  Expanded(child: _grid(_visible(packs))),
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
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(_busy ? 'Sending…' : 'Close'),
          ),
        ],
      ),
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
