import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';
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
    ),
  );
}

class ExpressionPicker extends StatefulWidget {
  const ExpressionPicker({
    super.key,
    required this.controller,
    required this.roomId,
    required this.onEmoji,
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

  @override
  void dispose() {
    _previews.close();
    super.dispose();
  }

  void _chooseEmoji(ReactionEmoji emoji, {required bool keepOpen}) {
    if (!widget.onEmoji(emoji.glyph)) {
      Navigator.pop(context);
      return;
    }
    widget.controller.useEmoji(emoji.glyph);
    if (!keepOpen) Navigator.pop(context);
  }

  Widget _body(BloatThemeData theme) => switch (_tab) {
    ExpressionTab.emoji => EmojiBrowser(
      key: const ValueKey('emoji-browser'),
      recent: _recents.emoji,
      onChoose: _chooseEmoji,
    ),
    ExpressionTab.stickers => switch (widget.stickersUnavailable) {
      final String reason => Center(
        key: const ValueKey('stickers-unavailable'),
        child: Text(
          reason,
          textAlign: TextAlign.center,
          style: theme.text.small,
        ),
      ),
      null => StickerBrowser(
        key: const ValueKey('sticker-browser'),
        controller: widget.controller,
        roomId: widget.roomId,
        threadRootId: widget.threadRootId,
        // Fetched on the first visit and kept while switching tabs.
        catalog: _catalog ??= widget.controller.stickerPacks(widget.roomId),
        previews: _previews,
        recent: _recents.stickers,
        onBusy: (busy) => setState(() => _busy = busy),
      ),
    },
  };

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return PopScope(
      canPop: !_busy,
      child: BloatDialog(
        content: SizedBox(
          width: 460,
          height: _stickers ? 444 : 400,
          child: Semantics(
            namesRoute: true,
            explicitChildNodes: true,
            label: _stickers ? 'Emoji and stickers' : 'Emoji',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_stickers) ...[
                  Center(
                    child: GlassSegmentedControl<ExpressionTab>(
                      key: const ValueKey('expression-tabs'),
                      semanticLabel: 'Show emoji or stickers',
                      segments: const {
                        ExpressionTab.emoji: Text('Emoji'),
                        ExpressionTab.stickers: Text('Stickers'),
                      },
                      selected: _tab,
                      onChanged: _busy
                          ? null
                          : (tab) {
                              setState(() => _tab = tab);
                              widget.onTabChanged?.call(tab);
                            },
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                Expanded(child: _body(theme)),
              ],
            ),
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
