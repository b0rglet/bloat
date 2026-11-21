import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';

import 'glass_theme.dart';

/// A bounded backdrop material with a soft body and specular edge.
///
/// This is a Flutter approximation, not an AppKit platform view. Use it for
/// floating controls/navigation over content, rather than glazing every card.
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    super.key,
    required this.child,
    this.material = GlassMaterial.regular,
    this.borderRadius = const BorderRadius.all(Radius.circular(24)),
    this.padding = EdgeInsets.zero,
    this.tint,
    this.highlighted = false,
    this.focused = false,
    this.shadow = true,
    this.showBorder = true,
  });

  final Widget child;
  final GlassMaterial material;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry padding;
  final Color? tint;
  final bool highlighted, focused, shadow;

  /// Structural window planes can use a separator supplied by their host.
  final bool showBorder;

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final opaque = GlassTheme.opaqueOf(context);
    final contrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final dark = theme.isDark;
    final macOS = GlassTheme.platformOf(context) == TargetPlatform.macOS;
    final active = !macOS || theme.windowActive;
    final clear = material == GlassMaterial.clear;
    final base = opaque
        ? theme.solidSurface
        : theme.palette.material.withValues(
            alpha: clear
                ? (dark ? .40 : .34)
                : macOS
                ? (active ? (dark ? .84 : .86) : .94)
                : (dark ? .88 : .80),
          );
    final body = tint == null
        ? base
        : Color.alphaBlend(tint!.withValues(alpha: opaque ? .10 : .14), base);
    final edge = focused
        ? theme.focusRing
        : opaque
        ? theme.palette.border
        : theme.palette.highlight;
    final shape = BoxDecoration(
      borderRadius: borderRadius,
      boxShadow: shadow
          ? [
              BoxShadow(
                color: theme.palette.shadow.withValues(
                  alpha: (dark ? .25 : .12) * (active ? 1 : .55),
                ),
                blurRadius: macOS ? 20 : 28,
                offset: Offset(0, macOS ? 6 : 10),
              ),
              BoxShadow(
                color: theme.palette.shadow.withValues(alpha: dark ? .16 : .05),
                blurRadius: 3,
                offset: const Offset(0, 1),
              ),
            ]
          : null,
    );
    Widget content = DecoratedBox(
      decoration: BoxDecoration(
        color: body,
        borderRadius: borderRadius,
        gradient: opaque
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.alphaBlend(
                    theme.palette.highlight.withValues(
                      alpha: highlighted && active
                          ? .17
                          : macOS
                          ? (dark ? .045 : .09)
                          : (dark ? .07 : .13),
                    ),
                    body,
                  ),
                  Color.alphaBlend(
                    theme.palette.highlight.withValues(alpha: .015),
                    body,
                  ),
                  Color.alphaBlend(
                    theme.palette.highlight.withValues(
                      alpha: macOS ? (dark ? .02 : .04) : (dark ? .035 : .08),
                    ),
                    body,
                  ),
                ],
                stops: const [0, .54, 1],
              ),
      ),
      child: DefaultTextStyle.merge(
        style: TextStyle(color: theme.foreground),
        child: IconTheme.merge(
          data: IconThemeData(color: theme.foreground, size: 20),
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
    if (!opaque && theme.blur > 0) {
      content = BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: theme.blur,
          sigmaY: theme.blur,
          tileMode: ui.TileMode.clamp,
        ),
        child: content,
      );
    }
    return DecoratedBox(
      decoration: shape,
      child: ClipRRect(
        borderRadius: borderRadius,
        child: CustomPaint(
          foregroundPainter: !showBorder && !focused && !contrast
              ? null
              : _GlassEdge(
                  borderRadius,
                  contrast && !focused ? theme.foreground : edge,
                  opaque,
                  contrast,
                  focused,
                  (dark ? .55 : 1) * (active ? 1 : .55),
                  macOS && !opaque
                      ? theme.palette.shadow.withValues(alpha: dark ? .32 : .18)
                      : null,
                ),
          child: content,
        ),
      ),
    );
  }
}

class _GlassEdge extends CustomPainter {
  const _GlassEdge(
    this.radius,
    this.color,
    this.opaque,
    this.contrast,
    this.focused,
    this.strength,
    this.outline,
  );
  final BorderRadius radius;
  final Color color;
  final bool opaque, contrast, focused;
  final double strength;
  final Color? outline;

  @override
  void paint(Canvas canvas, Size size) {
    final width = focused || contrast ? 2.0 : 1.0;
    final rect = (Offset.zero & size).deflate(width / 2);
    final shape = radius.toRRect(rect);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    // A dark outer seam and a finer inner light edge remain legible against
    // both pale and dark backdrops without a heavy frame around each control.
    if (outline != null && !focused && !contrast && !opaque) {
      canvas.drawRRect(shape, paint..color = outline!);
    }
    if (focused || contrast || opaque) {
      paint.color = color.withValues(alpha: 1);
    } else {
      paint.shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          color.withValues(alpha: .88 * strength),
          color.withValues(alpha: .16 * strength),
          color.withValues(alpha: .40 * strength),
          color.withValues(alpha: .72 * strength),
        ],
        stops: const [0, .40, .72, 1],
      ).createShader(rect);
    }
    canvas.drawRRect(
      outline != null && !focused && !contrast && !opaque
          ? radius.toRRect(rect.deflate(.5))
          : shape,
      paint,
    );
  }

  @override
  bool shouldRepaint(_GlassEdge old) =>
      radius != old.radius ||
      color != old.color ||
      opaque != old.opaque ||
      contrast != old.contrast ||
      focused != old.focused ||
      strength != old.strength ||
      outline != old.outline;
}
