import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'glass_theme.dart';

/// A desktop help tag using the host palette, without Material dependencies.
class GlassTooltip extends StatefulWidget {
  const GlassTooltip({
    super.key,
    required this.message,
    required this.child,
    this.excludeFromSemantics = false,
    this.waitDuration = const Duration(milliseconds: 500),
  });
  final String message;
  final Widget child;
  final bool excludeFromSemantics;
  final Duration waitDuration;
  @override
  State<GlassTooltip> createState() => _GlassTooltipState();
}

class _GlassTooltipState extends State<GlassTooltip> {
  final _portal = OverlayPortalController();
  Timer? _timer;
  void _hide() {
    _timer?.cancel();
    if (_portal.isShowing) _portal.hide();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    tooltip: widget.excludeFromSemantics ? null : widget.message,
    child: MouseRegion(
      onEnter: (_) {
        _timer?.cancel();
        _timer = Timer(widget.waitDuration, () {
          if (mounted && widget.message.isNotEmpty) _portal.show();
        });
      },
      onExit: (_) => _hide(),
      child: Listener(
        onPointerDown: (_) => _hide(),
        child: OverlayPortal(
          controller: _portal,
          overlayChildBuilder: (overlayContext) {
            final target = context.findRenderObject()! as RenderBox;
            final overlay =
                Overlay.of(context).context.findRenderObject()! as RenderBox;
            final position = overlay.globalToLocal(
              target.localToGlobal(Offset.zero),
            );
            final theme = GlassTheme.of(context);
            return IgnorePointer(
              child: CustomSingleChildLayout(
                delegate: _HelpTagPosition(position & target.size),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.palette.material,
                      border: Border.all(color: theme.palette.border),
                      borderRadius: BorderRadius.circular(5),
                      boxShadow: [
                        BoxShadow(
                          color: theme.palette.shadow.withValues(alpha: .12),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      child: Text(
                        widget.message,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.3,
                          fontFamily: '.AppleSystemUIFont',
                          color: theme.foreground,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
          child: widget.child,
        ),
      ),
    ),
  );
}

class _HelpTagPosition extends SingleChildLayoutDelegate {
  _HelpTagPosition(this.target);
  final Rect target;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) => BoxConstraints(
    maxWidth: math.max(0, c.maxWidth - 16),
    maxHeight: math.max(0, c.maxHeight - 16),
  );
  @override
  Offset getPositionForChild(Size size, Size child) {
    final x = (target.center.dx - child.width / 2).clamp(
      8.0,
      math.max(8.0, size.width - child.width - 8),
    );
    final preferred = target.bottom + 6;
    final y = preferred + child.height < size.height - 8
        ? preferred
        : math.max(8.0, target.top - child.height - 6);
    return Offset(x.toDouble(), y.toDouble());
  }

  @override
  bool shouldRelayout(_HelpTagPosition old) => old.target != target;
}
