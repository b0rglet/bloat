import 'package:glass/glass.dart';

import '../../app/native_widgets.dart';

/// The touch composer's send button: a filled circle at the end of the
/// message field, concentric with its rounded end and centered in a full
/// touch target, as on iOS. The desktop keeps its toolbar button.
class ComposerSendButton extends StatelessWidget {
  const ComposerSendButton({
    super.key,
    required this.onPressed,
    required this.label,
    this.edit = false,
    this.busy = false,
  });
  final VoidCallback? onPressed;
  final String label;

  /// Saves an edit, shown as a checkmark instead of an arrow.
  final bool edit;

  /// Sending, shown as an activity indicator in the circle.
  final bool busy;

  static const extent = 44.0, diameter = 32.0;

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final enabled = onPressed != null;
    final ink = enabled || busy
        ? theme.accentForeground
        : theme.disabledForeground;
    return Semantics(
      container: true,
      label: label,
      child: CupertinoButton(
        padding: EdgeInsets.zero,
        minimumSize: const Size.square(extent),
        onPressed: onPressed,
        child: SizedBox.square(
          dimension: extent,
          // The field's end is a half circle as tall as this target, inset
          // by the field's padding, so the circle sits concentric with it.
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 2),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: enabled || busy
                      ? theme.accent.withValues(alpha: 1)
                      : Color.alphaBlend(
                          theme.disabledForeground.withValues(alpha: .12),
                          theme.solidSurface,
                        ),
                ),
                child: SizedBox.square(
                  dimension: diameter,
                  child: Center(
                    child: busy
                        ? BloatActivityIndicator(radius: 7, color: ink)
                        : CustomPaint(
                            size: const Size.square(16),
                            painter: _Glyph(edit: edit, color: ink),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A bold arrow or checkmark with rounded ends, heavier than the icon font's.
class _Glyph extends CustomPainter {
  const _Glyph({required this.edit, required this.color});
  final bool edit;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 16;
    final path = Path();
    if (edit) {
      path
        ..moveTo(3 * s, 8.5 * s)
        ..lineTo(6.5 * s, 12 * s)
        ..lineTo(13 * s, 4.5 * s);
    } else {
      path
        ..moveTo(8 * s, 14 * s)
        ..lineTo(8 * s, 2.5 * s)
        ..moveTo(3 * s, 7.5 * s)
        ..lineTo(8 * s, 2.5 * s)
        ..lineTo(13 * s, 7.5 * s);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2 * s
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_Glyph old) => old.edit != edit || old.color != color;
}
