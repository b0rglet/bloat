import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:html/dom.dart' as html;
import 'package:html/parser.dart' as html;

import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/matrix_links.dart';
import '../../core/member_directory.dart';
import '../../core/models.dart' show concealedPreview;
import '../../platform/external_links.dart';
import 'inline_code.dart';
import 'markup_budget.dart';
import 'message_code_block.dart';

/// Native selectable spans, never a web view. HTML contributes only formatting;
/// no CSS, remote images, scripts or embedded media are loaded or executed.
class MessageText extends StatefulWidget {
  const MessageText({
    super.key,
    required this.body,
    required this.style,
    this.formattedBody,
    this.edited = false,
    this.onMessageLink,
    this.onWebLink,
    this.previewBackend,
    this.members,
    this.roomId,
  });
  final ConversationToolsBackend? previewBackend;
  final MemberDirectory? members;
  final String? roomId;
  final String body;
  final String? formattedBody;
  final TextStyle style;
  final bool edited;
  final ValueChanged<String>? onMessageLink, onWebLink;

  @override
  State<MessageText> createState() => _MessageTextState();
}

class _MessageTextState extends State<MessageText> {
  // Some clients send a slash-only line above the forwarded text. Limit the
  // display cleanup to that first line so paths, comments and code survive.
  static final _forwardSeparator = RegExp(
    r'^[ \t]*/{3,}[ \t]*\r?\n(?:[ \t]*\r?\n)*',
  );
  static final _slashLine = RegExp(r'^[ \t]*/{3,}[ \t]*$');

  static String _withoutForwardSeparator(String text) {
    final match = _forwardSeparator.matchAsPrefix(text);
    if (match == null) return text;
    final rest = text.substring(match.end);
    return rest.trim().isEmpty ? text : rest;
  }

  static const _discard = {
    'script',
    'style',
    'iframe',
    'object',
    'embed',
    'svg',
    'math',
    'img',
    'audio',
    'video',
    'source',
    'mx-reply',
    'template',
  };
  static const _blocks = {
    'p',
    'div',
    'pre',
    'blockquote',
    'ul',
    'ol',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'table',
    'tr',
  };
  final _recognizers = <TapGestureRecognizer>[];
  final _revealed = <String>{};
  List<InlineSpan>? _spans;
  int _nodes = 0, _linkCount = 0, _codeBlocks = 0, _inlineCode = 0;
  bool _truncated = false;
  Uri? _previewTarget;
  final _selection = _MessageSelectionDelegate();

  void _clear() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
    _spans = null;
    _previewTarget = null;
  }

  @override
  void didUpdateWidget(covariant MessageText oldWidget) {
    super.didUpdateWidget(oldWidget);
    final contentChanged =
        oldWidget.body != widget.body ||
        oldWidget.formattedBody != widget.formattedBody;
    if (contentChanged) {
      _revealed.clear();
    }
    if (contentChanged ||
        oldWidget.style != widget.style ||
        oldWidget.members != widget.members ||
        oldWidget.roomId != widget.roomId ||
        (oldWidget.onMessageLink == null) != (widget.onMessageLink == null)) {
      _clear();
    }
  }

  TapGestureRecognizer _tap(VoidCallback action) {
    final recognizer = TapGestureRecognizer()..onTap = action;
    _recognizers.add(recognizer);
    return recognizer;
  }

  InlineSpan _link(String label, String target, {TextStyle? style}) {
    if (label.trim().isEmpty) return TextSpan(text: label, style: style);
    final permalink = matrixPermalink(target);
    final matrix = permalink != null;
    final mention = matrix ? matrixMentionUser(permalink) : null;
    final textStyle = style ?? const TextStyle();
    if (mention != null) {
      final caption = label.trim();
      // Keep a historical name when the room no longer has a profile. An ID
      // or permalink used as the caption should identify the actual target.
      final fallback = caption == target || matrixPermalink(caption) != null
          ? mention
          : caption;
      if (_linkCount >= 32) return TextSpan(text: fallback, style: style);
      _linkCount++;
      return WidgetSpan(
        alignment: PlaceholderAlignment.baseline,
        baseline: TextBaseline.alphabetic,
        child: _UserMention(
          user: mention,
          fallback: fallback,
          room: widget.roomId,
          members: widget.members,
          style: widget.style.merge(style),
          onOpen: widget.onMessageLink == null
              ? null
              : () => widget.onMessageLink!(permalink!),
        ),
      );
    }
    final web = matrix ? null : externalWebUri(target);
    if (_linkCount >= 32 ||
        (matrix ? widget.onMessageLink == null : web == null)) {
      return TextSpan(text: label, style: style);
    }
    _linkCount++;
    // A fragment belongs to the reader's browser. Only the document URL
    // should be sent to the homeserver when the reader requests a preview.
    if (!matrix && web != null) _previewTarget ??= web.removeFragment();
    // A named HTML link cannot conceal its host behind a trusted label, nor a
    // Matrix link the room it opens: a label such as #support:example.org
    // could otherwise lead to any other room. A Matrix link whose room is not
    // recognized here shows the link itself.
    final String shown;
    if (matrix) {
      final destination = matrixLinkRoom(permalink) ?? permalink;
      final caption = label.trim();
      shown =
          caption == destination ||
              caption == target ||
              matrixPermalink(caption) == permalink
          ? label
          : '$label ($destination)';
    } else {
      shown = label != target && label != web!.host
          ? '$label (${web.host})'
          : label;
    }
    return TextSpan(
      text: shown,
      style: textStyle.copyWith(decoration: TextDecoration.underline),
      mouseCursor: SystemMouseCursors.click,
      recognizer: _tap(() {
        if (matrix) {
          widget.onMessageLink!(permalink);
        } else if (widget.onWebLink != null) {
          widget.onWebLink!(target);
        } else {
          openExternalWebLink(context, target);
        }
      }),
    );
  }

  List<InlineSpan> _plain(String value, {TextStyle? style, bool links = true}) {
    if (!links) return [TextSpan(text: value, style: style)];
    final result = <InlineSpan>[];
    var offset = 0;
    for (final match in matrixTextLinks(value).take(32)) {
      var link = match.group(0)!;
      // Trim by hand: the equivalent pattern backtracks quadratically over a
      // long punctuation run inside the link.
      var trimmed = link.length;
      while (trimmed > 0 && ',.;!?:'.contains(link[trimmed - 1])) {
        trimmed--;
      }
      link = link.substring(0, trimmed);
      for (final pair in const [('(', ')'), ('[', ']'), ('{', '}')]) {
        var excess =
            pair.$2.allMatches(link).length - pair.$1.allMatches(link).length;
        var end = link.length;
        while (excess > 0 && end > 0 && link[end - 1] == pair.$2) {
          end--;
          excess--;
        }
        link = link.substring(0, end);
      }
      result.add(
        TextSpan(text: value.substring(offset, match.start), style: style),
      );
      result.add(_link(link, link, style: style));
      offset = match.start + link.length;
    }
    result.add(TextSpan(text: value.substring(offset), style: style));
    return result;
  }

  List<InlineSpan> _node(
    html.Node node,
    TextStyle style,
    int depth, {
    bool code = false,
    String path = '',
    int ordinal = 1,
    List<InlineSpan> indent = const [],
  }) {
    if (++_nodes > 2048 || depth > 32) {
      _truncated = true;
      return const [];
    }
    // Lines inside a list item start at the item's text.
    late final lead = indent.isEmpty ? null : _ListIndent(indent, widget.style);
    if (node is html.Text) {
      return _plain(
        code ? node.data : node.data.replaceAll(RegExp(r'\s+'), ' '),
        style: style,
        links: !code,
      );
    }
    if (node is! html.Element || _discard.contains(node.localName)) {
      return const [];
    }
    final tag = node.localName!;
    if (tag == 'br') return [const TextSpan(text: '\n'), ?lead];
    if (tag == 'hr') {
      return [
        _BlockBreak(indent: lead),
        const TextSpan(text: '────────'),
        _BlockBreak(endsParagraph: true, indent: lead),
      ];
    }
    if (tag == 'span' && node.attributes.containsKey('data-mx-spoiler')) {
      final id = path;
      if (!_revealed.contains(id)) {
        final reason = node.attributes['data-mx-spoiler'] ?? '';
        return [
          WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: CupertinoButton(
              minimumSize: Size.zero,
              mouseCursor: SystemMouseCursors.click,
              padding: EdgeInsets.zero,
              onPressed: () => setState(() {
                _revealed.add(id);
                _clear();
              }),
              child: DefaultSelectionStyle.merge(
                mouseCursor: MouseCursor.defer,
                child: Text(
                  reason.isEmpty
                      ? '[Spoiler — reveal]'
                      : '[Spoiler: ${reason.substring(0, reason.length.clamp(0, 120))} — reveal]',
                  style: widget.style
                      .merge(style)
                      .copyWith(decoration: TextDecoration.underline),
                ),
              ),
            ),
          ),
        ];
      }
    }
    if (tag == 'a' &&
        !code &&
        node.querySelector('[data-mx-spoiler]') == null) {
      final label = StringBuffer();
      for (final child in node.nodes) {
        _anchorText(child, depth + 1, label);
      }
      return [
        _link(label.toString(), node.attributes['href'] ?? '', style: style),
      ];
    }
    // A message can contain many tiny fences. Bound the expensive panels;
    // additional fences still render as ordinary selectable monospace text.
    if (tag == 'pre' &&
        _codeBlocks < 8 &&
        node.querySelector('[data-mx-spoiler]') == null) {
      _codeBlocks++;
      final source = StringBuffer();
      for (final child in node.nodes) {
        _codeText(child, depth + 1, source);
      }
      final codeElement = node.querySelector('code');
      final hint = (codeElement?.classes ?? node.classes)
          .where((name) => name.startsWith('language-'))
          .firstOrNull
          ?.substring('language-'.length);
      // Markdown renderers terminate fenced code with one structural newline.
      // Keep all other whitespace, including intentional trailing blank lines.
      final text = source.toString().replaceAll('\r\n', '\n');
      return [
        _CodeBlockSpan(
          code: text.endsWith('\n') ? text.substring(0, text.length - 1) : text,
          language: hint,
          style: widget.style,
          indent: indent,
        ),
      ];
    }
    var next = style;
    if (const {
      'strong',
      'b',
      'h1',
      'h2',
      'h3',
      'h4',
      'h5',
      'h6',
    }.contains(tag)) {
      next = next.copyWith(fontWeight: FontWeight.w600);
    }
    if (tag == 'em' || tag == 'i' || tag == 'blockquote') {
      next = next.copyWith(fontStyle: FontStyle.italic);
    }
    if (tag == 's' || tag == 'del' || tag == 'strike') {
      next = next.copyWith(decoration: TextDecoration.lineThrough);
    }
    if (tag == 'u') next = next.copyWith(decoration: TextDecoration.underline);
    final isCode = code || tag == 'pre' || tag == 'code';
    if (isCode && !code) {
      next = next.copyWith(
        fontFamily: bloatMonospaceFamily,
        fontFamilyFallback: bloatMonospaceFallback,
        fontSize:
            (next.fontSize ?? widget.style.fontSize ?? 14) * inlineCodeScale,
      );
    }
    // Inline code stays text, so it wraps, selects and copies with the
    // sentence, and InlineCodeBoxes paints its box. Code past the bound, and
    // fences past the code block bound, are text in the code font alone.
    if (tag == 'code' && !code) {
      final inner = <InlineSpan>[];
      for (final (index, child) in node.nodes.indexed) {
        inner.addAll(
          _node(child, next, depth + 1, code: true, path: '$path.$index'),
        );
      }
      if (_inlineCode >= 32 ||
          inner.every((span) => span.toPlainText().trim().isEmpty)) {
        return inner;
      }
      _inlineCode++;
      return [inlineCodeGap, InlineCodeSpan(children: inner), inlineCodeGap];
    }
    final list = tag == 'ul' || tag == 'ol';
    final block = _blocks.contains(tag) || tag == 'li';
    final result = <InlineSpan>[];
    if (block) {
      result.add(_BlockBreak(opensList: list || tag == 'li', indent: lead));
    }
    var inner = indent;
    if (tag == 'li') {
      final ordered = node.parent?.localName == 'ol';
      final marker = _ListMarker(ordered ? '$ordinal. ' : '• ', next);
      result.add(marker);
      inner = [...indent, marker];
    }
    var listOrdinal = 0;
    for (final (index, child) in node.nodes.indexed) {
      final element = child is html.Element ? child.localName : null;
      if (element == 'li') listOrdinal++;
      result.addAll(
        _node(
          child,
          next,
          depth + 1,
          code: isCode,
          path: '$path.$index',
          ordinal: listOrdinal,
          // Some editors put a nested list directly in a list, not in an
          // item. Indent it as if it were in one.
          indent: list && (element == 'ul' || element == 'ol')
              ? [...inner, _ListMarker('• ', next)]
              : inner,
        ),
      );
    }
    if (block) {
      // Items and rows end a line. A list nested in an item continues it.
      result.add(
        _BlockBreak(
          endsParagraph:
              tag != 'li' && tag != 'tr' && !(list && indent.isNotEmpty),
          indent: lead,
        ),
      );
    }
    if (tag == 'td' || tag == 'th') result.add(const TextSpan(text: '  '));
    return result;
  }

  /// HTML marks a break on both sides of every block, and inter-block
  /// whitespace adds spaces between them. Merge each run into one line break,
  /// or a blank line after a paragraph. A list follows the line before it
  /// directly, an item's first line stays beside its marker, and the line
  /// after a run starts where its last break says.
  static List<InlineSpan> _joinBlocks(List<InlineSpan> spans) {
    bool between(InlineSpan span) =>
        span is _BlockBreak ||
        span is TextSpan &&
            span.text == ' ' &&
            span.children == null &&
            span.recognizer == null;
    final result = <InlineSpan>[];
    var index = 0;
    while (index < spans.length) {
      var end = index, paragraph = false, list = false, breaks = false;
      _ListIndent? lead;
      for (; end < spans.length && between(spans[end]); end++) {
        if (spans[end] case final _BlockBreak mark) {
          breaks = true;
          paragraph |= mark.endsParagraph;
          list |= mark.opensList;
          lead = mark.indent;
        }
      }
      if (!breaks) {
        result.add(spans[index++]);
        continue;
      }
      index = end;
      if (result.isEmpty || end == spans.length || result.last is _ListMarker) {
        continue;
      }
      result.add(TextSpan(text: paragraph && !list ? '\n\n' : '\n'));
      if (lead != null) result.add(lead);
    }
    return result;
  }

  void _anchorText(html.Node node, int depth, StringBuffer output) {
    if (++_nodes > 2048 || depth > 32) {
      _truncated = true;
      return;
    }
    if (node is html.Text) {
      output.write(node.data.replaceAll(RegExp(r'\s+'), ' '));
    } else if (node is html.Element && !_discard.contains(node.localName)) {
      if (node.localName == 'br') output.write(' ');
      for (final child in node.nodes) {
        _anchorText(child, depth + 1, output);
      }
    }
  }

  void _codeText(html.Node node, int depth, StringBuffer output) {
    if (++_nodes > 2048 || depth > 32) {
      _truncated = true;
      return;
    }
    if (node is html.Text) {
      output.write(node.data);
    } else if (node is html.Element && !_discard.contains(node.localName)) {
      if (node.localName == 'br') output.write('\n');
      for (final child in node.nodes) {
        _codeText(child, depth + 1, output);
      }
    }
  }

  List<InlineSpan> _body() {
    if (_spans != null) return _spans!;
    _nodes = _linkCount = _codeBlocks = _inlineCode = 0;
    _truncated = false;
    final markup = widget.formattedBody;
    List<InlineSpan> fallback() =>
        _plain(_withoutForwardSeparator(concealedPreview(widget.body, markup)));
    if (markup == null || !withinMarkupBudget(markup)) {
      return _spans = fallback();
    }
    final spans = <InlineSpan>[];
    try {
      for (final (index, node)
          in html
              .parseFragment(_withoutForwardSeparator(markup))
              .nodes
              .indexed) {
        spans.addAll(_node(node, const TextStyle(), 0, path: '$index'));
      }
      while (spans.isNotEmpty &&
          spans.first is TextSpan &&
          (spans.first as TextSpan).text == '\n') {
        spans.removeAt(0);
      }
      while (spans.isNotEmpty &&
          spans.last is TextSpan &&
          (spans.last as TextSpan).text == '\n') {
        spans.removeLast();
      }
      // Rich forwards often put the separator in its own paragraph or before
      // a <br>. Keep formatting and link recognizers on the following spans.
      final firstLine = StringBuffer();
      for (var i = 0; i < spans.length; i++) {
        final span = spans[i];
        if (span is! TextSpan ||
            span.style?.fontFamily == bloatMonospaceFamily ||
            span.recognizer != null) {
          break;
        }
        if (span.text == '\n') {
          if (_slashLine.hasMatch(firstLine.toString())) {
            var next = i + 1;
            while (next < spans.length &&
                spans[next] is TextSpan &&
                (spans[next] as TextSpan).text?.trim().isEmpty == true) {
              next++;
            }
            if (next < spans.length) spans.removeRange(0, next);
          }
          break;
        }
        final text = span.text ?? '';
        if (text.trim().replaceAll('/', '').isNotEmpty) break;
        firstLine.write(text);
      }
      final joined = _joinBlocks(spans);
      if (_truncated) {
        joined.add(
          const TextSpan(
            text: '\n[Additional formatting omitted; use Copy text to read the plain message.]',
          ),
        );
      }
      if (joined.every((span) => span.toPlainText().trim().isEmpty)) {
        return _spans = fallback();
      }
      return _spans = joined;
    } catch (_) {
      _clear();
      return _spans = fallback();
    }
  }

  @override
  Widget build(BuildContext context) {
    final spans = <InlineSpan>[
      ..._body(),
      if (widget.edited)
        TextSpan(
          text: ' (edited)',
          style: TextStyle(
            fontSize: 10,
            color: BloatTheme.of(context).colors.secondaryText,
          ),
        ),
    ];
    // Text groups a paragraph with its inline mentions into one selectable,
    // so they copy in reading order on one line.
    if (!spans.any((span) => span is _CodeBlockSpan)) {
      return _withPreview(
        _withCodeBoxes(
          spans,
          Text.rich(
            TextSpan(children: _withoutEdgeGaps(spans)),
            style: widget.style,
          ),
        ),
      );
    }
    final parts = <Widget>[];
    var prose = <InlineSpan>[];
    void flush() {
      while (prose.isNotEmpty &&
          prose.first is TextSpan &&
          (prose.first as TextSpan).text?.trim().isEmpty == true) {
        prose.removeAt(0);
      }
      // An indent at the end starts an empty line before a code block.
      while (prose.isNotEmpty &&
          (prose.last is _ListIndent ||
              prose.last is TextSpan &&
                  (prose.last as TextSpan).text?.trim().isEmpty == true)) {
        prose.removeLast();
      }
      if (prose.isNotEmpty) {
        parts.add(
          Text.rich(
            TextSpan(children: _withoutEdgeGaps(prose)),
            style: widget.style,
          ),
        );
      }
      prose = [];
    }

    for (final span in spans) {
      if (span is _CodeBlockSpan) {
        flush();
        parts.add(span.child);
      } else {
        prose.add(span);
      }
    }
    flush();
    // The IRC selection registrar sorts columns horizontally. Register this
    // structured body once, then order its paragraphs/code vertically inside it.
    return _withPreview(
      SelectionContainer(
        delegate: _selection,
        child: _withCodeBoxes(
          spans,
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: parts,
          ),
        ),
      ),
    );
  }

  Widget _withCodeBoxes(List<InlineSpan> spans, Widget body) {
    if (!spans.any((span) => span is InlineCodeSpan)) return body;
    final colors = BloatTheme.of(context).colors;
    return InlineCodeBoxes(
      fill: colors.text.withValues(alpha: .06),
      border: colors.border,
      child: body,
    );
  }

  /// Drops the room beside inline code where it starts or ends a line of the
  /// source, so the code lines up with the text above and below it.
  static List<InlineSpan> _withoutEdgeGaps(List<InlineSpan> spans) {
    bool besideText(int index) {
      final before =
          index + 1 < spans.length && spans[index + 1] is InlineCodeSpan;
      final neighbour = before ? index - 1 : index + 1;
      if (neighbour < 0 || neighbour >= spans.length) return false;
      final text = spans[neighbour].toPlainText();
      return before ? !text.endsWith('\n') : !text.startsWith('\n');
    }

    return [
      for (final (index, span) in spans.indexed)
        if (!identical(span, inlineCodeGap) || besideText(index)) span,
    ];
  }

  Widget _withPreview(Widget body) {
    final target = _previewTarget, backend = widget.previewBackend;
    if (target == null || backend == null) return body;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        body,
        SelectionContainer.disabled(
          child: _InlinePreview(
            key: ValueKey((backend, target)),
            backend: backend,
            url: target,
          ),
        ),
      ],
    );
  }

  @override
  void dispose() {
    _clear();
    _selection.dispose();
    super.dispose();
  }
}

class _UserMention extends StatelessWidget {
  const _UserMention({
    required this.user,
    required this.fallback,
    required this.room,
    required this.members,
    required this.style,
    required this.onOpen,
  });

  final String user, fallback;
  final String? room;
  final MemberDirectory? members;
  final TextStyle style;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final accent = BloatTheme.of(context).colors.accent;
    Widget badge(MemberProfile? profile) {
      final label = profile?.displayNameFor(user) ?? fallback;
      final text = DefaultSelectionStyle.merge(
        mouseCursor: MouseCursor.defer,
        child: Text(
          label.startsWith('@') ? label : '@$label',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: style.copyWith(color: accent, fontWeight: FontWeight.w600),
        ),
      );
      const inset = EdgeInsets.symmetric(horizontal: 5, vertical: 1);
      final radius = BorderRadius.circular(6);
      final tint = accent.withValues(alpha: .13);
      if (onOpen == null) {
        return DecoratedBox(
          decoration: BoxDecoration(color: tint, borderRadius: radius),
          child: Padding(padding: inset, child: text),
        );
      }
      return GlassTooltip(
        message: user,
        child: CupertinoButton(
          onPressed: onOpen,
          minimumSize: Size.zero,
          padding: inset,
          color: tint,
          borderRadius: radius,
          mouseCursor: SystemMouseCursors.click,
          child: text,
        ),
      );
    }

    final directory = members, roomId = room;
    if (directory == null || roomId == null) return badge(null);
    return FutureBuilder<MemberProfile>(
      key: ValueKey((directory, roomId, user)),
      future: directory.profile(roomId, user),
      builder: (_, snapshot) => badge(snapshot.data),
    );
  }
}

class _CodeBlockSpan extends WidgetSpan {
  _CodeBlockSpan({
    required String code,
    required TextStyle style,
    String? language,
    List<InlineSpan> indent = const [],
  }) : super(
         child: _indented(
           indent,
           style,
           MessageCodeBlock(code: code, language: language, style: style),
         ),
       );

  /// A block in a list item starts at the item's text.
  static Widget _indented(List<InlineSpan> indent, TextStyle style, Widget c) {
    if (indent.isEmpty) return c;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _MarkerSpace(indent, style),
        Expanded(child: c),
      ],
    );
  }
}

/// A line break on one side of a block element, before runs are merged.
class _BlockBreak extends TextSpan {
  const _BlockBreak({
    this.opensList = false,
    this.endsParagraph = false,
    this.indent,
  }) : super(text: '\n');

  /// Opens a list or list item, which needs no blank line before it.
  final bool opensList;

  /// Closes a paragraph-like block, which is followed by a blank line.
  final bool endsParagraph;

  /// Starts the following line at the text of the list items around it.
  final _ListIndent? indent;
}

/// The bullet or number that starts a list item.
class _ListMarker extends TextSpan {
  const _ListMarker(String text, TextStyle style)
    : super(text: text, style: style);
}

/// Room at the start of a line for the markers of the list items around it,
/// so the line starts at the innermost item's text.
class _ListIndent extends WidgetSpan {
  _ListIndent(List<InlineSpan> markers, TextStyle style)
    : super(
        alignment: PlaceholderAlignment.baseline,
        baseline: TextBaseline.alphabetic,
        // The paragraph scales its placeholders by its own text scale.
        child: _MarkerSpace(markers, style, textScaler: TextScaler.noScaling),
      );
}

/// Unpainted copies of list markers, exactly as wide as the markers drawn
/// above them. Selection and copies leave them out.
class _MarkerSpace extends StatelessWidget {
  const _MarkerSpace(this.markers, this.style, {this.textScaler});
  final List<InlineSpan> markers;
  final TextStyle style;
  final TextScaler? textScaler;

  @override
  Widget build(BuildContext context) => SelectionContainer.disabled(
    child: Opacity(
      opacity: 0,
      child: Text.rich(
        TextSpan(children: markers),
        style: style,
        textScaler: textScaler,
        maxLines: 1,
        softWrap: false,
      ),
    ),
  );
}

class _MessageSelectionDelegate extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    final selected = [
      for (final selectable in selectables)
        if (selectable.getSelectedContent() case final SelectedContent content)
          if (content.plainText.isNotEmpty) content.plainText,
    ];
    if (selected.isEmpty) return null;
    final output = StringBuffer(selected.first);
    for (var i = 1; i < selected.length; i++) {
      if (!selected[i - 1].endsWith('\n') && !selected[i].startsWith('\n')) {
        output.write('\n');
      }
      output.write(selected[i]);
    }
    return SelectedContent(plainText: output.toString());
  }
}

class _InlinePreview extends StatefulWidget {
  const _InlinePreview({super.key, required this.backend, required this.url});
  final ConversationToolsBackend backend;
  final Uri url;
  @override
  State<_InlinePreview> createState() => _InlinePreviewState();
}

class _InlinePreviewState extends State<_InlinePreview> {
  WebPreview? preview;
  bool loading = false;
  String? error;
  Future<void> load() async {
    if (loading) return;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final data = await widget.backend.urlPreview(widget.url.toString());
      if (mounted) setState(() => preview = data);
    } catch (_) {
      if (mounted) setState(() => error = 'Preview unavailable. Retry');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = preview;
    if (data == null) {
      return BloatTextButton(
        onPressed: loading ? null : load,
        child: Text(
          error ??
              (loading
                  ? 'Loading preview…'
                  : 'Load preview from homeserver · ${widget.url.host}'),
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          data.title.isEmpty
              ? (data.description.isEmpty
                    ? 'No preview available'
                    : widget.url.host)
              : data.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (data.description.isNotEmpty)
          Text(
            data.description,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: BloatTheme.of(context).text.small,
          ),
      ],
    );
  }
}
