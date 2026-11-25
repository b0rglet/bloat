import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'scope.dart';

/// Centers a standalone panel in a full Flutter view, or in one unfolded pane.
/// Give it the whole view before applying SafeArea or keyboard padding. A
/// keyboard changes the visible center. System controls and cameras limit
/// where the child can go without moving that center.
class DuoSafeCenter extends DuoSafeAlign {
  const DuoSafeCenter({super.key, super.anchorPoint, required super.child});
}

/// Positions a panel relative to the visible view, then fits it around any
/// obstructions. An optional [anchorPoint] in view coordinates selects the
/// nearest fold pane, for example the pane from which a dialog was opened.
class DuoSafeAlign extends StatelessWidget {
  const DuoSafeAlign({
    super.key,
    this.alignment = Alignment.center,
    this.anchorPoint,
    required this.child,
  });
  final Alignment alignment;
  final Offset? anchorPoint;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final layout = DuoLayoutScope.of(context);
    final media = MediaQuery.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final view = Offset.zero & size;
        final visible = media.viewInsets.deflateRect(view);
        final safe = visible.intersect(media.viewPadding.deflateRect(view));
        final geometry = layout.forViewport(size, media.displayFeatures);
        Rect? pane;
        var regions = <Rect>[];
        var largestArea = 0.0;
        var nearest = double.infinity;
        for (final candidate in geometry.panesIn(safe)) {
          final clear = geometry.clearRectsIn(candidate);
          final point = anchorPoint;
          final distance = point == null
              ? 0.0
              : (point -
                        Offset(
                          point.dx.clamp(candidate.left, candidate.right),
                          point.dy.clamp(candidate.top, candidate.bottom),
                        ))
                    .distanceSquared;
          for (final region in clear) {
            final area = region.width * region.height;
            if (distance < nearest ||
                (distance == nearest && area > largestArea)) {
              nearest = distance;
              largestArea = area;
              pane = candidate;
              regions = clear;
            }
          }
        }
        // Restore the visible edges for the alignment target, retaining any
        // interior boundaries introduced by a fold.
        final reference = pane == null
            ? visible
            : Rect.fromLTRB(
                pane.left == safe.left ? visible.left : pane.left,
                pane.top == safe.top ? visible.top : pane.top,
                pane.right == safe.right ? visible.right : pane.right,
                pane.bottom == safe.bottom ? visible.bottom : pane.bottom,
              );
        return Offstage(
          offstage: pane == null,
          child: _PanelLayout(
            pane: pane ?? view,
            regions: pane == null ? [view] : regions,
            reference: reference,
            alignment: alignment,
            child: MediaQuery(
              data: media.copyWith(
                padding: EdgeInsets.zero,
                viewPadding: EdgeInsets.zero,
                viewInsets: EdgeInsets.zero,
                displayFeatures: const [],
              ),
              child: child,
            ),
          ),
        );
      },
    );
  }
}

class _PanelLayout extends SingleChildRenderObjectWidget {
  const _PanelLayout({
    required this.pane,
    required this.regions,
    required this.reference,
    required this.alignment,
    required super.child,
  });
  final Rect pane;
  final List<Rect> regions;
  final Rect reference;
  final Alignment alignment;

  @override
  _RenderPanel createRenderObject(BuildContext context) => _RenderPanel(this);

  @override
  void updateRenderObject(BuildContext context, _RenderPanel renderObject) {
    renderObject.layoutSpec = this;
  }
}

class _RenderPanel extends RenderShiftedBox {
  _RenderPanel(this._spec) : super(null);
  _PanelLayout _spec;
  set layoutSpec(_PanelLayout value) {
    _spec = value;
    markNeedsLayout();
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void performLayout() {
    size = constraints.biggest;
    final panel = child!;
    panel.layout(BoxConstraints.loose(_spec.pane.size), parentUsesSize: true);
    final preferred = panel.size;
    var best = Rect.zero;
    var bestArea = -1.0;
    var bestDistance = double.infinity;
    for (final region in _spec.regions) {
      final fit = Size(
        math.min(region.width, preferred.width),
        math.min(region.height, preferred.height),
      );
      final area = fit.width * fit.height;
      final distance = (_position(region, fit) - _target(fit)).distanceSquared;
      if (area > bestArea || (area == bestArea && distance < bestDistance)) {
        best = region;
        bestArea = area;
        bestDistance = distance;
      }
    }
    // Most panels fit at their natural size on the first layout. Only shrink
    // when every placement of that size crosses an obstruction.
    if (preferred.width > best.width || preferred.height > best.height) {
      panel.layout(BoxConstraints.loose(best.size), parentUsesSize: true);
    }
    (panel.parentData! as BoxParentData).offset = _position(best, panel.size);
  }

  Offset _target(Size panel) =>
      _spec.alignment.inscribe(panel, _spec.reference).topLeft;

  Offset _position(Rect region, Size panel) {
    final target = _target(panel);
    return Offset(
      target.dx.clamp(
        region.left,
        math.max(region.left, region.right - panel.width),
      ),
      target.dy.clamp(
        region.top,
        math.max(region.top, region.bottom - panel.height),
      ),
    );
  }
}
