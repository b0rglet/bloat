import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart'
    show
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
import '../../platform/external_links.dart';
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
  final _revealed = <String>{};
  List<InlineSpan>? _spans;
  int _nodes = 0, _linkCount = 0, _codeBlocks = 0, _inlineCode = 0;
  bool _truncated = false;
  Uri? _previewTarget;
  final _selection = _MessageSelectionDelegate();
  _CopyRegistrar? _copyRegistrar;
  Set<String> _appended = {};
  BloatColors? _spanColors;
  BloatColors get _colors => _spanColors ??= BloatTheme.of(context).colors;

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
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_spanColors == null) return;
    final colors = BloatTheme.of(context).colors;
    if (_spanColors!.accent != colors.accent ||
        _spanColors!.secondaryText != colors.secondaryText) {
      _clear();
    }
    _spanColors = colors;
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
    if (tag == 'br') return const [TextSpan(text: '\n')];
    if (tag == 'hr') return const [TextSpan(text: '\n────────\n')];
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
        ),
      ];
    }
    // Short inline code is a chip. A chip cannot break across lines, so longer
    // code, code with markup inside, and code past the bound stay as wrapping
    // text in the same font.
    if (tag == 'code' &&
        !code &&
        _inlineCode < 32 &&
        node.nodes.every((child) => child is html.Text)) {
      final text = node.text;
      if (text.trim().isNotEmpty &&
          text.length <= 48 &&
          !text.contains('\n') &&
          !text.contains('\r')) {
        _inlineCode++;
        return [_InlineCodeSpan(code: text, style: widget.style.merge(style))];
      }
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
        backgroundColor: _colors.secondaryText.withValues(alpha: .10),
      );
    }
    final result = <InlineSpan>[];
    if (_blocks.contains(tag)) result.add(const TextSpan(text: '\n'));
    if (tag == 'li') {
      final parent = node.parent;
      final ordered = parent?.localName == 'ol';
      result.add(
        TextSpan(text: ordered ? '\n$ordinal. ' : '\n• ', style: next),
      );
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
    for (final (index, child) in node.nodes.indexed) {
      if (child is html.Element && child.localName == 'li') listOrdinal++;
      result.addAll(
        _node(
          child,
          next,
          depth + 1,
          code: isCode,
          path: '$path.$index',
          ordinal: listOrdinal,
        ),
      );
    }
    if (_blocks.contains(tag)) result.add(const TextSpan(text: '\n'));
    if (tag == 'td' || tag == 'th') result.add(const TextSpan(text: '  '));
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
    _appended = {};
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
      if (_truncated) {
        spans.add(
          const TextSpan(
            text: '\n[Additional formatting omitted; use Copy text to read the plain message.]',
          ),
        );
      }
      if (spans.every((span) => span.toPlainText().trim().isEmpty)) {
        return _spans = fallback();
      }
      return _spans = spans;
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
    // Text groups a paragraph with its inline chips and mentions into one
    // selectable, so they copy in reading order on one line.
    if (!spans.any((span) => span is _CodeBlockSpan)) {
      return _withPreview(
        _copiedWithoutIsolates(
          Text.rich(TextSpan(children: spans), style: widget.style),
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
      while (prose.isNotEmpty &&
          prose.last is TextSpan &&
          (prose.last as TextSpan).text?.trim().isEmpty == true) {
        prose.removeLast();
      }
      if (prose.isNotEmpty) {
        parts.add(Text.rich(TextSpan(children: prose), style: widget.style));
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
      _copiedWithoutIsolates(
        SelectionContainer(
          delegate: _selection,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: parts,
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
  }) : super(
         child: MessageCodeBlock(code: code, language: language, style: style),
       );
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

class _InlineCodeSpan extends WidgetSpan {
  _InlineCodeSpan({required String code, required TextStyle style})
    : super(
        alignment: PlaceholderAlignment.baseline,
        baseline: TextBaseline.alphabetic,
        child: MessageInlineCode(code: code, style: style),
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
