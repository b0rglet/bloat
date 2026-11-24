import 'dart:math' as math;
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:duo_ui/duo_ui.dart';
import 'package:flutter/widgets.dart';

import 'theme.dart';

/// Flutter's popup routes select a sub-screen from the root MediaQuery.
/// Supply UIKit's regions to those routes as well as to the chat layout.
class MobileDisplayFeatures extends StatelessWidget {
  const MobileDisplayFeatures({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final duo = DuoLayoutScope.of(context);
    final bounds = {
      for (final feature in media.displayFeatures) feature.bounds,
    };
    final extra = [
      for (final (rect, type) in [
        for (final r in duo.divisions) (r, DisplayFeatureType.hinge),
        for (final r in duo.occlusions) (r, DisplayFeatureType.cutout),
      ])
        if (_matchesView(duo, media.size) && bounds.add(rect))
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
      child: child,
    );
  }
}

bool _matchesView(DuoLayout duo, Size size) =>
    (duo.viewSize.width - size.width).abs() <= 1 &&
    (duo.viewSize.height - size.height).abs() <= 1;

/// All rectangles are in the root Flutter view's logical coordinates. Apply
/// edge and keyboard insets once, before asking UIKit's geometry for panes.
class MobileLayout {
  MobileLayout._(this.primary, this.detail, this.bar, this.barAxis);
  final Rect primary;
  final Rect? detail, bar;
  final Axis barAxis;

  factory MobileLayout.resolve(
    Size size,
    MediaQueryData media,
    DuoLayout duo, {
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
    if (!_matchesView(duo, size)) {
      duo = DuoLayout.empty;
    }
    List<Rect> panes(Rect area) => [
      for (final pane in duo.panesIn(area))
        _clear(pane, duo.occlusions.followedBy(duo.divisions)),
    ]..removeWhere((r) => r.isEmpty);
    bool split(List<Rect> regions) => regions.length == 1
        ? regions.first.width >= 760 && regions.first.height >= 400
        : regions.length >= 2 &&
              regions.take(2).every((r) => r.width >= 240 && r.height >= 190);

    var content = bounds;
    var regions = panes(content);
    final axis = duo.barEdge == DuoBarEdge.bottom
        ? Axis.horizontal
        : Axis.vertical;
    Rect? bar;
    if (navigation && (!detailOpen || split(regions)) && keyboard.bottom == 0) {
      final labelHeight = media.textScaler.scale(11);
      final thickness = axis == Axis.horizontal
          ? math.max(52.0, 30 + labelHeight * 1.5)
          : math.max(62.0, 10 + labelHeight * 4);
      final strip = switch (duo.barEdge) {
        DuoBarEdge.bottom => Rect.fromLTRB(
          bounds.left,
          bounds.bottom - thickness,
          bounds.right,
          bounds.bottom,
        ),
        DuoBarEdge.left => Rect.fromLTRB(
          bounds.left,
          bounds.top,
          bounds.left + thickness,
          bounds.bottom,
        ),
        DuoBarEdge.right => Rect.fromLTRB(
          bounds.right - thickness,
          bounds.top,
          bounds.right,
          bounds.bottom,
        ),
      };
      final runs = duo.clearRunsIn(strip.intersect(bounds), axis);
      if (runs.isNotEmpty) {
        bar = _largest(runs);
        content = switch (duo.barEdge) {
          DuoBarEdge.bottom => Rect.fromLTRB(
            bounds.left,
            bounds.top,
            bounds.right,
            bar.top,
          ),
          DuoBarEdge.left => Rect.fromLTRB(
            bar.right,
            bounds.top,
            bounds.right,
            bounds.bottom,
          ),
          DuoBarEdge.right => Rect.fromLTRB(
            bounds.left,
            bounds.top,
            bar.left,
            bounds.bottom,
          ),
        };
        regions = panes(content);
      }
    }
    if (regions.isEmpty) return MobileLayout._(Rect.zero, null, bar, axis);
    if (!navigation || !split(regions)) {
      return MobileLayout._(_largest(regions), null, bar, axis);
    }
    if (regions.length >= 2) {
      return MobileLayout._(regions[0], regions[1], bar, axis);
    }
    final only = regions.single;
    final divider = only.left + (only.width * .34).clamp(275.0, 375.0);
    return MobileLayout._(
      Rect.fromLTRB(only.left, only.top, divider, only.bottom),
      Rect.fromLTRB(divider, only.top, only.right, only.bottom),
      bar,
      axis,
    );
  }

  static Rect _largest(Iterable<Rect> regions) => regions.reduce(
    (a, b) => a.width * a.height >= b.width * b.height ? a : b,
  );

  static Rect _clear(Rect pane, Iterable<Rect> reserved) {
    for (final region in reserved) {
      final hit = pane.intersect(region);
      if (hit.isEmpty) continue;
      pane = _largest([
        Rect.fromLTRB(pane.left, pane.top, hit.left, pane.bottom),
        Rect.fromLTRB(hit.right, pane.top, pane.right, pane.bottom),
        Rect.fromLTRB(pane.left, pane.top, pane.right, hit.top),
        Rect.fromLTRB(pane.left, hit.bottom, pane.right, pane.bottom),
      ]);
    }
    return pane;
  }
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
    final duo = DuoLayoutScope.of(context);
    return ColoredBox(
      color: BloatTheme.of(context).colors.background,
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
