import 'dart:async';

import 'package:flutter/services.dart';
import 'package:glass/glass.dart';

import '../../app/native_widgets.dart';
import 'code_highlighting.dart';

/// One selectable paragraph for the entire source, with separate, non-selectable
/// chrome. Keeping lines together preserves indentation and blank lines on copy.
class MessageCodeBlock extends StatefulWidget {
  const MessageCodeBlock({
    super.key,
    required this.code,
    required this.style,
    this.language,
  });
  final String code;
  final String? language;
  final TextStyle style;

  @override
  State<MessageCodeBlock> createState() => _MessageCodeBlockState();
}

class _MessageCodeBlockState extends State<MessageCodeBlock> {
  final _scroll = ScrollController();
  CodeHighlightJob? _job;
  CodeHighlight? _highlight;
  late String _language;
  Timer? _copiedTimer;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    _language = codeLanguage(widget.language);
    _start();
  }

  @override
  void didUpdateWidget(covariant MessageCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.code != oldWidget.code ||
        widget.language != oldWidget.language) {
      _language = codeLanguage(widget.language);
      _copiedTimer?.cancel();
      _copied = false;
      _start();
      if (_scroll.hasClients) _scroll.jumpTo(0);
    }
  }

  void _start() {
    _job?.cancel();
    _highlight = null;
    final job = _job = CodeHighlightJob(widget.code, _language);
    unawaited(
      job.result.then((value) {
        if (mounted && _job == job && value != null) {
          setState(() => _highlight = value);
        }
      }),
    );
  }

  Future<void> _copy() async {
    final source = widget.code;
    try {
      await Clipboard.setData(ClipboardData(text: source));
      if (!mounted || widget.code != source) return;
      _copiedTimer?.cancel();
      setState(() => _copied = true);
      _copiedTimer = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copied = false);
      });
    } catch (_) {
      if (mounted) {
        showBloatNotice(context, 'Could not copy code. Please try again.');
      }
    }
  }

  @override
  void dispose() {
    _job?.cancel();
    _copiedTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // One Dark Vivid is an editor palette: keep its solid surface and colours
    // together, including when the surrounding chat uses a light theme.
    const foreground = Color(0xffbbbbbb);
    const background = Color(0xff282c34);
    const chrome = Color(0xff22262e);
    const border = Color(0xff414752);
    const muted = Color(0xffa1a9b7);
    final style = TextStyle(
      fontFamily: bloatMonospaceFamily,
      fontFamilyFallback: bloatMonospaceFallback,
      fontSize: widget.style.fontSize ?? 14,
      height: 1.55,
      color: foreground,
    );
    final strut = StrutStyle.fromTextStyle(style, forceStrutHeight: true);
    final lines = '\n'.allMatches(widget.code).length + 1;
    final detected = _highlight?.language;
    final label = _language == 'auto' && detected != null
        ? '${codeLanguages[detected] ?? 'Code'} · Auto'
        : codeLanguages[_language]!;
    return CupertinoTheme(
      data: CupertinoTheme.of(context).copyWith(brightness: Brightness.dark),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: background,
            border: Border.all(color: border),
            borderRadius: BorderRadius.circular(8),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SelectionContainer.disabled(
                  child: ColoredBox(
                    color: chrome,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: BloatMenuButton<String>(
                                tooltip: 'Code language',
                                onSelected: (language) => setState(() {
                                  _language = language;
                                  _start();
                                }),
                                itemBuilder: (_) => [
                                  for (final entry in codeLanguages.entries)
                                    BloatMenuItem(
                                      value: entry.key,
                                      searchLabel: entry.value,
                                      child: Row(
                                        children: [
                                          Expanded(child: Text(entry.value)),
                                          if (entry.key == _language)
                                            const Icon(
                                              CupertinoIcons.checkmark,
                                              size: 13,
                                            ),
                                        ],
                                      ),
                                    ),
                                ],
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        label,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: muted,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                    Icon(
                                      CupertinoIcons.chevron_down,
                                      size: 9,
                                      color: muted,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          GlassButton(
                            style: GlassButtonStyle.plain,
                            size: GlassControlSize.small,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 5,
                            ),
                            semanticLabel: _copied
                                ? 'Code copied'
                                : 'Copy code',
                            onPressed: () => unawaited(_copy()),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _copied
                                      ? CupertinoIcons.checkmark
                                      : CupertinoIcons.doc_on_doc,
                                  size: 12,
                                  color: muted,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  _copied ? 'Copied' : 'Copy',
                                  style: TextStyle(fontSize: 11, color: muted),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Container(height: .5, color: border),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SelectionContainer.disabled(
                        child: ExcludeSemantics(
                          child: IgnorePointer(
                            child: Container(
                              padding: const EdgeInsets.only(
                                left: 12,
                                right: 12,
                              ),
                              decoration: BoxDecoration(
                                border: Border(
                                  right: BorderSide(color: border, width: .5),
                                ),
                              ),
                              child: Text(
                                [
                                  for (var line = 1; line <= lines; line++)
                                    '$line',
                                ].join('\n'),
                                key: const ValueKey('code-line-numbers'),
                                textAlign: TextAlign.right,
                                style: style.copyWith(color: muted),
                                strutStyle: strut,
                              ),
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: CupertinoScrollbar(
                          controller: _scroll,
                          scrollbarOrientation: ScrollbarOrientation.bottom,
                          child: SingleChildScrollView(
                            controller: _scroll,
                            primary: false,
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Text.rich(
                              TextSpan(
                                children: [
                                  if (_highlight == null)
                                    TextSpan(text: widget.code)
                                  else
                                    for (final token in _highlight!.tokens)
                                      TextSpan(
                                        text: token.text,
                                        style: TextStyle(
                                          color: _tokenColor(
                                            token.scope,
                                            foreground,
                                            language: detected,
                                          ),
                                        ),
                                      ),
                                ],
                              ),
                              key: const ValueKey('code-source'),
                              style: style,
                              strutStyle: strut,
                              textDirection: TextDirection.ltr,
                              softWrap: false,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Color _tokenColor(String? scope, Color fallback, {String? language}) {
  // Android Studio / JetBrains One Dark Vivid colour roles, adapted from:
  // https://github.com/one-dark/jetbrains-one-dark-theme/blob/1bd06dbd827bd78c97b9662c19e5c1fd64469ec9/src/main/resources/one_dark_vivid.xml
  // ISC attribution is included in licenses/source-assets/manifest.json.
  // These are lexical scopes, not an IDE's semantic symbol resolution.
  final category = switch (scope) {
    final String value when value.startsWith('title.class') => 'type',
    final String value when value.startsWith('variable.constant') => 'constant',
    _ => scope?.split('.').first,
  };
  return switch (category) {
    'keyword' when language == 'json' => const Color(0xffd19a66),
    'keyword' || 'doctag' => const Color(0xffd55fde),
    'string' || 'addition' => const Color(0xff89ca78),
    'regexp' || 'built_in' || 'char' => const Color(0xff2bbac5),
    'comment' || 'quote' => const Color(0xff5c6370),
    'number' ||
    'symbol' ||
    'bullet' ||
    'constant' ||
    'params' ||
    'attribute' => const Color(0xffd19a66),
    'literal' =>
      language == 'json' ? const Color(0xffd19a66) : const Color(0xffd55fde),
    'title' || 'section' => const Color(0xff61afef),
    'type' ||
    'class' ||
    'meta' ||
    'selector-class' ||
    'selector-id' => const Color(0xffe5c07b),
    'attr' ||
    'property' ||
    'tag' ||
    'name' ||
    'selector-tag' ||
    'deletion' => const Color(0xffef596f),
    _ => fallback,
  };
}

/// Inline code relative to the surrounding text. A monospace face looks larger
/// than the proportional one at the same size.
const inlineCodeScale = .9;

/// Short inline code as a small rounded chip in the code font. The chip sits
/// on the text baseline and stays within the line height, and its text is
/// selectable and copies as the code alone.
class MessageInlineCode extends StatelessWidget {
  const MessageInlineCode({super.key, required this.code, required this.style});
  final String code;

  /// The surrounding message style, including any bold or italic markup.
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.text.withValues(alpha: .06),
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Text(
          code,
          style: style.copyWith(
            fontFamily: bloatMonospaceFamily,
            fontFamilyFallback: bloatMonospaceFallback,
            fontSize: (style.fontSize ?? 14) * inlineCodeScale,
            height: 1.35,
          ),
        ),
      ),
    );
  }
}
