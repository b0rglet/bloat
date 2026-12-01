import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Inline code relative to the surrounding text. A monospace face looks larger
/// than the proportional one at the same size.
const inlineCodeScale = .9;

/// Horizontal padding of an inline code box.
const inlineCodePadding = 4.0;

/// Inline code inside a message paragraph. Its children stay ordinary text, so
/// the code wraps, selects and copies with the sentence around it, and
/// [InlineCodeBoxes] paints the box behind it.
class InlineCodeSpan extends TextSpan {
  const InlineCodeSpan({super.children});
}

/// Room for a box's padding beside inline code. A placeholder copies as
/// nothing, unlike a space.
const inlineCodeGap = WidgetSpan(child: SizedBox(width: inlineCodePadding));

/// One line of an inline code box, in [RenderInlineCodeBoxes] coordinates. A
/// side is closed where the code starts or ends, and open where the code
/// continues on another line.
typedef InlineCodeFragment = ({Rect rect, bool closedLeft, bool closedRight});

/// Paints a rounded box behind each [InlineCodeSpan] in the paragraphs below
/// it. Code that wraps gets one box per line, rounded only where the code
/// starts and ends.
class InlineCodeBoxes extends SingleChildRenderObjectWidget {
  const InlineCodeBoxes({
    super.key,
    required this.fill,
    required this.border,
    required Widget super.child,
  });
  final Color fill, border;

  @override
  RenderInlineCodeBoxes createRenderObject(BuildContext context) =>
      RenderInlineCodeBoxes(fill: fill, border: border);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderInlineCodeBoxes renderObject,
  ) {
    renderObject
      ..fill = fill
      ..border = border;
  }
}

class RenderInlineCodeBoxes extends RenderProxyBox {
  RenderInlineCodeBoxes({required this._fill, required this._border});

  // A box per word keeps a wrapped line's trailing space out of its box. Very
  // long code is measured as one range instead.
  static const _wordLimit = 64;
  static final _word = RegExp(r'\S+');
  static const _radius = Radius.circular(5);

  Color get fill => _fill;
  Color _fill;
  set fill(Color value) {
    if (value == _fill) return;
    _fill = value;
    markNeedsPaint();
  }

  Color get border => _border;
  Color _border;
  set border(Color value) {
    if (value == _border) return;
    _border = value;
    markNeedsPaint();
  }

  /// The boxes to paint, one per line of each code span.
  List<InlineCodeFragment> fragments() {
    final result = <InlineCodeFragment>[];
    void visit(RenderObject object) {
      if (object is RenderParagraph) {
        _addFragments(object, result);
      } else {
        object.visitChildren(visit);
      }
    }

    final child = this.child;
    if (child != null) visit(child);
    return result;
  }

  void _addFragments(RenderParagraph paragraph, List<InlineCodeFragment> out) {
    final ranges = <List<TextRange>>[];
    var offset = 0;
    void walk(InlineSpan span) {
      if (span is InlineCodeSpan) {
        final text = span.toPlainText(includeSemanticsLabels: false);
        final words = _word.allMatches(text).toList();
        if (words.isNotEmpty) {
          ranges.add([
            if (words.length <= _wordLimit)
              for (final word in words)
                TextRange(start: offset + word.start, end: offset + word.end)
            else
              TextRange(
                start: offset + words.first.start,
                end: offset + words.last.end,
              ),
          ]);
        }
        offset += text.length;
      } else if (span is TextSpan) {
        offset += span.text?.length ?? 0;
        for (final child in span.children ?? const <InlineSpan>[]) {
          walk(child);
        }
      } else if (span is PlaceholderSpan) {
        offset += 1;
      }
    }

    walk(paragraph.text);
    if (ranges.isEmpty) return;
    final transform = paragraph.getTransformTo(this);
    for (final words in ranges) {
      final lines = <Rect>[];
      TextDirection? direction;
      for (final word in words) {
        for (final box in paragraph.getBoxesForSelection(
          TextSelection(baseOffset: word.start, extentOffset: word.end),
        )) {
          final rect = box.toRect();
          if (rect.width <= 0) continue;
          direction ??= box.direction;
          if (lines.isNotEmpty &&
              (lines.last.center.dy - rect.center.dy).abs() < rect.height / 2) {
            lines.last = lines.last.expandToInclude(rect);
          } else {
            lines.add(rect);
          }
        }
      }
      final ltr = direction != TextDirection.rtl;
      for (final (index, line) in lines.indexed) {
        final start = index == 0, end = index == lines.length - 1;
        out.add((
          rect: MatrixUtils.transformRect(
            transform,
            Rect.fromLTRB(
              line.left - inlineCodePadding,
              line.top - 1,
              line.right + inlineCodePadding,
              line.bottom + 1,
            ),
          ),
          closedLeft: ltr ? start : end,
          closedRight: ltr ? end : start,
        ));
      }
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final fragments = this.fragments();
    if (fragments.isNotEmpty) {
      final fill = Paint()..color = _fill;
      final stroke = Paint()
        ..color = _border
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1;
      final canvas = context.canvas;
      for (final (:rect, :closedLeft, :closedRight) in fragments) {
        final box = rect.shift(offset);
        canvas
          ..drawRRect(
            RRect.fromRectAndCorners(
              box,
              topLeft: closedLeft ? _radius : Radius.zero,
              bottomLeft: closedLeft ? _radius : Radius.zero,
              topRight: closedRight ? _radius : Radius.zero,
              bottomRight: closedRight ? _radius : Radius.zero,
            ),
            fill,
          )
          ..drawPath(
            _outline(box.deflate(.5), closedLeft, closedRight),
            stroke,
          );
      }
    }
    super.paint(context, offset);
  }

  /// The border without the sides where the code continues on another line.
  static Path _outline(Rect box, bool closedLeft, bool closedRight) {
    final r = _radius.x;
    final path = Path();
    if (closedLeft) {
      path
        ..moveTo(box.left, box.bottom - r)
        ..lineTo(box.left, box.top + r)
        ..arcToPoint(Offset(box.left + r, box.top), radius: _radius);
    } else {
      path.moveTo(box.left, box.top);
    }
    if (closedRight) {
      path
        ..lineTo(box.right - r, box.top)
        ..arcToPoint(Offset(box.right, box.top + r), radius: _radius)
        ..lineTo(box.right, box.bottom - r)
        ..arcToPoint(Offset(box.right - r, box.bottom), radius: _radius);
    } else {
      path
        ..lineTo(box.right, box.top)
        ..moveTo(box.right, box.bottom);
    }
    if (closedLeft) {
      path
        ..lineTo(box.left + r, box.bottom)
        ..arcToPoint(Offset(box.left, box.bottom - r), radius: _radius);
    } else {
      path.lineTo(box.left, box.bottom);
    }
    return path;
  }
}
