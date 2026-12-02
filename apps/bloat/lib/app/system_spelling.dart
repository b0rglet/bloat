import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})');
final _backticks = RegExp('`+');

/// Code in a Markdown message, which is not prose to spell check: fenced
/// blocks, including one still being typed, and inline code spans.
List<TextRange> markdownCodeRanges(String text) {
  final blocks = <TextRange>[];
  String? fence;
  var fenceStart = 0, offset = 0;
  for (final line in text.split('\n')) {
    final end = offset + line.length;
    final match = _fence.firstMatch(line);
    final marker = match?.group(1);
    final rest = match == null ? '' : line.substring(match.end);
    if (fence == null) {
      // A backtick fence's info string cannot itself contain a backtick.
      if (marker != null && !(marker.startsWith('`') && rest.contains('`'))) {
        fence = marker;
        fenceStart = offset;
      }
    } else if (marker != null &&
        marker[0] == fence[0] &&
        marker.length >= fence.length &&
        rest.trim().isEmpty) {
      blocks.add(TextRange(start: fenceStart, end: end));
      fence = null;
    }
    offset = end + 1;
  }
  if (fence != null) blocks.add(TextRange(start: fenceStart, end: text.length));
  final ranges = <TextRange>[];
  var from = 0;
  for (final block in [...blocks, null]) {
    ranges.addAll(_codeSpans(text, from, block?.start ?? text.length));
    if (block != null) {
      ranges.add(block);
      from = block.end;
    }
  }
  return ranges;
}

/// A run of backticks opens a span that the next run of the same length
/// closes; an unmatched run is literal text.
Iterable<TextRange> _codeSpans(String text, int start, int end) sync* {
  final runs = _backticks.allMatches(text.substring(start, end)).toList();
  var i = 0;
  while (i < runs.length) {
    final width = runs[i].end - runs[i].start;
    var j = i + 1;
    while (j < runs.length && runs[j].end - runs[j].start != width) {
      j++;
    }
    if (j == runs.length) {
      i++;
      continue;
    }
    yield TextRange(start: start + runs[i].start, end: start + runs[j].end);
    i = j + 1;
  }
}

/// The macOS spell checker for a Flutter text field. macOS picks languages
/// from the user's spelling settings, as in its own text views, so the
/// field's locale is not used. Corrections are slow to find, so they are
/// fetched only for a word the user right-clicks.
class SystemSpellCheckService implements SpellCheckService {
  final spelling = const DesktopServices().spelling;
  int _latest = 0;
  bool _unavailable = false;

  @override
  Future<List<SuggestionSpan>?> fetchSpellCheckSuggestions(
    Locale locale,
    String text,
  ) async {
    if (_unavailable) return null;
    final request = ++_latest;
    final List<TextRange> misspelled;
    try {
      misspelled = await spelling.check(text);
    } on DesktopException catch (error) {
      // Without a registered native implementation, as in widget tests, the
      // field has no spell checker, like a platform that lacks one.
      if (error.code != DesktopErrorCode.unsupported) rethrow;
      _unavailable = true;
      return null;
    }
    // A newer edit is being checked; its result replaces this one.
    if (request != _latest) return null;
    final code = markdownCodeRanges(text);
    return [
      for (final word in misspelled)
        if (!code.any((c) => c.start < word.end && word.start < c.end))
          SuggestionSpan(word, const []),
    ];
  }
}

/// The context menu that Cupertino text fields show by default.
Widget fieldContextMenu(BuildContext context, EditableTextState field) =>
    SystemContextMenu.isSupportedByField(field)
    ? SystemContextMenu.editableText(editableTextState: field)
    : CupertinoAdaptiveTextSelectionToolbar.editableText(
        editableTextState: field,
      );

/// A right click selects the word under it. When that word is misspelled, the
/// menu leads with corrections and Ignore and Learn Spelling, as in AppKit.
Widget spellingContextMenu(
  BuildContext context,
  EditableTextState field, {
  required SystemSpellCheckService service,
  required VoidCallback onDictionaryChanged,
}) {
  final value = field.textEditingValue;
  final selection = value.selection;
  // Results for older text have stale ranges until the next check arrives.
  final current =
      field.spellCheckEnabled &&
      !field.widget.readOnly &&
      selection.isValid &&
      field.spellCheckResults?.spellCheckedText == value.text;
  final word = current
      ? field.findSuggestionSpanAtCursorIndex(selection.start)?.range
      : null;
  if (word == null ||
      selection.start < word.start ||
      selection.end > word.end) {
    return fieldContextMenu(context, field);
  }
  return _SpellingMenu(
    field: field,
    text: value.text,
    word: word,
    service: service,
    onDictionaryChanged: onDictionaryChanged,
  );
}

class _SpellingMenu extends StatefulWidget {
  const _SpellingMenu({
    required this.field,
    required this.text,
    required this.word,
    required this.service,
    required this.onDictionaryChanged,
  });
  final EditableTextState field;
  final String text;
  final TextRange word;
  final SystemSpellCheckService service;
  final VoidCallback onDictionaryChanged;

  @override
  State<_SpellingMenu> createState() => _SpellingMenuState();
}

class _SpellingMenuState extends State<_SpellingMenu> {
  static const _maxGuesses = 5;
  List<String>? _guesses;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    var guesses = const <String>[];
    try {
      guesses = await widget.service.spelling.guesses(widget.text, widget.word);
    } on DesktopException catch (error, stack) {
      _report(error, stack, 'while finding spelling corrections');
    }
    if (mounted) setState(() => _guesses = guesses.take(_maxGuesses).toList());
  }

  void _report(Object error, StackTrace stack, String context) =>
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'bloat',
          context: ErrorDescription(context),
        ),
      );

  void _correct(String guess) {
    final field = widget.field;
    if (!field.mounted) return;
    if (field.textEditingValue.text == widget.text) {
      field.userUpdateTextEditingValue(
        field.textEditingValue
            .replaced(widget.word, guess)
            .copyWith(
              selection: TextSelection.collapsed(
                offset: widget.word.start + guess.length,
              ),
            ),
        SelectionChangedCause.toolbar,
      );
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (field.mounted) {
          field.bringIntoView(field.textEditingValue.selection.extent);
        }
      });
    }
    field.hideToolbar();
  }

  Future<void> _remember(Future<void> Function(String) action) async {
    widget.field.hideToolbar();
    try {
      await action(widget.word.textInside(widget.text));
      widget.onDictionaryChanged();
    } on DesktopException catch (error, stack) {
      _report(error, stack, 'while updating the spelling dictionary');
    }
  }

  @override
  Widget build(BuildContext context) {
    // Corrections take a moment; the menu opens once they are known.
    final guesses = _guesses;
    if (guesses == null) return const SizedBox.shrink();
    final spelling = widget.service.spelling;
    return CupertinoAdaptiveTextSelectionToolbar.buttonItems(
      anchors: widget.field.contextMenuAnchors,
      buttonItems: [
        for (final guess in guesses)
          ContextMenuButtonItem(label: guess, onPressed: () => _correct(guess)),
        ContextMenuButtonItem(
          label: 'Ignore Spelling',
          onPressed: () => _remember(spelling.ignore),
        ),
        ContextMenuButtonItem(
          label: 'Learn Spelling',
          onPressed: () => _remember(spelling.learn),
        ),
        ...widget.field.contextMenuButtonItems,
      ],
    );
  }
}
