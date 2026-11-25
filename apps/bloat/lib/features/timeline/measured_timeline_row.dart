import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Registers render objects directly so layout never queries inactive Elements
/// or reads another render object's private layout size.
class MeasuredTimelineRow extends SingleChildRenderObjectWidget {
  const MeasuredTimelineRow({
    super.key,
    required this.id,
    required this.rows,
    this.onHeight,
    required super.child,
  });
  final String id;
  final Map<String, RenderTimelineRow> rows;
  final void Function(String, double)? onHeight;
  @override
  RenderTimelineRow createRenderObject(BuildContext context) =>
      RenderTimelineRow(id, rows, onHeight);
}

class RenderTimelineRow extends RenderProxyBox {
  RenderTimelineRow(this.id, this.rows, this.onHeight);
  final String id;
  final Map<String, RenderTimelineRow> rows;
  final void Function(String, double)? onHeight;
  Size? measuredSize;
  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    rows[id] = this;
  }

  @override
  void detach() {
    if (identical(rows[id], this)) rows.remove(id);
    super.detach();
  }

  @override
  void performLayout() {
    super.performLayout();
    measuredSize = Size(size.width, size.height);
    onHeight?.call(id, size.height);
  }

  /// Physical top and viewport height after the sliver's current layout pass.
  /// The list is vertical; sliver parent data supplies all transforms without
  /// calling localToGlobal while unrelated boxes are in performLayout.
  (double, double)? get viewportPosition {
    if (!attached || measuredSize == null) return null;
    var top = 0.0;
    RenderObject current = this;
    while (true) {
      final parent = current.parent;
      if (parent == null) return null;
      final data = current.parentData;
      if (parent is RenderSliverMultiBoxAdaptor) {
        if (data is! SliverMultiBoxAdaptorParentData ||
            data.keptAlive ||
            data.layoutOffset == null ||
            parent.geometry == null) {
          return null;
        }
        final main = data.layoutOffset! - parent.constraints.scrollOffset;
        final direction = applyGrowthDirectionToAxisDirection(
          parent.constraints.axisDirection,
          parent.constraints.growthDirection,
        );
        if (direction == AxisDirection.up) {
          top += parent.geometry!.paintExtent - measuredSize!.height - main;
        } else if (direction == AxisDirection.down) {
          top += main;
        } else {
          return null;
        }
      } else if (data is BoxParentData) {
        top += data.offset.dy;
      } else if (data is SliverPhysicalParentData) {
        top += data.paintOffset.dy;
      }
      if (parent is RenderViewport) {
        return (top, parent.constraints.maxHeight);
      }
      if (parent is RenderShrinkWrappingViewport &&
          current is RenderSliver &&
          data is SliverLogicalParentData) {
        // The compact thread viewport sets its scroll dimension before it
        // assigns its own box size. Row restoration runs during that layout.
        final position = parent.offset;
        final layoutOffset = data.layoutOffset;
        final geometry = current.geometry;
        if (position is! ScrollPosition ||
            !position.hasViewportDimension ||
            layoutOffset == null ||
            geometry == null) {
          return null;
        }
        final height = position.viewportDimension;
        return switch (parent.axisDirection) {
          AxisDirection.up => (
            top + height - layoutOffset - geometry.paintExtent,
            height,
          ),
          AxisDirection.down => (top + layoutOffset, height),
          _ => null,
        };
      }
      current = parent;
    }
  }
}
