import 'package:flutter/widgets.dart';

/// Corrects content changes during viewport layout, before painting. User input
/// and ballistic motion still go through the platform's normal scroll physics.
class AnchoredScrollController extends ScrollController {
  AnchoredScrollController({
    required this.resolvePixels,
    required this.onViewportResize,
    this.initialPixels,
  }) : super(keepScrollOffset: false);
  final double? Function(double min, double max) resolvePixels;
  final VoidCallback onViewportResize;
  final double? Function()? initialPixels;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _AnchoredPosition(
    physics: physics,
    context: context,
    oldPosition: oldPosition,
    resolvePixels: resolvePixels,
    onViewportResize: onViewportResize,
    initialPixels: initialPixels?.call() ?? 0,
  );
}

class _AnchoredPosition extends ScrollPositionWithSingleContext {
  _AnchoredPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
    required this.resolvePixels,
    required this.onViewportResize,
    required super.initialPixels,
  }) : super(keepScrollOffset: false);
  final double? Function(double min, double max) resolvePixels;
  final VoidCallback onViewportResize;

  @override
  bool applyViewportDimension(double viewportDimension) {
    if (hasViewportDimension && this.viewportDimension != viewportDimension) {
      onViewportResize();
    }
    return super.applyViewportDimension(viewportDimension);
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final target = resolvePixels(minScrollExtent, maxScrollExtent);
    if (target != null && (target - pixels).abs() > .1) {
      // Also invalidate dimensions so a running ballistic simulation resumes
      // from the corrected origin with the platform's existing velocity.
      correctBy(target - pixels);
      return false;
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}
