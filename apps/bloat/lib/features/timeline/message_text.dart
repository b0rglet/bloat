import 'package:flutter/gestures.dart';

import '../../app/native_widgets.dart';

/// Selectable text with internal Matrix links. Recognizers belong to the row
/// and are released when its body changes or the lazy row leaves the viewport.
class MessageText extends StatefulWidget {
  const MessageText({
    super.key,
    required this.body,
    required this.style,
    this.edited = false,
    this.onMessageLink,
  });
  final String body;
  final TextStyle style;
  final bool edited;
  final ValueChanged<String>? onMessageLink;

  @override
  State<MessageText> createState() => _MessageTextState();
}

class _MessageTextState extends State<MessageText> {
  static final _links = RegExp(
    r'(?<![\p{L}\p{M}\p{N}_+.-])(?:https://matrix\.to/#/[^\s<>]+|matrix:[^\s<>]+)',
    unicode: true,
  );
  final _recognizers = <TapGestureRecognizer>[];
  List<InlineSpan>? _spans;

  void _clear() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
    _spans = null;
  }

  @override
  void didUpdateWidget(covariant MessageText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.body != widget.body ||
        (oldWidget.onMessageLink == null) != (widget.onMessageLink == null)) {
      _clear();
    }
  }

  List<InlineSpan> _body() {
    if (_spans != null) return _spans!;
    final spans = <InlineSpan>[];
    var offset = 0;
    if (widget.onMessageLink != null) {
      for (final match in _links.allMatches(widget.body).take(32)) {
        final link = match.group(0)!.replaceFirst(RegExp(r'[),.;]+$'), '');
        spans.add(TextSpan(text: widget.body.substring(offset, match.start)));
        final recognizer = TapGestureRecognizer()
          ..onTap = () => widget.onMessageLink?.call(link);
        _recognizers.add(recognizer);
        spans.add(
          TextSpan(
            text: link,
            recognizer: recognizer,
            style: const TextStyle(decoration: TextDecoration.underline),
          ),
        );
        offset = match.start + link.length;
      }
    }
    spans.add(TextSpan(text: widget.body.substring(offset)));
    return _spans = spans;
  }

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        ..._body(),
        if (widget.edited)
          TextSpan(
            text: ' (edited)',
            style: TextStyle(
              fontSize: 10,
              color: BloatTheme.of(context).colors.secondaryText,
            ),
          ),
      ],
    ),
    style: widget.style,
  );

  @override
  void dispose() {
    _clear();
    super.dispose();
  }
}
