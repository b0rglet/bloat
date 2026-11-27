import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:glass/glass.dart' show GlassSurface;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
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

/// Opens the sticker picker for [roomId]. A chosen sticker is queued through
/// the SDK send queue, in [threadRootId]'s thread when set.
Future<void> showStickerPicker(
  BuildContext context,
  ChatController controller,
  String roomId, {
  String? threadRootId,
  required bool Function() isCurrent,
  required Future<void> dismissed,
}) async {
  controller.recordComposerInteraction();
  await showBloatDialog<void>(
    context: context,
    builder: (_) => StickerPicker(
      controller: controller,
      roomId: roomId,
      threadRootId: threadRootId,
      isCurrent: isCurrent,
      dismissed: dismissed,
    ),
  );
}

class StickerPicker extends StatefulWidget {
  const StickerPicker({
    super.key,
    required this.controller,
    required this.roomId,
    this.threadRootId,
    required this.isCurrent,
    required this.dismissed,
  });
  final ChatController controller;
  final String roomId;
  final String? threadRootId;
  final bool Function() isCurrent;
  final Future<void> dismissed;
  @override
  State<StickerPicker> createState() => _StickerPickerState();
}

class _StickerPickerState extends State<StickerPicker> {
  late final _previews = StickerPreviews(widget.controller, widget.roomId);
  final _search = TextEditingController();
  late final Future<StickerCatalogChoice> _catalog = widget.controller
      .stickerPacks(widget.roomId);
  int _selected = 0;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.dismissed.then((_) {
      if (mounted) _close();
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _previews.close();
    super.dispose();
  }

  void _close() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  Future<void> _send(StickerPackChoice pack, StickerChoice sticker) async {
    if (!mounted || _busy || ModalRoute.of(context)?.isCurrent != true) return;
    if (!widget.isCurrent()) {
      _close();
      return;
    }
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
      if (mounted) _close();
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
      itemCount: stickers.length,
      itemBuilder: (context, index) {
        final (pack, sticker) = stickers[index];
        return _StickerTile(
          key: ValueKey((pack.id, sticker.shortcode)),
          sticker: sticker,
          preview: _previews.preview(sticker.url),
          onPressed: _busy ? null : () => _send(pack, sticker),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final mobile = defaultTargetPlatform == TargetPlatform.iOS;
    final close = BloatTextButton(
      onPressed: _busy
          ? null
          : () {
              if (!_busy) _close();
            },
      child: Text(_busy ? 'Sending…' : 'Close'),
    );
    final catalogView = FutureBuilder<StickerCatalogChoice>(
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
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BloatTextField(
              key: const ValueKey('sticker-search'),
              controller: _search,
              autofocus: defaultTargetPlatform != TargetPlatform.iOS,
              onChanged: (_) => setState(() {}),
              enabled: !_busy,
              placeholder: 'Search stickers',
            ),
            const SizedBox(height: 8),
            if (_search.text.trim().isEmpty && packs.length > 1) ...[
              _packChips(packs, theme),
              const SizedBox(height: 8),
            ],
            Expanded(
              child: CustomScrollView(
                key: ValueKey(('sticker-grid', _selected, _search.text)),
                slivers: [
                  if (notices.isNotEmpty) SliverList.list(children: notices),
                  _grid(_visible(packs)),
                ],
              ),
            ),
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
    return PopScope(
      canPop: !_busy,
      child: mobile
          ? Padding(
              padding: const EdgeInsets.all(6),
              child: GlassSurface(
                borderRadius: BorderRadius.circular(20),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: SizedBox(
                  width: 460,
                  height: 400,
                  child: Column(
                    children: [
                      Row(
                        children: [
                          const Expanded(child: Text('Stickers')),
                          close,
                        ],
                      ),
                      Expanded(child: catalogView),
                    ],
                  ),
                ),
              ),
            )
          : BloatDialog(
              title: const Text('Stickers'),
              content: SizedBox(width: 460, height: 400, child: catalogView),
              actions: [close],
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
