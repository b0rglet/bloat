import 'package:flutter/gestures.dart';

import '../../app/native_widgets.dart';

import 'package:flutter/services.dart';

import 'timeline_layout.dart';

class UsernameColumnHandle extends StatefulWidget {
  const UsernameColumnHandle({
    super.key,
    required this.width,
    required this.maxWidth,
    required this.onResize,
    required this.onReset,
  });

  final double width;
  final double maxWidth;
  final ValueChanged<double> onResize;
  final VoidCallback onReset;

  @override
  State<UsernameColumnHandle> createState() => _UsernameColumnHandleState();
}

class _UsernameColumnHandleState extends State<UsernameColumnHandle> {
  final _focus = FocusNode();
  bool _hovered = false;
  bool _dragging = false;
  bool _focused = false;
  double _dragWidth = 0;

  void _resize(double width) => widget.onResize(
    width.clamp(TimelineLayout.minUsernameWidth, widget.maxWidth),
  );

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final highlighted = _hovered || _dragging || _focused;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _resize(widget.width - 8),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _resize(widget.width + 8),
        const SingleActivator(LogicalKeyboardKey.home): widget.onReset,
      },
      child: Focus(
        focusNode: _focus,
        onFocusChange: (value) => setState(() => _focused = value),
        child: Semantics(
          label: 'Username column width',
          hint: 'Drag to resize. Double-click or press Home to reset.',
          value: '${widget.width.round()} pixels',
          increasedValue:
              '${(widget.width + 8).clamp(TimelineLayout.minUsernameWidth, widget.maxWidth).round()} pixels',
          decreasedValue:
              '${(widget.width - 8).clamp(TimelineLayout.minUsernameWidth, widget.maxWidth).round()} pixels',
          onIncrease: () => _resize(widget.width + 8),
          onDecrease: () => _resize(widget.width - 8),
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeColumn,
            opaque: false,
            hitTestBehavior: HitTestBehavior.translucent,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              // Clicking and dragging a trackpad is reported as a mouse drag;
              // its two-finger pan events must remain scrolling gestures.
              supportedDevices: const {
                PointerDeviceKind.mouse,
                PointerDeviceKind.touch,
                PointerDeviceKind.stylus,
              },
              // The scrollable remains in the hit path under the divider, so
              // trackpad/wheel scrolling also works over this narrow strip.
              behavior: HitTestBehavior.translucent,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: (_) {
                _dragWidth = widget.width;
                _focus.requestFocus();
                setState(() => _dragging = true);
              },
              onHorizontalDragUpdate: (details) {
                _dragWidth = (_dragWidth + details.delta.dx).clamp(
                  TimelineLayout.minUsernameWidth,
                  widget.maxWidth,
                );
                _resize(_dragWidth);
              },
              onHorizontalDragEnd: (_) => setState(() => _dragging = false),
              onHorizontalDragCancel: () => setState(() => _dragging = false),
              onDoubleTap: widget.onReset,
              child: IgnorePointer(
                child: ColoredBox(
                  color: highlighted
                      ? colors.accent.withValues(alpha: .035)
                      : CupertinoColors.transparent,
                  child: Center(
                    child: Container(
                      width: highlighted ? 2 : 1,
                      color: highlighted
                          ? colors.accent.withValues(alpha: .65)
                          : colors.border.withValues(alpha: .35),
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
