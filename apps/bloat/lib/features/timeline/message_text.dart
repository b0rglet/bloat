import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart'
    show
        BoxParentData,
        ClipRectLayer,
        LayerHandle,
        PaintingContext,
        RenderShiftedBox,
        Selectable,
        SelectedContent,
        SelectedContentRange,
        SelectionEvent,
        SelectionGeometry,
        SelectionRegistrar,
        SelectionResult;
import 'package:html/dom.dart' as html;
import 'package:html/parser.dart' as html;

import '../../app/native_widgets.dart';
import '../../app/glass_widgets.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/matrix_links.dart';
import '../../core/member_directory.dart';
import '../../core/models.dart' show concealedPreview;
import '../../core/time_mentions.dart';
import '../../platform/external_links.dart';
import 'inline_code.dart';
import 'markup_budget.dart';
import 'message_code_block.dart';
import 'time_note.dart';

/// Native selectable spans, never a web view. HTML contributes only formatting;
/// no CSS, remote images, scripts or embedded media are loaded or executed.
class MessageText extends StatefulWidget {
  const MessageText({
    super.key,
    required this.body,
    required this.style,
    this.formattedBody,
    this.edited = false,
    this.onEditedTap,
    this.leading,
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

  /// Opens the message's edit history from its "(edited)" marker.
  final VoidCallback? onEditedTap;

  /// Text before the message on its first line, such as the sender of an
  /// action. It wraps, selects and copies with the message.
  final InlineSpan? leading;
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

  static final _htmlInteger = RegExp(r'^[\t\n\f\r ]*([+-]?[0-9]+)');

  static final _directionControls = RegExp(
    r'[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]',
  );

  /// The destination a named link appends, in a left-to-right isolate. An
  /// override in the sender's label or before the link cannot then draw it
  /// reversed, and its own direction controls cannot end the isolate early.
  /// Copies leave out the isolate marks around what this build appended.
  String _isolated(String destination) {
    final shown = '(${destination.replaceAll(_directionControls, '')})';
    _appended.add(shown);
    return '\u2066$shown\u2069';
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
  TapGestureRecognizer? _editedTap;
  final _revealed = <String>{};
  List<InlineSpan>? _spans;
  int _nodes = 0, _linkCount = 0, _codeBlocks = 0, _inlineCode = 0;
  bool _truncated = false;

  /// Whether stated times get a note in the reader's zone; inside a `<time>`
  /// element, its own value gives the note instead of the text.
  bool _localTimes = false;
  int _timeDepth = 0, _timeNotes = 0;
  Uri? _previewTarget;
  late final _selection = _MessageSelectionDelegate(
    () => mounted ? context.findRenderObject() : null,
  );
  _CopyRegistrar? _copyRegistrar;
  Set<String> _appended = {};
  late final _markers = _MarkerRegistrar(_selection);

  void _clear() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
    _spans = null;
    _previewTarget = null;
    _appended = {};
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
      // The caption shows while the member's profile is read. An ID or
      // permalink used as the caption should identify the actual target.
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
          : '$label ${_isolated(destination)}';
    } else {
      shown = label != target && label != web!.host
          ? '$label ${_isolated(web.host)}'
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
      result.addAll(_timed(value.substring(offset, match.start), style));
      result.add(_link(link, link, style: style));
      offset = match.start + link.length;
    }
    result.addAll(_timed(value.substring(offset), style));
    return result;
  }

  /// [text] with a note after each time it states with a zone.
  List<InlineSpan> _timed(String text, TextStyle? style) {
    final found = !_localTimes || _timeDepth > 0 || _timeNotes >= 16
        ? const <StatedTime>[]
        : statedTimes(text, limit: 16 - _timeNotes);
    if (found.isEmpty) return [TextSpan(text: text, style: style)];
    final result = <InlineSpan>[];
    var offset = 0;
    for (final time in found) {
      result
        ..add(TextSpan(text: text.substring(offset, time.end), style: style))
        ..add(_timeNote(time, style));
      offset = time.end;
    }
    if (offset < text.length) {
      result.add(TextSpan(text: text.substring(offset), style: style));
    }
    return result;
  }

  /// Whether [node], rendered at [path], holds a spoiler not yet revealed.
  /// Children are rendered at `path.index`, as in [_node].
  bool _hidesSpoiler(html.Element node, String path) {
    for (final (index, child) in node.nodes.indexed) {
      if (child is! html.Element) continue;
      final at = '$path.$index';
      if (child.localName == 'span' &&
          child.attributes.containsKey('data-mx-spoiler') &&
          !_revealed.contains(at)) {
        return true;
      }
      if (_hidesSpoiler(child, at)) return true;
    }
    return false;
  }

  /// Whether [written], a time in a `<time>` element's text, is the instant
  /// its [value] states. Without a date, its clock in its zone must match.
  static bool _agrees(StatedTime written, StatedTime value) {
    final instant = value.instant!;
    if (written.instant case final at?) return at == instant;
    final wall = instant.add(written.offset);
    return wall.hour == written.from.hour &&
        wall.minute == written.from.minute &&
        wall.second == written.from.second;
  }

  InlineSpan _timeNote(StatedTime time, TextStyle? style) {
    _timeNotes++;
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: TimeNote(
        time: time,
        style: widget.style
            .merge(style)
            .copyWith(
              color: BloatTheme.of(context).colors.secondaryText,
              decoration: TextDecoration.none,
            ),
      ),
    );
  }

  List<InlineSpan> _node(
    html.Node node,
    TextStyle style,
    int depth, {
    bool code = false,
    String path = '',
    int ordinal = 1,
    String? markerRoom,
    List<_ListMarker> indent = const [],
  }) {
    if (++_nodes > 2048 || depth > 32) {
      _truncated = true;
      return const [];
    }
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
    if (tag == 'br') {
      return [const _LineBreak(), if (indent.isNotEmpty) _LineStart(indent)];
    }
    if (tag == 'hr') {
      return [
        _BlockBreak(indent: indent),
        const TextSpan(text: '────────'),
        _BlockBreak(endsParagraph: true, indent: indent),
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
      // A code block, list or paragraph inside the code keeps its own
      // layout. Only the text around it gets boxes.
      final result = <InlineSpan>[];
      var run = <InlineSpan>[];
      void box() {
        if (_inlineCode >= 32 ||
            run.every((span) => span.toPlainText().trim().isEmpty)) {
          result.addAll(run);
        } else {
          _inlineCode++;
          result.addAll([
            inlineCodeGap,
            InlineCodeSpan(children: run),
            inlineCodeGap,
          ]);
        }
        run = [];
      }

      for (final span in inner) {
        if (span is _CodeBlockSpan ||
            span is _ListMarker ||
            span is _BlockBreak) {
          box();
          result.add(span);
        } else {
          run.add(span);
        }
      }
      box();
      return result;
    }
    final list = tag == 'ul' || tag == 'ol';
    final block = _blocks.contains(tag) || tag == 'li';
    final result = <InlineSpan>[];
    if (block) {
      result.add(_BlockBreak(opensList: list || tag == 'li', indent: indent));
    }
    var inner = indent;
    if (tag == 'li') {
      final ordered = node.parent?.localName == 'ol';
      final marker = _ListMarker(
        ordered ? '$ordinal. ' : '• ',
        next,
        indent: indent,
        room: markerRoom,
      );
      result.add(marker);
      inner = [...indent, marker];
    }
    // Markdown writes start for a list that does not begin at 1. Read it as
    // HTML does (ASCII whitespace, a sign, the leading digits) and clamp it
    // so the following items cannot overflow.
    final start = tag == 'ol'
        ? _htmlInteger.firstMatch(node.attributes['start'] ?? '')?.group(1)
        : null;
    final first = start == null
        ? 1
        : int.tryParse(start) ??
              (start.startsWith('-') ? -999999999 : 999999999);
    var listOrdinal = first.clamp(-999999999, 999999999) - 1;
    // Every marker of a list gets the room of its widest one, so the items'
    // text starts at the same place.
    String? room;
    if (list) {
      final items = node.nodes
          .where((n) => n is html.Element && n.localName == 'li')
          .length;
      final firstMarker = '${listOrdinal + 1}. ';
      final lastMarker = '${listOrdinal + items}. ';
      room = tag == 'ul'
          ? '• '
          : lastMarker.length >= firstMarker.length
          ? lastMarker
          : firstMarker;
    }
    // A `<time>` gives its note from its value, which has a date, a time and
    // a zone; one without them gets none, and its text is read as usual.
    // While a spoiler in it is hidden, it is read as plain text. When its
    // text states a different time, either could be meant, so neither gets
    // a note.
    final value = tag == 'time' && !isCode && _localTimes && _timeNotes < 16
        ? statedTimeAttribute(node.attributes['datetime'] ?? '')
        : null;
    final timed = value != null && !_hidesSpoiler(node, path);
    final stated =
        timed && statedTimes(node.text).every((text) => _agrees(text, value))
        ? value
        : null;
    if (timed) _timeDepth++;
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
          markerRoom: room,
          // Some editors put a nested list directly in a list, not in an
          // item. Indent it as if it were in one.
          indent: list && (element == 'ul' || element == 'ol')
              ? [...inner, _ListMarker('• ', next)]
              : inner,
        ),
      );
    }
    if (timed) {
      _timeDepth--;
      if (stated != null) result.add(_timeNote(stated, next));
    }
    if (block) {
      // Items and rows end a line. A list nested in an item continues it.
      result.add(
        _BlockBreak(
          endsParagraph:
              tag != 'li' && tag != 'tr' && !(list && indent.isNotEmpty),
          indent: indent,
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
    // Like HTML, a line starts without the space the source has there.
    var lineStart = false;
    var index = 0;
    while (index < spans.length) {
      var end = index, paragraph = false, list = false;
      _BlockBreak? last;
      for (; end < spans.length && between(spans[end]); end++) {
        if (spans[end] case final _BlockBreak mark) {
          paragraph |= mark.endsParagraph;
          list |= mark.opensList;
          last = mark;
        }
      }
      if (last == null) {
        final span = spans[index++];
        final added = lineStart ? _withoutLeadingSpace(span) : span;
        result.add(added);
        lineStart =
            added is _LineBreak ||
            added is _ListMarker ||
            lineStart && added.toPlainText().isEmpty;
        continue;
      }
      index = end;
      if (result.isEmpty || end == spans.length || result.last is _ListMarker) {
        continue;
      }
      result
        ..add(TextSpan(text: paragraph && !list ? '\n\n' : '\n'))
        ..add(_LineStart(last.indent));
      lineStart = true;
    }
    return result;
  }

  /// [span] without leading spaces, if it is plain text outside code.
  static InlineSpan _withoutLeadingSpace(InlineSpan span) {
    if (span.runtimeType != TextSpan) return span;
    final text = span as TextSpan;
    if (text.children != null ||
        text.recognizer != null ||
        text.style?.fontFamily == bloatMonospaceFamily ||
        text.text?.startsWith(' ') != true) {
      return span;
    }
    return TextSpan(text: text.text!.trimLeft(), style: text.style);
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
    final localTimes = BloatTheme.of(context).preferences.showLocalTimes;
    if (localTimes != _localTimes) {
      _clear();
      _localTimes = localTimes;
    }
    if (_spans != null) return _spans!;
    _nodes = _linkCount = _codeBlocks = _inlineCode = 0;
    _timeDepth = _timeNotes = 0;
    _truncated = false;
    _appended = {};
    final markup = widget.formattedBody;
    List<InlineSpan> fallback() {
      // Markup that failed partway may have left these mid-count.
      _timeDepth = _timeNotes = 0;
      return _plain(
        _withoutForwardSeparator(concealedPreview(widget.body, markup)),
      );
    }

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
      ?widget.leading,
      ..._body(),
      if (widget.edited)
        TextSpan(
          text: ' (edited)',
          style: TextStyle(
            fontSize: 10,
            color: BloatTheme.of(context).colors.secondaryText,
          ),
          recognizer: _editedRecognizer(),
          mouseCursor: widget.onEditedTap == null
              ? null
              : SystemMouseCursors.click,
        ),
    ];
    // Text groups a paragraph with its inline mentions into one selectable,
    // so they copy in reading order on one line.
    if (!spans.any((span) => span is _CodeBlockSpan || span is _ListMarker)) {
      final text = [
        for (final span in spans)
          if (span is! _LineStart) span,
      ];
      return _withPreview(
        _copiedWithoutIsolates(
          _withCodeBoxes(
            spans,
            Text.rich(
              TextSpan(children: _withCodeRoom(text)),
              style: widget.style,
            ),
          ),
        ),
      );
    }
    // The IRC selection registrar sorts columns horizontally. Register this
    // structured body once, then order its blocks vertically inside it.
    return _withPreview(
      _copiedWithoutIsolates(
        SelectionContainer(
          delegate: _selection,
          child: _withCodeBoxes(
            spans,
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: _layout(spans, _MarkerWidths(context, widget.style)),
            ),
          ),
        ),
      ),
    );
  }

  /// Registers [body] with the enclosing selection through proxies that copy
  /// it without the marks [_isolated] adds. The selection keeps its shape: a
  /// nested container would change how the timeline selects whole rows.
  Widget _copiedWithoutIsolates(Widget body) {
    final parent = SelectionContainer.maybeOf(context);
    if (parent == null) return body;
    if (_copyRegistrar?.parent != parent) {
      _copyRegistrar = _CopyRegistrar(parent, () => _appended);
    }
    return SelectionRegistrarScope(registrar: _copyRegistrar!, child: body);
  }

  /// Lays out a body with lists or code blocks a block at a time. A list item
  /// hangs its marker in front of text that wraps under itself, and the
  /// item's other lines and nested lists start at that text.
  List<Widget> _layout(List<InlineSpan> spans, _MarkerWidths widths) {
    final blocks = <Widget>[];
    var prose = <InlineSpan>[];
    // The markers of the items around the current block, the marker it
    // hangs, and whether the block before it is code.
    var indent = const <_ListMarker>[];
    _ListMarker? marker;
    var afterCode = false;

    void flush() {
      bool blank(InlineSpan span) =>
          span is TextSpan &&
          span is! _BlankLine &&
          span.children == null &&
          span.text?.trim().isEmpty == true;
      while (prose.isNotEmpty && blank(prose.first)) {
        prose.removeAt(0);
      }
      while (prose.isNotEmpty && blank(prose.last)) {
        prose.removeLast();
      }
      if (prose.isNotEmpty || marker != null) {
        final text = Text.rich(
          TextSpan(children: _withCodeRoom(prose, afterMarker: marker != null)),
          style: widget.style,
        );
        blocks.add(_block(widths, indent, marker, text));
        afterCode = false;
      }
      prose = [];
      marker = null;
    }

    for (final (index, span) in spans.indexed) {
      switch (span) {
        case _CodeBlockSpan():
          flush();
          blocks.add(_block(widths, span.indent, null, span.child));
          indent = span.indent;
          afterCode = true;
        case _ListMarker():
          flush();
          indent = span.indent;
          marker = span;
        case _LineStart(indent: final line):
          // A line at the block's text continues the block, break and all.
          final next = index + 1 < spans.length ? spans[index + 1] : null;
          final opensBlock = next is _ListMarker || next is _CodeBlockSpan;
          final started = prose.length > 1 || marker != null;
          if (!opensBlock &&
              started &&
              _sameMarkers(line, [...indent, ?marker])) {
            continue;
          }
          // Otherwise the break separates two blocks. A blank line stays as
          // the new block's empty first line, except after code, which has
          // room around it.
          final gap = prose.isEmpty ? null : prose.removeLast();
          final blankLine = gap is TextSpan && gap.text == '\n\n';
          final followsCode = afterCode && !started;
          flush();
          indent = line;
          if (blankLine && !opensBlock && !followsCode) {
            prose.add(const _BlankLine());
          }
        default:
          prose.add(span);
      }
    }
    flush();
    return blocks;
  }

  static bool _sameMarkers(List<_ListMarker> a, List<_ListMarker> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  /// A block inside list items starts at the innermost item's text. An
  /// item's first block hangs the item's marker in front of it.
  ///
  /// Markers take at most half the width, so deep or widely numbered lists
  /// leave room for their text. Past that, deeper items stop indenting: the
  /// unpainted room of their outer items is cut from the start.
  ///
  /// The room is measured, not laid out: a list of many items would
  /// otherwise lay out hidden copies of its markers for every item.
  Widget _block(
    _MarkerWidths widths,
    List<_ListMarker> indent,
    _ListMarker? marker,
    Widget body,
  ) {
    if (indent.isEmpty && marker == null) return body;
    var room = 0.0;
    for (final outer in indent) {
      room += widths.room(outer);
    }
    if (marker == null) return _Indent(room: room, child: body);
    final hang = widths.room(marker);
    return _Indent(
      room: room + hang,
      hang: hang,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          // Aligned as a box: aligned text would let the marker's trailing
          // space hang past the end of its room.
          SizedBox(
            width: hang,
            child: Align(
              alignment: AlignmentDirectional.topEnd,
              heightFactor: 1,
              child: widths.marker(context, marker, _markers),
            ),
          ),
          Expanded(child: body),
        ],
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

  /// Makes the room beside inline code for its box's padding.
  ///
  /// The room is dropped where the code starts or ends a line of the source,
  /// so the code lines up with the text above and below it. Code that starts
  /// a list item keeps its room from the item's marker. Where the code meets
  /// a space, the space is widened instead: a placeholder splits its
  /// paragraph into pieces that are laid out, selected and described apart.
  static List<InlineSpan> _withCodeRoom(
    List<InlineSpan> spans, {
    bool afterMarker = false,
  }) {
    final dropped = <int>{}, widenStart = <int>{}, widenEnd = <int>{};
    for (final (index, span) in spans.indexed) {
      if (!identical(span, inlineCodeGap)) continue;
      final before =
          index + 1 < spans.length && spans[index + 1] is InlineCodeSpan;
      final step = before ? -1 : 1;
      var neighbour = index + step;
      // A line's leading space is trimmed to an empty span after a <br>.
      while (neighbour >= 0 &&
          neighbour < spans.length &&
          spans[neighbour].toPlainText().isEmpty) {
        neighbour += step;
      }
      if (neighbour < 0) {
        if (!afterMarker) dropped.add(index);
        continue;
      }
      if (neighbour >= spans.length) {
        dropped.add(index);
        continue;
      }
      final next = spans[neighbour];
      final text = next.toPlainText();
      if (before ? text.endsWith('\n') : text.startsWith('\n')) {
        dropped.add(index);
      } else if (next.runtimeType == TextSpan &&
          next is TextSpan &&
          next.children == null &&
          next.recognizer == null &&
          next.semanticsLabel == null &&
          (before ? text.endsWith(' ') : text.startsWith(' '))) {
        dropped.add(index);
        (before ? widenEnd : widenStart).add(neighbour);
      }
    }
    if (dropped.isEmpty) return spans;
    return [
      for (final (index, span) in spans.indexed)
        if (widenStart.contains(index) || widenEnd.contains(index))
          ..._widened(
            span as TextSpan,
            start: widenStart.contains(index),
            end: widenEnd.contains(index),
          )
        else if (!dropped.contains(index))
          span,
    ];
  }

  /// [span] with its first or last space widened by the room for inline
  /// code beside it.
  static List<InlineSpan> _widened(
    TextSpan span, {
    required bool start,
    required bool end,
  }) {
    final text = span.text!, style = span.style;
    if (text == ' ') {
      return [_CodeRoom(style, start && end ? 2 : 1)];
    }
    final middle = text.substring(start ? 1 : 0, text.length - (end ? 1 : 0));
    return [
      if (start) _CodeRoom(style, 1),
      if (middle.isNotEmpty) TextSpan(text: middle, style: style),
      if (end) _CodeRoom(style, 1),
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

  TapGestureRecognizer? _editedRecognizer() {
    final open = widget.onEditedTap;
    if (open == null) return null;
    return (_editedTap ??= TapGestureRecognizer())..onTap = open;
  }

  @override
  void dispose() {
    _clear();
    _editedTap?.dispose();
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
    // The sender chooses the caption, so it shows only while the profile is
    // read. Without a name in this room the pill shows the ID it points at:
    // a caption such as "Alice" on @alice:elsewhere would pass for the
    // Alice in the room.
    Widget badge(MemberProfile? profile, {bool reading = false}) {
      final label =
          profile?.displayNameFor(user) ?? (reading ? fallback : user);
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
      builder: (_, snapshot) => badge(
        snapshot.data,
        reading: snapshot.connectionState != ConnectionState.done,
      ),
    );
  }
}

class _CodeBlockSpan extends WidgetSpan {
  _CodeBlockSpan({
    required String code,
    required TextStyle style,
    String? language,
    this.indent = const [],
  }) : super(
         child: MessageCodeBlock(code: code, language: language, style: style),
       );

  /// The markers of the list items the code block is in.
  final List<_ListMarker> indent;
}

// The isolate pair [_MessageTextState._isolated] puts around an appended
// "(destination)", whose inside has no direction controls. A selection may
// cut the pair, leaving a mark and part of the destination at either end.
const _destinationText = r'[^\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]*';
final _isolatePair = RegExp(r'\u2066(\(' + _destinationText + r'\))\u2069');
final _cutPairStart = RegExp(r'^(' + _destinationText + r'\))\u2069');
final _cutPairEnd = RegExp(r'\u2066(\(' + _destinationText + r')$');

/// [text] without the isolate marks around the [appended] destinations.
/// Marks the sender wrote, and marks around any other text, stay.
String _withoutInsertedIsolates(String text, Set<String> appended) {
  if (appended.isEmpty) return text;
  String keep(Match match, bool Function(String) ours) =>
      ours(match[1]!) ? match[1]! : match[0]!;
  return text
      .replaceAllMapped(_isolatePair, (m) => keep(m, appended.contains))
      .replaceFirstMapped(
        _cutPairStart,
        (m) => keep(m, (part) => appended.any((s) => s.endsWith(part))),
      )
      .replaceFirstMapped(
        _cutPairEnd,
        (m) => keep(m, (part) => appended.any((s) => s.startsWith(part))),
      );
}

class _CopyRegistrar implements SelectionRegistrar {
  _CopyRegistrar(this.parent, this.appended);
  final SelectionRegistrar parent;
  final Set<String> Function() appended;
  final _proxies = <Selectable, _CopyWithoutIsolates>{};

  @override
  void add(Selectable selectable) => parent.add(
    _proxies.putIfAbsent(
      selectable,
      () => _CopyWithoutIsolates(selectable, appended),
    ),
  );

  @override
  void remove(Selectable selectable) {
    final proxy = _proxies.remove(selectable);
    if (proxy != null) parent.remove(proxy);
  }
}

/// Forwards everything to [inner] except the copied text.
class _CopyWithoutIsolates with Selectable {
  _CopyWithoutIsolates(this.inner, this.appended);
  final Selectable inner;
  final Set<String> Function() appended;

  @override
  SelectedContent? getSelectedContent() {
    final content = inner.getSelectedContent();
    return content == null
        ? null
        : SelectedContent(
            plainText: _withoutInsertedIsolates(content.plainText, appended()),
          );
  }

  @override
  SelectedContentRange? getSelection() => inner.getSelection();

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) =>
      inner.dispatchSelectionEvent(event);

  @override
  int get contentLength => inner.contentLength;

  @override
  void pushHandleLayers(LayerLink? startHandle, LayerLink? endHandle) =>
      inner.pushHandleLayers(startHandle, endHandle);

  @override
  SelectionGeometry get value => inner.value;

  @override
  void addListener(VoidCallback listener) => inner.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => inner.removeListener(listener);

  @override
  Matrix4 getTransformTo(RenderObject? ancestor) =>
      inner.getTransformTo(ancestor);

  @override
  Size get size => inner.size;

  @override
  List<Rect> get boundingBoxes => inner.boundingBoxes;

  // The inner selectable belongs to its own widget.
  @override
  void dispose() {}
}

/// A space beside inline code, widened by the room for the padding of the
/// code's box. Letter spacing widens a space on its own; word spacing applies
/// only between words.
class _CodeRoom extends TextSpan {
  _CodeRoom(TextStyle? style, int sides)
    : super(
        text: ' ',
        style: (style ?? const TextStyle()).copyWith(
          letterSpacing:
              (style?.letterSpacing ?? 0) + sides * inlineCodePadding,
        ),
      );
}

/// A line break on one side of a block element, before runs are merged.
class _BlockBreak extends TextSpan {
  const _BlockBreak({
    this.opensList = false,
    this.endsParagraph = false,
    this.indent = const [],
  }) : super(text: '\n');

  /// Opens a list or list item, which needs no blank line before it.
  final bool opensList;

  /// Closes a paragraph-like block, which is followed by a blank line.
  final bool endsParagraph;

  /// The markers of the list items around the line after the break.
  final List<_ListMarker> indent;
}

/// Where the line after a merged break starts: at the text of the list items
/// around it. It has no text of its own.
class _LineStart extends TextSpan {
  const _LineStart(this.indent) : super(text: '');
  final List<_ListMarker> indent;
}

/// The empty first line of a block that follows a blank line.
class _BlankLine extends TextSpan {
  const _BlankLine() : super(text: '\n');
}

/// A `<br>`.
class _LineBreak extends TextSpan {
  const _LineBreak() : super(text: '\n');
}

/// The bullet or number that starts a list item.
class _ListMarker extends TextSpan {
  const _ListMarker(
    String text,
    TextStyle style, {
    this.indent = const [],
    String? room,
  }) : room = room ?? text,
       super(text: text, style: style);

  /// The markers of the list items this item is in.
  final List<_ListMarker> indent;

  /// The widest marker of the item's list. The marker ends where its room
  /// does, so the text of every item starts at the same place.
  final String room;
}

/// Measures list markers as a message's [Text.rich] lays them out, without
/// laying out a paragraph for each. Widths are shared by every message until
/// the fonts change.
class _MarkerWidths {
  _MarkerWidths(BuildContext context, TextStyle style)
    : _style = _resolved(context, style),
      _direction = Directionality.of(context),
      _scaler = MediaQuery.textScalerOf(context),
      _locale = Localizations.maybeLocaleOf(context),
      _basis = DefaultTextStyle.of(context).textWidthBasis,
      _heights =
          DefaultTextStyle.of(context).textHeightBehavior ??
          DefaultTextHeightBehavior.maybeOf(context);

  final TextStyle _style;
  final TextDirection _direction;
  final TextScaler _scaler;
  final Locale? _locale;
  final TextWidthBasis _basis;
  final TextHeightBehavior? _heights;

  /// The style [Text] gives a paragraph. Text spacing overrides apply to the
  /// paragraph's own style, not to a marker's.
  static TextStyle _resolved(BuildContext context, TextStyle style) {
    var resolved = style.inherit
        ? DefaultTextStyle.of(context).style.merge(style)
        : style;
    if (MediaQuery.boldTextOf(context)) {
      resolved = resolved.merge(const TextStyle(fontWeight: FontWeight.bold));
    }
    final height = MediaQuery.maybeLineHeightScaleFactorOverrideOf(context);
    final letterSpacing = MediaQuery.maybeLetterSpacingOverrideOf(context);
    final wordSpacing = MediaQuery.maybeWordSpacingOverrideOf(context);
    if (height != null || letterSpacing != null || wordSpacing != null) {
      resolved = resolved.merge(
        TextStyle(
          height: height,
          letterSpacing: letterSpacing,
          wordSpacing: wordSpacing,
        ),
      );
    }
    return resolved;
  }

  /// [marker] as [Text] lays it out, without the selection container [Text]
  /// puts around every paragraph: a one-line marker registers with the
  /// message's [registrar] directly.
  Widget marker(
    BuildContext context,
    _ListMarker marker,
    SelectionRegistrar registrar,
  ) {
    final selection = DefaultSelectionStyle.of(context);
    return MouseRegion(
      cursor: selection.mouseCursor ?? SystemMouseCursors.text,
      child: RichText(
        text: TextSpan(style: _style, children: [marker]),
        textDirection: _direction,
        locale: _locale,
        softWrap: false,
        maxLines: 1,
        textScaler: _scaler,
        textWidthBasis: _basis,
        textHeightBehavior: _heights,
        selectionRegistrar: registrar,
        selectionColor:
            selection.selectionColor ?? DefaultSelectionStyle.defaultColor,
      ),
    );
  }

  static final _widths = <Object, double>{};
  static var _watchingFonts = false;

  double _width(String text, TextStyle? style) {
    final key = (text, style, _style, _direction, _scaler, _locale, _basis);
    final known = _widths[key];
    if (known != null) return known;
    if (!_watchingFonts) {
      _watchingFonts = true;
      PaintingBinding.instance.systemFonts.addListener(_widths.clear);
    }
    if (_widths.length >= 256) _widths.clear();
    final painter = TextPainter(
      text: TextSpan(
        style: _style,
        children: [TextSpan(text: text, style: style)],
      ),
      textDirection: _direction,
      textScaler: _scaler,
      locale: _locale,
      maxLines: 1,
      textWidthBasis: _basis,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return _widths[key] = width;
  }

  /// The room of [marker]: as wide as the widest marker of its list, or the
  /// marker itself if that is wider.
  double room(_ListMarker marker) {
    final room = _width(marker.room, marker.style);
    final text = marker.text!;
    return text == marker.room
        ? room
        : math.max(room, _width(text, marker.style));
  }
}

/// Lays out [child] after [room] at its start, taking at most half the
/// width: past that, the start of the room is cut. The first [hang] of the
/// child, its marker, hangs into the room.
class _Indent extends SingleChildRenderObjectWidget {
  const _Indent({required this.room, this.hang = 0, required super.child});
  final double room, hang;

  @override
  _RenderIndent createRenderObject(BuildContext context) =>
      _RenderIndent(room, hang, Directionality.of(context));

  @override
  void updateRenderObject(BuildContext context, _RenderIndent renderObject) {
    renderObject
      ..room = room
      ..hang = hang
      ..textDirection = Directionality.of(context);
  }
}

class _RenderIndent extends RenderShiftedBox {
  _RenderIndent(this._room, this._hang, this._textDirection) : super(null);

  double get room => _room;
  double _room;
  set room(double value) {
    if (value == _room) return;
    _room = value;
    markNeedsLayout();
  }

  double get hang => _hang;
  double _hang;
  set hang(double value) {
    if (value == _hang) return;
    _hang = value;
    markNeedsLayout();
  }

  TextDirection get textDirection => _textDirection;
  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (value == _textDirection) return;
    _textDirection = value;
    markNeedsLayout();
  }

  /// Where the child starts from the start edge. It is negative where the
  /// child's marker is cut.
  double _start(double maxWidth) => math.min(_room, maxWidth / 2) - _hang;

  BoxConstraints _childConstraints(BoxConstraints constraints) {
    final start = _start(constraints.maxWidth);
    return BoxConstraints(
      minWidth: math.max(0, constraints.minWidth - start),
      maxWidth: constraints.maxWidth - start,
      minHeight: constraints.minHeight,
      maxHeight: constraints.maxHeight,
    );
  }

  Size _size(BoxConstraints constraints, Size child) => constraints.constrain(
    Size(_start(constraints.maxWidth) + child.width, child.height),
  );

  @override
  double computeMinIntrinsicWidth(double height) =>
      _room - _hang + (child?.getMinIntrinsicWidth(height) ?? 0);

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _room - _hang + (child?.getMaxIntrinsicWidth(height) ?? 0);

  @override
  double computeMinIntrinsicHeight(double width) =>
      child?.getMinIntrinsicHeight(math.max(0, width - _start(width))) ?? 0;

  @override
  double computeMaxIntrinsicHeight(double width) =>
      child?.getMaxIntrinsicHeight(math.max(0, width - _start(width))) ?? 0;

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final child = this.child;
    return _size(
      constraints,
      child?.getDryLayout(_childConstraints(constraints)) ?? Size.zero,
    );
  }

  @override
  double? computeDryBaseline(
    BoxConstraints constraints,
    TextBaseline baseline,
  ) => child?.getDryBaseline(_childConstraints(constraints), baseline);

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = _size(constraints, Size.zero);
      return;
    }
    child.layout(_childConstraints(constraints), parentUsesSize: true);
    size = _size(constraints, child.size);
    final start = _start(constraints.maxWidth);
    (child.parentData! as BoxParentData).offset = Offset(
      _textDirection == TextDirection.ltr
          ? start
          : size.width - start - child.size.width,
      0,
    );
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null || _start(constraints.maxWidth) >= 0) {
      _clip.layer = null;
      super.paint(context, offset);
      return;
    }
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      super.paint,
      oldLayer: _clip.layer,
    );
  }

  @override
  Rect? describeApproximatePaintClip(RenderObject child) =>
      _start(constraints.maxWidth) < 0 ? Offset.zero & size : null;

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}

/// Registers list markers with the message's selection, which runs each
/// marker on into the item's text.
class _MarkerRegistrar implements SelectionRegistrar {
  _MarkerRegistrar(this.selection);
  final _MessageSelectionDelegate selection;

  @override
  void add(Selectable selectable) {
    selection.markers.add(selectable);
    selection.add(selectable);
  }

  @override
  void remove(Selectable selectable) {
    selection.markers.remove(selectable);
    selection.remove(selectable);
  }
}

class _MessageSelectionDelegate extends StaticSelectionContainerDelegate {
  _MessageSelectionDelegate(this._message);

  /// The message's render object, an ancestor of every block in it.
  final RenderObject? Function() _message;

  /// List markers, which run on into the item's text after them.
  final markers = <Selectable>{};

  /// Screen order, as Flutter's default, but measured from the message
  /// rather than the window. The default walks from each block to the root
  /// for every comparison, which is costly deep in the timeline and runs for
  /// every block a message registers. The whole message moves together, so
  /// the order is the same.
  @override
  Comparator<Selectable> get compareOrder => (a, b) {
    final message = _message();
    Rect box(Selectable selectable) {
      final boxes = selectable.boundingBoxes;
      var result = boxes.first;
      for (var index = 1; index < boxes.length; index++) {
        result = result.expandToInclude(boxes[index]);
      }
      return MatrixUtils.transformRect(
        selectable.getTransformTo(message),
        result,
      );
    }

    final first = box(a), second = box(b);
    // Flutter's threshold for blocks that share a line.
    const shared = 3.0;
    if (!((first.top - second.top < shared &&
            first.bottom - second.bottom > -shared) ||
        (second.top - first.top < shared &&
            second.bottom - first.bottom > -shared))) {
      if ((first.top - second.top).abs() > shared) {
        return first.top > second.top ? 1 : -1;
      }
      return first.bottom > second.bottom ? 1 : -1;
    }
    if (first.left - second.left < precisionErrorTolerance &&
        first.right - second.right > -precisionErrorTolerance) {
      return -1;
    }
    if (second.left - first.left < precisionErrorTolerance &&
        second.right - first.right > -precisionErrorTolerance) {
      return 1;
    }
    if ((first.left - second.left).abs() > precisionErrorTolerance) {
      return first.left > second.left ? 1 : -1;
    }
    return first.right > second.right ? 1 : -1;
  };

  /// Paragraphs and code blocks copy on lines of their own. A block after a
  /// blank line starts with its own newline.
  @override
  SelectedContent? getSelectedContent() {
    final output = StringBuffer();
    String? previous;
    var marker = false;
    for (final selectable in selectables) {
      final text = selectable.getSelectedContent()?.plainText;
      if (text == null || text.isEmpty) continue;
      if (previous != null && !marker && !previous.endsWith('\n')) {
        output.write('\n');
      }
      output.write(text);
      previous = text;
      marker = markers.contains(selectable);
    }
    return previous == null
        ? null
        : SelectedContent(plainText: output.toString());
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
