import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart' show HardwareKeyboard;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../timeline/reaction_picker.dart' show ReactionEmoji, loadShownEmoji;

const recentEmojiGroup = 'Recently used';

/// The browsable Unicode groups. Components such as bare skin-tone swatches
/// and hair styles are not useful on their own, so they are left out.
const emojiGroups = <String, IconData>{
  recentEmojiGroup: CupertinoIcons.clock,
  'Smileys & Emotion': CupertinoIcons.smiley,
  'People & Body': CupertinoIcons.hand_raised,
  'Animals & Nature': CupertinoIcons.paw,
  'Food & Drink': CupertinoIcons.cart,
  'Travel & Places': CupertinoIcons.car,
  'Activities': CupertinoIcons.sportscourt,
  'Objects': CupertinoIcons.lightbulb,
  'Symbols': CupertinoIcons.heart,
  'Flags': CupertinoIcons.flag,
};

typedef EmojiChoice = void Function(
  ReactionEmoji emoji, {
  required bool keepOpen,
});

class _EmojiCatalog {
  _EmojiCatalog(List<ReactionEmoji> all)
    : entries = [
        for (final emoji in all)
          if (emojiGroups.containsKey(emoji.group)) emoji,
      ] {
    for (final emoji in entries) {
      byGlyph[emoji.glyph] = emoji;
    }
  }
  final List<ReactionEmoji> entries;
  final byGlyph = <String, ReactionEmoji>{};
}

/// Searches and browses emoji by group. Choosing one calls [onChoose]; with
/// Shift held the picker stays open so several can be inserted.
class EmojiBrowser extends StatefulWidget {
  const EmojiBrowser({super.key, required this.recent, required this.onChoose});

  /// Recently used glyphs, most recent first, as they were when the picker
  /// opened. They do not reorder under the pointer while it stays open.
  final List<String> recent;
  final EmojiChoice onChoose;

  @override
  State<EmojiBrowser> createState() => _EmojiBrowserState();
}

class _EmojiBrowserState extends State<EmojiBrowser> {
  AssetBundle? _bundle;
  late Future<_EmojiCatalog> _catalog;
  final _search = TextEditingController();
  final _scroll = ScrollController();
  late String _group = widget.recent.isEmpty
      ? 'Smileys & Emotion'
      : recentEmojiGroup;
  bool _showVariants = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bundle = DefaultAssetBundle.of(context);
    if (!identical(bundle, _bundle)) {
      _bundle = bundle;
      _catalog = _load(bundle);
    }
  }

  Future<_EmojiCatalog> _load(AssetBundle bundle) async => _EmojiCatalog(
    await loadShownEmoji(
      bundle,
      checkFont: defaultTargetPlatform == TargetPlatform.iOS,
    ),
  );

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _update(VoidCallback change) {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(change);
  }

  List<ReactionEmoji> _results(_EmojiCatalog catalog) {
    final query = _search.text.trim();
    if (query.isEmpty) {
      if (_group == recentEmojiGroup) {
        return [
          for (final glyph in widget.recent)
            catalog.byGlyph[glyph] ??
                (
                  glyph: glyph,
                  name: glyph,
                  group: recentEmojiGroup,
                  search: '',
                  variant: false,
                ),
        ];
      }
      return [
        for (final emoji in catalog.entries)
          if (emoji.group == _group && (_showVariants || !emoji.variant)) emoji,
      ];
    }
    final lower = query.toLowerCase();
    final tokens = lower
        .replaceAll(RegExp('[:_]'), ' ')
        .trim()
        .split(RegExp(r'\s+'));
    // Skin tones would repeat most people and hands five more times.
    final tones =
        _showVariants || lower.contains('skin') || lower.contains('tone');
    return [
      for (final emoji in catalog.entries)
        if (emoji.glyph == query ||
            (tokens.first.isNotEmpty &&
                (tones || !emoji.variant) &&
                tokens.every(emoji.search.contains)))
          emoji,
    ];
  }

  Widget _groupBar(BloatThemeData theme) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (final MapEntry(key: group, value: icon) in emojiGroups.entries)
          if (group != recentEmojiGroup || widget.recent.isNotEmpty)
            GlassTooltip(
              message: group,
              excludeFromSemantics: true,
              child: Semantics(
                button: true,
                selected: group == _group,
                label: group,
                child: CupertinoButton(
                  key: ValueKey('emoji-group-$group'),
                  padding: const EdgeInsets.all(6),
                  minimumSize: const Size(32, 30),
                  borderRadius: BorderRadius.circular(6),
                  color: group == _group ? theme.colors.mutedSurface : null,
                  onPressed: () => _update(() => _group = group),
                  child: Icon(
                    icon,
                    size: 17,
                    color: group == _group
                        ? theme.colors.text
                        : theme.colors.secondaryText,
                  ),
                ),
              ),
            ),
      ],
    ),
  );

  Widget _tile(ReactionEmoji emoji) => GlassTooltip(
    message: emoji.name,
    excludeFromSemantics: true,
    child: Semantics(
      button: true,
      label: 'Insert ${emoji.name}',
      child: CupertinoButton(
        key: ValueKey('emoji-${emoji.glyph}'),
        padding: EdgeInsets.zero,
        minimumSize: Size.zero,
        borderRadius: BorderRadius.circular(6),
        onPressed: () => widget.onChoose(
          emoji,
          keepOpen: HardwareKeyboard.instance.isShiftPressed,
        ),
        child: ExcludeSemantics(
          child: Text(emoji.glyph, style: const TextStyle(fontSize: 24)),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return FutureBuilder<_EmojiCatalog>(
      future: _catalog,
      builder: (context, snapshot) {
        final catalog = snapshot.data;
        final searching = _search.text.trim().isNotEmpty;
        final results = catalog == null
            ? const <ReactionEmoji>[]
            : _results(catalog);
        final tones = searching || _group == 'People & Body';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BloatTextField(
              key: const ValueKey('emoji-search'),
              controller: _search,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              label: 'Search emoji',
              showLabel: false,
              placeholder: 'Search emoji',
              leading: const Icon(CupertinoIcons.search, size: 16),
              trailing: searching
                  ? BloatIconButton(
                      tooltip: 'Clear search',
                      icon: const Icon(CupertinoIcons.xmark_circle, size: 16),
                      onPressed: () => _update(_search.clear),
                    )
                  : null,
              onChanged: (_) => _update(() {}),
              onSubmitted: (_) {
                if (results.isNotEmpty) {
                  widget.onChoose(results.first, keepOpen: false);
                }
              },
            ),
            const SizedBox(height: 6),
            if (!searching) _groupBar(theme),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      searching
                          ? '${results.length} '
                                '${results.length == 1 ? 'match' : 'matches'}'
                          : _group,
                      style: theme.text.small,
                    ),
                  ),
                  if (tones)
                    BloatTextButton(
                      key: const ValueKey('emoji-skin-tones'),
                      onPressed: () =>
                          _update(() => _showVariants = !_showVariants),
                      child: Text(
                        _showVariants ? 'Hide skin tones' : 'Show skin tones',
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: snapshot.hasError
                  ? Center(
                      child: BloatTextButton(
                        onPressed: () =>
                            setState(() => _catalog = _load(_bundle!)),
                        child: const Text('Retry loading emoji'),
                      ),
                    )
                  : catalog == null
                  ? const Center(child: BloatActivityIndicator())
                  : results.isEmpty
                  ? const Center(child: Text('No matching emoji'))
                  : GridView.builder(
                      key: const ValueKey('emoji-grid'),
                      controller: _scroll,
                      itemCount: results.length,
                      gridDelegate:
                          const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 43,
                            mainAxisExtent: 40,
                          ),
                      itemBuilder: (context, index) => _tile(results[index]),
                    ),
            ),
          ],
        );
      },
    );
  }
}
