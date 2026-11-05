import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Horizontal paging around a vertical media list. The list retains Flutter's
/// normal vertical gesture recognition, wheel deltas and momentum.
class MediaPageGestures extends StatefulWidget {
  const MediaPageGestures({
    super.key,
    required this.enabled,
    required this.onEarlier,
    required this.onNewer,
    required this.child,
  });

  final bool enabled;
  final VoidCallback? onEarlier, onNewer;
  final Widget child;

  @override
  State<MediaPageGestures> createState() => _MediaPageGesturesState();
}

class _MediaPageGesturesState extends State<MediaPageGestures> {
  static const _pageDistance = 72.0;
  static const _wheelQuiet = Duration(milliseconds: 220);
  double _dragDistance = 0;
  bool _dragHandled = false, _wheelHandled = false;
  Offset _wheelDistance = Offset.zero;
  Axis? _wheelAxis;
  Timer? _wheelEnd;

  void _page({required bool earlier}) {
    if (!widget.enabled) return;
    (earlier ? widget.onEarlier : widget.onNewer)?.call();
  }

  void _dragDown(DragDownDetails _) {
    _dragDistance = 0;
    _dragHandled = !widget.enabled;
  }

  void _dragUpdate(DragUpdateDetails details) {
    if (_dragHandled) return;
    _dragDistance += details.primaryDelta!;
    if (_dragDistance.abs() < _pageDistance) return;
    // Consume even an edge swipe or a failed request until fingers lift.
    _dragHandled = true;
    _page(earlier: _dragDistance < 0);
  }

  void _resetWheel() {
    _wheelEnd?.cancel();
    _wheelEnd = null;
    _wheelDistance = Offset.zero;
    _wheelAxis = null;
    _wheelHandled = false;
  }

  void _pointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollInertiaCancelEvent) {
      _resetWheel();
      return;
    }
    if (event is! PointerScrollEvent) return;
    if (_wheelEnd == null) _wheelHandled = !widget.enabled;
    _wheelEnd?.cancel();
    // Wheel events have no gesture-end event. Treat an uninterrupted burst,
    // including its momentum tail, as one gesture.
    _wheelEnd = Timer(_wheelQuiet, _resetWheel);
    var delta = event.scrollDelta;
    final modifiers = ScrollConfiguration.of(context).pointerAxisModifiers;
    if (event.kind == PointerDeviceKind.mouse &&
        HardwareKeyboard.instance.logicalKeysPressed.any(modifiers.contains)) {
      delta = Offset(delta.dy, delta.dx);
    }
    _wheelDistance += delta;
    if (_wheelAxis == null) {
      if (_wheelDistance.distance < 12) return;
      _wheelAxis = _wheelDistance.dx.abs() > _wheelDistance.dy.abs() * 1.5
          ? Axis.horizontal
          : Axis.vertical;
    }
    if (_wheelAxis != Axis.horizontal) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      event.respond(allowPlatformDefault: false);
      if (_wheelHandled || _wheelDistance.dx.abs() < _pageDistance) return;
      _wheelHandled = true;
      // Scroll deltas move the viewport; drag deltas move its content.
      _page(earlier: _wheelDistance.dx > 0);
    });
  }

  @override
  void dispose() {
    _wheelEnd?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    supportedDevices: const {
      PointerDeviceKind.touch,
      PointerDeviceKind.trackpad,
    },
    dragStartBehavior: DragStartBehavior.down,
    onHorizontalDragDown: _dragDown,
    onHorizontalDragUpdate: _dragUpdate,
    onHorizontalDragEnd: (_) => _dragHandled = true,
    onHorizontalDragCancel: () => _dragHandled = true,
    child: Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        // This transparent hit-test entry sees signals before the scrollable,
        // so a horizontal wheel gesture cannot also scroll the list vertically.
        // It does not consume clicks or register vertical signals.
        Positioned.fill(
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerSignal: _pointerSignal,
          ),
        ),
      ],
    ),
  );
}
