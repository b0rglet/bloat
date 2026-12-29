import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:fold_layout/fold_layout.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart' show SystemChrome, DeviceOrientation;

import 'theme.dart';
import '../platform/mobile_platform.dart';

/// Flutter's popup routes select a sub-screen from the root MediaQuery.
/// Supply UIKit's regions to those routes as well as to the chat layout.
class MobileDisplayFeatures extends StatefulWidget {
  const MobileDisplayFeatures({super.key, required this.child});
  final Widget child;
  @override
  State<MobileDisplayFeatures> createState() => _MobileDisplayFeaturesState();
}

class _MobileDisplayFeaturesState extends State<MobileDisplayFeatures> {
  bool _portraitOnly = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final closed =
        FoldLayoutScope.of(context).hingeStatus == FoldHingeStatus.closed;
    if (closed == _portraitOnly) return;
    _portraitOnly = closed;
    unawaited(
      SystemChrome.setPreferredOrientations(
        closed ? const [DeviceOrientation.portraitUp] : const [],
      ),
    );
  }

  @override
  void dispose() {
    if (_portraitOnly) {
      unawaited(SystemChrome.setPreferredOrientations(const []));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final duo = FoldLayoutScope.of(context);
    final bounds = {
      for (final feature in media.displayFeatures) feature.bounds,
    };
    final extra = [
      for (final (rect, type) in [
        for (final r in duo.divisions) (r, DisplayFeatureType.hinge),
        for (final r in duo.occlusions) (r, DisplayFeatureType.cutout),
      ])
        if (duo.matchesView(media.size) && bounds.add(rect))
          DisplayFeature(
            bounds: rect,
            type: type,
            state: DisplayFeatureState.unknown,
          ),
    ];
    return MediaQuery(
      data: extra.isEmpty
          ? media
          : media.copyWith(
              displayFeatures: [...media.displayFeatures, ...extra],
            ),
      child: widget.child,
    );
  }
}

/// A standalone page whose panel can use the middle of the display even
/// when the system controls occupy a single edge.
class BloatCenteredPage extends StatelessWidget {
  const BloatCenteredPage({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final mobile = mobilePlatform;
    return CupertinoPageScaffold(
      resizeToAvoidBottomInset: !mobile,
      child: BloatOverlayAlignment(child: child),
    );
  }
}

/// Shared placement for app-owned pages, dialogs and edge notices.
class BloatOverlayAlignment extends StatelessWidget {
  const BloatOverlayAlignment({
    super.key,
    this.alignment = Alignment.center,
    this.anchorPoint,
    required this.child,
  });
  final Alignment alignment;
  final Offset? anchorPoint;
  final Widget child;

  @override
  Widget build(BuildContext context) => mobilePlatform
      ? FoldSafeAlign(
          alignment: alignment,
          anchorPoint: anchorPoint,
          child: child,
        )
      : Align(alignment: alignment, child: child);
}

/// View coordinates of the control or pane presenting a popup.
Offset? mobilePopupAnchor(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return null;
  // App-level commands have no originating pane. Use the same default pane
  // as a standalone page when the caller covers the whole view.
  if (box.size == MediaQuery.sizeOf(context)) return null;
  final point = box.localToGlobal(box.size.center(Offset.zero));
  return point.isFinite ? point : null;
}

/// All rectangles are in the root Flutter view's logical coordinates. Apply
/// edge and keyboard insets once, before asking UIKit's geometry for panes.
class MobileLayout {
  MobileLayout._(
    this.primary,
    this.detail,
    this.bar,
    this.barAxis, [
    this.chatBottomInset = 0,
  ]);
  final double chatBottomInset;
  final Rect primary;
  final Rect? detail, bar;
  final Axis barAxis;
  static const double sideControlExtent = 50;
  static const double sideActionSpacing = 8;
  static const double sideGroupSpacing = 12;
  static double sideControlsHeight(int actions) =>
      (3 + actions) * sideControlExtent +
      (actions == 0 ? 0 : (actions - 1) * sideActionSpacing + sideGroupSpacing);
  bool get hasSideBar => barAxis == Axis.vertical && bar != null;
  bool get fitsSideAction => fitsSideActions(1);
  bool fitsSideActions(int count) =>
      hasSideBar && bar!.height >= sideControlsHeight(count);

  factory MobileLayout.resolve(
    Size size,
    MediaQueryData media,
    FoldLayout duo, {
    bool navigation = true,
    bool detailOpen = false,
  }) {
    final padding = media.viewPadding;
    final keyboard = media.viewInsets;
    final bounds = Rect.fromLTRB(
      math.max(padding.left, keyboard.left),
      math.max(padding.top, keyboard.top),
      size.width - math.max(padding.right, keyboard.right),
      size.height - math.max(padding.bottom, keyboard.bottom),
    );
    if (bounds.isEmpty) {
      return MobileLayout._(Rect.zero, null, null, Axis.horizontal);
    }
    // Rotation can deliver Flutter metrics and the matching UIKit snapshot on
    // adjacent frames. Geometry from the previous orientation has another origin.
    duo = duo.forViewport(size, media.displayFeatures);
    List<Rect> panes(Rect area) => [
      for (final pane in duo.panesIn(area))
        if (duo.clearRectsIn(pane) case final clear when clear.isNotEmpty)
          _largest(clear),
    ];
    // UIKit moves its bar to the bottom on the fully open portrait display.
    // Bloat keeps conversation navigation beside that pane across rotation.
    final openPortrait =
        duo.hingeStatus == FoldHingeStatus.fullyOpen &&
        size.height > size.width;
    final edge = openPortrait && duo.barEdge == FoldBarEdge.bottom
        ? FoldBarEdge.right
        : duo.barEdge;
    final axis = edge == FoldBarEdge.bottom ? Axis.horizontal : Axis.vertical;
    final thickness = axis == Axis.horizontal
        ? math.max(52.0, 30 + media.textScaler.scale(11) * 1.5)
        : sideControlExtent + 12;
    var regions = panes(bounds);
    final restingBounds = padding.deflateRect(Offset.zero & size);
    final restingPanes = restingBounds == bounds
        ? regions
        : panes(restingBounds);
    bool split(List<Rect> regions) {
      if (regions.length != 1) {
        return regions.length >= 2 &&
            regions.take(2).every((r) => r.width >= 240 && r.height >= 190);
      }
      // Decide using the space a split workspace would have with its tabs
      // visible. Hiding the tabs for the keyboard must not create a new pane.
      final tabHeight = axis == Axis.horizontal ? thickness : 0.0;
      return regions.single.width >= 760 &&
          regions.single.height >= 190 &&
          restingPanes.length == 1 &&
          restingPanes.single.height - tabHeight >= 400;
    }

    Rect? bar;
    // The outer display can still use its reserved side strip above the IME.
    final compactSideBar =
        detailOpen && axis == Axis.vertical && !split(regions);
    if (navigation && (keyboard.bottom == 0 || compactSideBar)) {
      bar = duo.navigationBarIn(
        keyboard.deflateRect(Offset.zero & size),
        bounds,
        thickness: thickness,
        minimumLength: 88,
        edge: edge,
      );
      // The outer display can reuse a reserved strip. The unfolded inner
      // display is wide enough for a dedicated rail beside the conversation.
      if (detailOpen &&
          !split(regions) &&
          bar != null &&
          (axis == Axis.horizontal ||
              (!openPortrait && bar.overlaps(bounds)))) {
        bar = null;
      }
      if (bar != null) {
        final content = switch (edge) {
          FoldBarEdge.bottom => Rect.fromLTRB(
            bounds.left,
            bounds.top,
            bounds.right,
            bar.top,
          ),
          FoldBarEdge.left => Rect.fromLTRB(
            math.max(bar.right, bounds.left),
            bounds.top,
            bounds.right,
            bounds.bottom,
          ),
          FoldBarEdge.right => Rect.fromLTRB(
            bounds.left,
            bounds.top,
            math.min(bar.left, bounds.right),
            bounds.bottom,
          ),
        };
        regions = panes(content);
      }
    }
    MobileLayout finish(Rect primary, Rect? detail) {
      final pane = detail ?? primary;
      final strip = Rect.fromLTRB(
        pane.left,
        pane.bottom,
        pane.right,
        size.height,
      );
      final canExtend =
          pane.bottom == bounds.bottom &&
          keyboard.bottom == 0 &&
          !strip.isEmpty &&
          bar?.overlaps(strip) != true &&
          duo.clearRectsIn(strip).contains(strip);
      return MobileLayout._(
        primary,
        detail,
        bar,
        axis,
        canExtend ? strip.height : 0,
      );
    }

    if (regions.isEmpty) return MobileLayout._(Rect.zero, null, bar, axis);
    if (!navigation || !split(regions)) {
      return finish(_largest(regions), null);
    }
    if (regions.length >= 2) {
      return finish(regions[0], regions[1]);
    }
    final only = regions.single;
    final divider = only.left + (only.width * .375).clamp(275.0, 375.0);
    return finish(
      Rect.fromLTRB(only.left, only.top, divider, only.bottom),
      Rect.fromLTRB(divider, only.top, only.right, only.bottom),
    );
  }

  static Rect _largest(Iterable<Rect> regions) => regions.reduce(
    (a, b) => a.width * a.height >= b.width * b.height ? a : b,
  );
}

/// The root of a phone or tablet screen owns all four safe edges and the IME.
class MobileViewport extends StatelessWidget {
  const MobileViewport({
    super.key,
    required this.builder,
    this.navigation = false,
    this.detailOpen = false,
  });
  final Widget Function(BuildContext, MobileLayout) builder;
  final bool navigation, detailOpen;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final duo = FoldLayoutScope.of(context);
    final theme = BloatTheme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.windowFill,
        gradient: theme.backgroundGradient,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final layout = MobileLayout.resolve(
            constraints.biggest,
            media,
            duo,
            navigation: navigation,
            detailOpen: detailOpen,
          );
          return MediaQuery(
            data: media.copyWith(
              padding: EdgeInsets.zero,
              viewPadding: EdgeInsets.zero,
              viewInsets: EdgeInsets.zero,
            ),
            child: builder(context, layout),
          );
        },
      ),
    );
  }
}
