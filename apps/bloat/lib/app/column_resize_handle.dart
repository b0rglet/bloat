import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'native_widgets.dart';

/// A vertical divider. Arrows move the divider in screen coordinates, while
/// accessibility actions always describe the width of the named column.
class ColumnResizeHandle extends StatefulWidget {
  const ColumnResizeHandle({
    super.key,
    required this.label,
    required this.width,
    required this.minWidth,
    required this.maxWidth,
    required this.onResize,
    required this.onReset,
    this.columnOnRight = false,
    this.lineColor,
    this.lineKey,
  });

  final String label;
  final double width, minWidth, maxWidth;
  final ValueChanged<double> onResize;
  final VoidCallback onReset;
  final bool columnOnRight;
  final Color? lineColor;
  final Key? lineKey;

  @override
  State<ColumnResizeHandle> createState() => _ColumnResizeHandleState();
}

class _ColumnResizeHandleState extends State<ColumnResizeHandle> {
  final _focus = FocusNode();
  bool _hovered = false, _focused = false;
  double? _dragWidth;

  double _clamp(double width) => width.clamp(widget.minWidth, widget.maxWidth);
  double _delta(double dx) => widget.columnOnRight ? -dx : dx;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final highlighted = _hovered || _dragWidth != null || _focused;
    final larger = _clamp(widget.width + 8);
    final smaller = _clamp(widget.width - 8);
    void endDrag() => setState(() => _dragWidth = null);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            widget.onResize(_clamp(widget.width + _delta(-8))),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            widget.onResize(_clamp(widget.width + _delta(8))),
        const SingleActivator(LogicalKeyboardKey.home): widget.onReset,
      },
      child: Focus(
        focusNode: _focus,
        onFocusChange: (value) => setState(() => _focused = value),
        child: Semantics(
          label: widget.label,
          hint: 'Drag or use Left and Right to resize. Double-click or press Home to reset.',
          value: '${widget.width.round()} pixels',
          increasedValue: '${larger.round()} pixels',
          decreasedValue: '${smaller.round()} pixels',
          onIncrease: () => widget.onResize(larger),
          onDecrease: () => widget.onResize(smaller),
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeColumn,
            opaque: false,
            hitTestBehavior: HitTestBehavior.translucent,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              // A trackpad click-drag arrives as a mouse drag. Keep the
              // underlying scrollable in the hit path for two-finger pans.
              supportedDevices: const {
                PointerDeviceKind.mouse,
                PointerDeviceKind.touch,
                PointerDeviceKind.stylus,
              },
              behavior: HitTestBehavior.translucent,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: (_) {
                _focus.requestFocus();
                setState(() => _dragWidth = widget.width);
              },
              onHorizontalDragUpdate: (details) {
                final next = _clamp(_dragWidth! + _delta(details.delta.dx));
                if (next == _dragWidth) return;
                _dragWidth = next;
                widget.onResize(next);
              },
              onHorizontalDragEnd: (_) => endDrag(),
              onHorizontalDragCancel: endDrag,
              onDoubleTap: widget.onReset,
              child: IgnorePointer(
                child: ColoredBox(
                  color: highlighted
                      ? colors.accent.withValues(alpha: .035)
                      : CupertinoColors.transparent,
                  child: Center(
                    child: SizedBox(
                      width: highlighted ? 2 : 1,
                      child: ColoredBox(
                        key: widget.lineKey,
                        color: highlighted
                            ? colors.accent.withValues(alpha: .65)
                            : widget.lineColor ?? colors.border,
                        child: const SizedBox.expand(),
                      ),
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
