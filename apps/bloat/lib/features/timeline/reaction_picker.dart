import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException;
import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/mobile_sheet.dart';
import '../../app/native_widgets.dart';

/// The default quick reactions and their spoken names.
const quickMessageReactions = {
  '👍': 'thumbs up',
  '❤️': 'heart',
  '😂': 'tears of joy',
  '🎉': 'party popper',
  '👀': 'eyes',
  '✅': 'check mark',
};

/// More quick reactions than this are hard to scan.
const maxQuickReactions = 10;

/// The quick reaction row: the account's recent reactions, then the
/// defaults it has not used recently, at most [maxQuickReactions].
List<String> quickReactions(Iterable<String> recent) => {
  ...recent,
  ...quickMessageReactions.keys,
}.take(maxQuickReactions).toList(growable: false);

/// How a quick reaction button is announced. A screen reader names an emoji
/// without a default label itself.
String quickReactionLabel(String emoji, {required bool selected}) =>
    '${selected ? "Remove" : "React with"} '
    '${quickMessageReactions[emoji] ?? emoji}';

typedef ReactionEmoji = ({
  String glyph,
  String name,
  String group,
  String search,
  bool variant,
});

const _aliases = {
  '👍': 'thumbsup +1 like',
  '👎': 'thumbsdown -1 dislike',
  '😂': 'joy lol laugh',
  '🤣': 'rofl lol',
  '🎉': 'tada party celebrate',
  '❤️': 'love heart',
  '🙏': 'pray thanks please',
  '✅': 'check done yes',
  '💯': '100 perfect',
  '💩': 'poop',
  '🔥': 'lit',
  '🤔': 'hmm',
  '😊': 'blush',
  '😢': 'cry',
};

Future<List<ReactionEmoji>> loadReactionEmoji(AssetBundle bundle) =>
    bundle.loadStructuredData('assets/emoji/emoji-test.txt', (source) async {
      final entries = <ReactionEmoji>[];
      final row = RegExp(
        r';\s*(?:fully-qualified|component)\s+# (\S+) E[\d.]+ (.+)$',
      );
      var group = '';
      for (final line in const LineSplitter().convert(source)) {
        if (line.startsWith('# group: ')) {
          group = line.substring(9);
          continue;
        }
        final match = row.firstMatch(line);
        if (match == null) continue;
        final glyph = match[1]!, name = match[2]!;
        final base = String.fromCharCodes(
          glyph.runes.where((rune) => rune < 0x1f3fb || rune > 0x1f3ff),
        );
        entries.add((
          glyph: glyph,
          name: name,
          group: group,
          search: '${name.toLowerCase()} ${_aliases[base] ?? ''}',
          variant: group != 'Component' && base != glyph,
        ));
      }
      return entries;
    });

const _emojiFont = MethodChannel('dev.slopbot.bloat/emoji');
Set<int>? _missingBases;

// The Unicode catalog can include emoji newer than the installed iOS font.
// Check the base symbols once, including the bases of skin-tone variants.
Future<Set<int>> _missingGlyphs(List<ReactionEmoji> entries) async {
  final bases = {for (final emoji in entries) emoji.glyph.runes.first}
      .where((base) => base >= 0x1f000 && base <= 0x1faff)
      .toList();
  try {
    return (await _emojiFont.invokeListMethod<int>(
      'missingBases',
      bases,
    ))!.toSet();
  } on MissingPluginException {
    return {};
  }
}

/// The emoji catalog, without emoji the iOS font cannot draw when [checkFont].
Future<List<ReactionEmoji>> loadShownEmoji(
  AssetBundle bundle, {
  required bool checkFont,
}) async {
  final entries = await loadReactionEmoji(bundle);
  if (!checkFont) return entries;
  final missing = _missingBases ??= await _missingGlyphs(entries);
  return entries.where((e) => !missing.contains(e.glyph.runes.first)).toList();
}

/// Matches words and colon-delimited aliases against the same catalog in
/// the composer and reaction picker. Pasted emoji always match themselves.
List<ReactionEmoji> searchEmoji(
  List<ReactionEmoji> entries,
  String query, {
  required bool variants,
}) {
  final separators = RegExp(r'[:_\s]+');
  final normalized = query.toLowerCase().replaceAll(separators, ' ').trim();
  final words = normalized.split(' ');
  final matches = <ReactionEmoji>[];
  for (final emoji in entries) {
    if (emoji.glyph == query) return [emoji];
    if (normalized.isEmpty ||
        (!variants && emoji.variant) ||
        !words.every(emoji.search.contains)) {
      continue;
    }
    // "medium skin tone" also matches "medium-light skin tone".
    // Put the exact name first for keyboard submission.
    if (emoji.name.toLowerCase().replaceAll(separators, ' ') == normalized) {
      matches.insert(0, emoji);
    } else {
      matches.add(emoji);
    }
  }
  return matches;
}

class ReactionPicker extends StatefulWidget {
  const ReactionPicker({super.key, required this.selected, this.sheet = false});
  final Set<String> selected;
  final bool sheet;
  @override
  State<ReactionPicker> createState() => _ReactionPickerState();
}

class _ReactionPickerState extends State<ReactionPicker> {
  AssetBundle? _bundle;
  late Future<List<ReactionEmoji>> _catalog;
  final _search = TextEditingController();
  final _scroll = ScrollController();
  String _group = 'Smileys & Emotion';
  bool _showVariants = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bundle = DefaultAssetBundle.of(context);
    if (!identical(bundle, _bundle)) {
      _bundle = bundle;
      _catalog = _loadCatalog(bundle);
    }
  }

  Future<List<ReactionEmoji>> _loadCatalog(AssetBundle bundle) =>
      loadShownEmoji(bundle, checkFont: widget.sheet);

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

  @override
  Widget build(BuildContext context) => FutureBuilder<List<ReactionEmoji>>(
    future: _catalog,
    builder: (context, snapshot) {
      final entries = snapshot.data ?? const <ReactionEmoji>[];
      final query = _search.text.trim();
      Iterable<ReactionEmoji> matches(String text) => text.isEmpty
          ? entries.where(
              (emoji) =>
                  emoji.group == _group && (_showVariants || !emoji.variant),
            )
          : searchEmoji(entries, text, variants: true);
      bool canUseText(String text) =>
          text.isNotEmpty &&
          text.characters.length <= 16 &&
          utf8.encode(text).length <= 128 &&
          !text.contains(RegExp(r'[\x00-\x1f\x7f-\x9f]'));
      final searching = query.isNotEmpty;
      final results = matches(query).toList(growable: false);
      final custom = canUseText(query);
      void choose(String glyph) => Navigator.pop(context, glyph);
      void submit(String value) {
        final text = value.trim();
        final first = matches(text).firstOrNull;
        if (first != null) {
          choose(first.glyph);
        } else if (!widget.sheet && canUseText(text)) {
          choose(text);
        }
      }

      final customButton = BloatTextButton(
        onPressed: () => choose(query),
        child: const Text('Use as text reaction'),
      );
      final browser = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.sheet)
            MobileSheetHeader(
              closeLabel: 'Close emoji picker',
              child: CupertinoSearchTextField(
                controller: _search,
                placeholder: 'Search emoji',
                onChanged: (_) => _update(() {}),
                onSubmitted: submit,
              ),
            )
          else
            BloatTextField(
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
              onSubmitted: submit,
            ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: searching
                ? Text(
                    '${results.length} ${results.length == 1 ? 'match' : 'matches'}',
                    style: BloatTheme.of(context).text.small,
                  )
                : Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      BloatMenuButton<String>(
                        tooltip: 'Emoji category',
                        itemBuilder: (_) => [
                          for (final group
                              in entries.map((e) => e.group).toSet())
                            BloatMenuItem(value: group, child: Text(group)),
                        ],
                        onSelected: (group) => _update(() => _group = group),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(_group),
                            const SizedBox(width: 5),
                            const Icon(CupertinoIcons.chevron_down, size: 12),
                          ],
                        ),
                      ),
                      if (_group == 'People & Body')
                        BloatTextButton(
                          onPressed: () =>
                              _update(() => _showVariants = !_showVariants),
                          child: Text(
                            _showVariants
                                ? 'Hide skin tones'
                                : 'Show skin tones',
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
                          setState(() => _catalog = _loadCatalog(_bundle!)),
                      child: const Text('Retry loading emoji'),
                    ),
                  )
                : !snapshot.hasData
                ? const Center(child: BloatProgress())
                : results.isEmpty
                ? const Center(child: Text('No matching emoji'))
                : LayoutBuilder(
                    builder: (context, bounds) => GridView.builder(
                      controller: _scroll,
                      itemCount: results.length,
                      gridDelegate: widget.sheet
                          ? SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: math.max(
                                1,
                                (bounds.maxWidth / 44).floor(),
                              ),
                              mainAxisExtent: 46,
                            )
                          : const SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: 43,
                              mainAxisExtent: 40,
                            ),
                      itemBuilder: (context, index) {
                        final emoji = results[index];
                        final selected = widget.selected.contains(emoji.glyph);
                        final label = selected
                            ? 'Remove ${emoji.name}'
                            : emoji.name;
                        return GlassTooltip(
                          message: label,
                          excludeFromSemantics: true,
                          child: Semantics(
                            label: label,
                            selected: selected,
                            child: CupertinoButton(
                              key: ValueKey(emoji.glyph),
                              padding: EdgeInsets.zero,
                              minimumSize: Size.zero,
                              color: selected
                                  ? BloatTheme.of(context).colors.selection
                                  : null,
                              onPressed: () => choose(emoji.glyph),
                              child: ExcludeSemantics(
                                child: Text(
                                  emoji.glyph,
                                  style: const TextStyle(fontSize: 24),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
          if (widget.sheet && custom) customButton,
        ],
      );
      if (widget.sheet) {
        return MobileSheetSurface(
          key: const ValueKey('emoji-sheet'),
          material: GlassMaterial.clear,
          width: 600,
          height: 364,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 14, 12),
            child: browser,
          ),
        );
      }
      return BloatDialog(
        title: const Text('React to message'),
        content: SizedBox(width: 420, height: 358, child: browser),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          if (custom) customButton,
        ],
      );
    },
  );
}
