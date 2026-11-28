import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart' show HardwareKeyboard;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../platform/mobile_platform.dart';
import '../timeline/reaction_picker.dart'
    show ReactionEmoji, loadShownEmoji, searchEmoji;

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
  _EmojiCatalog(List<ReactionEmoji> all, List<String> saved)
    : entries = [
        for (final emoji in all)
          if (emojiGroups.containsKey(emoji.group)) emoji,
      ] {
    final byGlyph = {for (final emoji in entries) emoji.glyph: emoji};
    recent = [for (final glyph in saved) ?byGlyph[glyph]];
  }
  final List<ReactionEmoji> entries;
  late final List<ReactionEmoji> recent;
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
    widget.recent,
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

  String _activeGroup(_EmojiCatalog? catalog) =>
      _group == recentEmojiGroup && catalog?.recent.isNotEmpty != true
      ? 'Smileys & Emotion'
      : _group;

  bool _asksForTone(String text) => RegExp(
    r'\b(skin|tones?)\b',
    caseSensitive: false,
  ).hasMatch(text.replaceAll('_', ' '));

  List<ReactionEmoji> _results(_EmojiCatalog catalog, String query) {
    if (query.isEmpty) {
      final group = _activeGroup(catalog);
      if (group == recentEmojiGroup) return catalog.recent;
      return [
        for (final emoji in catalog.entries)
          if (emoji.group == group && (_showVariants || !emoji.variant)) emoji,
      ];
    }
    return searchEmoji(
      catalog.entries,
      query,
      variants: _showVariants || _asksForTone(query),
    );
  }

  Widget _groupBar(
    BloatThemeData theme,
    String selected, {
    required bool hasRecent,
  }) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (final MapEntry(key: group, value: icon) in emojiGroups.entries)
          if (group != recentEmojiGroup || hasRecent)
            GlassTooltip(
              message: group,
              excludeFromSemantics: true,
              child: Semantics(
                button: true,
                selected: group == selected,
                label: group,
                child: CupertinoButton(
                  key: ValueKey('emoji-group-$group'),
                  padding: const EdgeInsets.all(6),
                  minimumSize: const Size(32, 30),
                  borderRadius: BorderRadius.circular(6),
                  color: group == selected ? theme.colors.mutedSurface : null,
                  onPressed: () => _update(() => _group = group),
                  child: Icon(
                    icon,
                    size: 17,
                    color: group == selected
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
    return LayoutBuilder(
      builder: (context, bounds) => FutureBuilder<_EmojiCatalog>(
        future: _catalog,
        builder: (context, snapshot) {
          final catalog = snapshot.data;
          final query = _search.text.trim();
          final searching = query.isNotEmpty;
          final compact = bounds.maxHeight < 220;
          final hasRecent = catalog?.recent.isNotEmpty == true;
          final group = _activeGroup(catalog);
          final results = catalog == null
              ? const <ReactionEmoji>[]
              : _results(catalog, query);
          final tones = searching
              ? !_asksForTone(query)
              : group == 'People & Body';
          final field = BloatTextField(
            key: const ValueKey('emoji-search'),
            controller: _search,
            autofocus: !mobilePlatform,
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
            onSubmitted: (text) {
              if (catalog == null) return;
              final first = _results(catalog, text.trim()).firstOrNull;
              if (first != null) widget.onChoose(first, keepOpen: false);
            },
          );
          final toggle = BloatTextButton(
            key: const ValueKey('emoji-skin-tones'),
            onPressed: () => _update(() => _showVariants = !_showVariants),
            child: Text(_showVariants ? 'Hide skin tones' : 'Show skin tones'),
          );
          final label = Text(
            searching
                ? '${results.length} ${results.length == 1 ? 'match' : 'matches'}'
                : group,
            style: theme.text.small,
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: field),
                  if (compact && !searching)
                    BloatMenuButton<String>(
                      tooltip: 'Emoji category',
                      itemBuilder: (_) => [
                        for (final name in emojiGroups.keys)
                          if (name != recentEmojiGroup || hasRecent)
                            BloatMenuItem(value: name, child: Text(name)),
                      ],
                      onSelected: (name) => _update(() => _group = name),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            emojiGroups[group],
                            semanticLabel: group,
                            size: 18,
                          ),
                          const Icon(CupertinoIcons.chevron_down, size: 12),
                        ],
                      ),
                    ),
                  if (compact && tones) toggle,
                ],
              ),
              const SizedBox(height: 4),
              if (!compact) ...[
                if (!searching) _groupBar(theme, group, hasRecent: hasRecent),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Expanded(child: label),
                      if (tones) toggle,
                    ],
                  ),
                ),
              ],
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
      ),
    );
  }
}
