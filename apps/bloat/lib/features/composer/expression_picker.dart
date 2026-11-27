import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/picker_recents.dart';
import '../../core/sticker_backend.dart';
import '../timeline/reaction_picker.dart' show ReactionEmoji;
import 'emoji_browser.dart';
import 'sticker_picker.dart';

enum ExpressionTab { emoji, stickers }

/// Opens the composer's emoji and sticker picker for [roomId].
///
/// A chosen emoji is handed to [onEmoji] to insert at the composer's cursor;
/// it returns false when that composer can no longer take text. A chosen
/// sticker is sent at once, in [threadRootId]'s thread when set, unless
/// [stickersUnavailable] explains why stickers cannot be sent right now.
Future<void> showExpressionPicker(
  BuildContext context,
  ChatController controller,
  String roomId, {
  String? threadRootId,
  ExpressionTab initialTab = ExpressionTab.emoji,
  String? stickersUnavailable,
  ValueChanged<ExpressionTab>? onTabChanged,
  required bool Function(String glyph) onEmoji,
  required bool Function() isCurrent,
  required Future<void> dismissed,
}) async {
  controller.recordComposerInteraction();
  await showBloatDialog<void>(
    context: context,
    builder: (_) => ExpressionPicker(
      controller: controller,
      roomId: roomId,
      threadRootId: threadRootId,
      initialTab: initialTab,
      stickersUnavailable: stickersUnavailable,
      onTabChanged: onTabChanged,
      onEmoji: onEmoji,
      isCurrent: isCurrent,
      dismissed: dismissed,
    ),
  );
}

class ExpressionPicker extends StatefulWidget {
  const ExpressionPicker({
    super.key,
    required this.controller,
    required this.roomId,
    required this.onEmoji,
    required this.isCurrent,
    required this.dismissed,
    this.threadRootId,
    this.initialTab = ExpressionTab.emoji,
    this.stickersUnavailable,
    this.onTabChanged,
  });
  final ChatController controller;
  final String roomId;
  final String? threadRootId;
  final ExpressionTab initialTab;
  final String? stickersUnavailable;
  final ValueChanged<ExpressionTab>? onTabChanged;
  final bool Function(String glyph) onEmoji;
  final bool Function() isCurrent;
  final Future<void> dismissed;

  @override
  State<ExpressionPicker> createState() => _ExpressionPickerState();
}

class _ExpressionPickerState extends State<ExpressionPicker> {
  // Recents stay as they were at opening so tiles never move under the
  // pointer while Shift-clicking several emoji.
  late final PickerRecents _recents = widget.controller.pickerRecents;
  late final bool _stickers = widget.controller.canUseStickers;
  late ExpressionTab _tab = _stickers && widget.stickersUnavailable == null
      ? widget.initialTab
      : ExpressionTab.emoji;
  Future<StickerCatalogChoice>? _catalog;
  late final _previews = StickerPreviews(widget.controller, widget.roomId);
  bool _busy = false;

  String? _error;
  late bool _visitedStickers = _tab == ExpressionTab.stickers;
  late bool _visitedEmoji = _tab == ExpressionTab.emoji;

  @override
  void initState() {
    super.initState();
    widget.dismissed.then((_) {
      if (mounted) _close();
    });
  }

  @override
  void dispose() {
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

  bool _canChoose() {
    if (!mounted || _busy || ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    if (widget.isCurrent()) return true;
    _close();
    return false;
  }

  void _chooseEmoji(ReactionEmoji emoji, {required bool keepOpen}) {
    if (!_canChoose()) return;
    if (!widget.onEmoji(emoji.glyph)) {
      setState(
        () => _error = 'The draft is full. Shorten it before inserting emoji.',
      );
      return;
    }
    widget.controller.useEmoji(emoji.glyph);
    if (!keepOpen) {
      _close();
    } else if (_error != null) {
      setState(() => _error = null);
    }
  }

  Future<void> _send(StickerPackChoice pack, StickerChoice sticker) async {
    if (!_canChoose() || widget.stickersUnavailable != null) return;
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
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error is ChatFailure
              ? error.message
              : 'Could not send the sticker. Try again.';
        });
      }
    }
  }

  void _switchTab(ExpressionTab tab) {
    if (!_canChoose() || tab == _tab) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _tab = tab;
      if (tab == ExpressionTab.emoji) _visitedEmoji = true;
      if (tab == ExpressionTab.stickers) _visitedStickers = true;
      _error = null;
    });
    widget.onTabChanged?.call(tab);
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
    final tabs = GlassSegmentedControl<ExpressionTab>(
      key: const ValueKey('expression-tabs'),
      semanticLabel: 'Show emoji or stickers',
      segments: const {
        ExpressionTab.emoji: Text('Emoji'),
        ExpressionTab.stickers: Text('Stickers'),
      },
      selected: _tab,
      onChanged: _busy ? null : _switchTab,
    );
    final content = SizedBox(
      width: 460,
      height: _stickers ? 444 : 400,
      child: Semantics(
        namesRoute: true,
        explicitChildNodes: true,
        label: _stickers ? 'Emoji and stickers' : 'Emoji',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (mobile)
              Row(
                children: [
                  Expanded(
                    child: _stickers
                        ? Center(child: tabs)
                        : const Text('Emoji'),
                  ),
                  close,
                ],
              )
            else if (_stickers)
              Center(child: tabs),
            if (_stickers || mobile) SizedBox(height: mobile ? 4 : 12),
            if (_error case final message?)
              Semantics(
                liveRegion: true,
                child: Text(
                  message,
                  style: theme.text.small.copyWith(color: theme.colors.error),
                ),
              ),
            Expanded(
              child: IndexedStack(
                sizing: StackFit.expand,
                index: _tab.index,
                children: [
                  if (_visitedEmoji)
                    ExcludeFocus(
                      excluding: _tab != ExpressionTab.emoji,
                      child: EmojiBrowser(
                        key: const ValueKey('emoji-browser'),
                        recent: _recents.emoji,
                        onChoose: _chooseEmoji,
                      ),
                    )
                  else
                    const SizedBox.shrink(),
                  if (!_visitedStickers)
                    const SizedBox.shrink()
                  else if (widget.stickersUnavailable case final String reason)
                    Center(
                      key: const ValueKey('stickers-unavailable'),
                      child: Text(
                        reason,
                        textAlign: TextAlign.center,
                        style: theme.text.small,
                      ),
                    )
                  else
                    ExcludeFocus(
                      excluding: _tab != ExpressionTab.stickers,
                      child: StickerBrowser(
                        key: const ValueKey('sticker-browser'),
                        catalog: _catalog ??= widget.controller.stickerPacks(
                          widget.roomId,
                        ),
                        previews: _previews,
                        recent: _recents.stickers,
                        busy: _busy,
                        onChoose: _send,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return PopScope(
      canPop: !_busy,
      child: mobile
          ? Padding(
              padding: const EdgeInsets.all(6),
              child: GlassSurface(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                borderRadius: BorderRadius.circular(20),
                child: content,
              ),
            )
          : BloatDialog(content: content, actions: [close]),
    );
  }
}
