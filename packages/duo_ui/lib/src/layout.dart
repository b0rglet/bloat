import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Axis;

/// Physical placement for an app-owned bar. UIKit resolves the reading direction.
enum DuoBarEdge { bottom, left, right }

enum DuoHingeStatus { unknown, closed, partiallyOpen, fullyOpen }

/// Geometry in logical pixels from the top left of the hosting Flutter view.
/// Rectangles include UIKit's reserved margins. Edge safe areas and the keyboard
/// are independently available through MediaQuery.
@immutable
class DuoLayout {
  factory DuoLayout({
    required Size viewSize,
    required bool supportsReservedRegions,
    DuoBarEdge barEdge = DuoBarEdge.bottom,
    DuoHingeStatus hingeStatus = DuoHingeStatus.unknown,
    Iterable<Rect> occlusions = const [],
    Iterable<Rect> divisions = const [],
  }) {
    if (!viewSize.isFinite || viewSize.width < 0 || viewSize.height < 0) {
      throw ArgumentError.value(viewSize, 'viewSize');
    }
    final view = Offset.zero & viewSize;
    return DuoLayout._(
      viewSize,
      supportsReservedRegions,
      barEdge,
      hingeStatus,
      _clip(occlusions, view, allowLine: false),
      _clip(divisions, view, allowLine: true),
    );
  }

  const DuoLayout._(
    this.viewSize,
    this.supportsReservedRegions,
    this.barEdge,
    this.hingeStatus,
    this.occlusions,
    this.divisions,
  );

  static const empty = DuoLayout._(
    Size.zero,
    false,
    DuoBarEdge.bottom,
    DuoHingeStatus.unknown,
    [],
    [],
  );

  final Size viewSize;
  final bool supportsReservedRegions;
  final DuoBarEdge barEdge;
  final DuoHingeStatus hingeStatus;
  final List<Rect> occlusions;
  final List<Rect> divisions;

  /// Flutter and UIKit can deliver new window dimensions on adjacent frames.
  bool matchesView(Size size) =>
      (viewSize.width - size.width).abs() <= 1 &&
      (viewSize.height - size.height).abs() <= 1;

  /// Include obstructions reported directly by Flutter alongside UIKit's.
  DuoLayout forViewport(Size size, List<DisplayFeature> features) {
    final snapshot = matchesView(size) ? this : empty;
    if (features.isEmpty) return snapshot;
    final cuts = <Rect>[], folds = <Rect>[];
    for (final feature in features) {
      final bounds = feature.bounds;
      if (bounds.isEmpty &&
          feature.state != DisplayFeatureState.postureHalfOpened) {
        continue;
      }
      switch (feature.type) {
        case DisplayFeatureType.cutout || DisplayFeatureType.unknown:
          if (!snapshot.occlusions.contains(bounds)) cuts.add(bounds);
        case DisplayFeatureType.fold || DisplayFeatureType.hinge:
          if (!snapshot.divisions.contains(bounds)) folds.add(bounds);
      }
    }
    if (cuts.isEmpty && folds.isEmpty) return snapshot;
    return DuoLayout(
      viewSize: size,
      supportsReservedRegions: snapshot.supportsReservedRegions,
      barEdge: snapshot.barEdge,
      hingeStatus: snapshot.hingeStatus,
      occlusions: [...snapshot.occlusions, ...cuts],
      divisions: [...snapshot.divisions, ...folds],
    );
  }

  static List<Rect> _clip(
    Iterable<Rect> input,
    Rect view, {
    required bool allowLine,
  }) {
    if (view.isEmpty) return const [];
    final result = <Rect>{};
    for (final rect in input) {
      if (!rect.isFinite || rect.width < 0 || rect.height < 0) continue;
      final clipped = rect.intersect(view);
      if (!clipped.isEmpty ||
          (allowLine &&
              rect.isEmpty &&
              clipped.width >= 0 &&
              clipped.height >= 0 &&
              (clipped.width > 0 || clipped.height > 0))) {
        result.add(clipped);
      }
    }
    final sorted = result.toList()
      ..sort((a, b) {
        final byTop = a.top.compareTo(b.top);
        if (byTop != 0) return byTop;
        final byLeft = a.left.compareTo(b.left);
        if (byLeft != 0) return byLeft;
        final byBottom = a.bottom.compareTo(b.bottom);
        return byBottom != 0 ? byBottom : a.right.compareTo(b.right);
      });
    return List.unmodifiable(sorted);
  }

  /// Splits [content] around divisions that span it. Pass its bounds in view
  /// coordinates, including any offset introduced by SafeArea or a native bar.
  /// Results are ordered top to bottom, then left to right. Camera occlusions
  /// remain available separately for positioning individual controls.
  List<Rect> panesIn(Rect content) {
    if (!content.isFinite || content.isEmpty) return const [];
    final columns = _gaps(content.left, content.right, [
      for (final r in divisions)
        if (r.top <= content.top && r.bottom >= content.bottom)
          (r.left, r.right),
    ]);
    final rows = _gaps(content.top, content.bottom, [
      for (final r in divisions)
        if (r.left <= content.left && r.right >= content.right)
          (r.top, r.bottom),
    ]);
    return [
      for (final (top, bottom) in rows)
        for (final (left, right) in columns)
          Rect.fromLTRB(left, top, right, bottom),
    ];
  }

  /// Maximal unobstructed rectangles inside a pane in view coordinates.
  /// They can overlap. A panel below a corner camera can use the full width,
  /// while a tall panel can use the space beside the camera.
  List<Rect> clearRectsIn(Rect pane) {
    if (!pane.isFinite || pane.isEmpty) return const [];
    var regions = [pane];
    for (final obstacle in occlusions.followedBy(divisions)) {
      final next = <Rect>{};
      for (final r in regions) {
        if (obstacle.left >= r.right ||
            obstacle.right <= r.left ||
            obstacle.top >= r.bottom ||
            obstacle.bottom <= r.top) {
          next.add(r);
        } else {
          next.addAll(
            [
              Rect.fromLTRB(r.left, r.top, obstacle.left, r.bottom),
              Rect.fromLTRB(obstacle.right, r.top, r.right, r.bottom),
              Rect.fromLTRB(r.left, r.top, r.right, obstacle.top),
              Rect.fromLTRB(r.left, obstacle.bottom, r.right, r.bottom),
            ].where((part) => !part.isEmpty),
          );
        }
      }
      regions = [
        for (final r in next)
          if (!next.any((other) => other != r && other.intersect(r) == r)) r,
      ];
    }
    return regions;
  }

  /// Uninterrupted runs along a toolbar or other fixed-thickness [strip].
  /// Use these to place controls around both cameras and folds. [strip]
  /// and the returned bounds use the same view coordinates as [panesIn].
  List<Rect> clearRunsIn(Rect strip, Axis axis) {
    if (!strip.isFinite || strip.isEmpty) return const [];
    final horizontal = axis == Axis.horizontal;
    final bands = <(double, double)>[];
    for (final r in occlusions.followedBy(divisions)) {
      if (r.right > strip.left &&
          r.left < strip.right &&
          r.bottom > strip.top &&
          r.top < strip.bottom) {
        bands.add(horizontal ? (r.left, r.right) : (r.top, r.bottom));
      }
    }
    return horizontal
        ? [
            for (final (l, r) in _gaps(strip.left, strip.right, bands))
              Rect.fromLTRB(l, strip.top, r, strip.bottom),
          ]
        : [
            for (final (t, b) in _gaps(strip.top, strip.bottom, bands))
              Rect.fromLTRB(strip.left, t, strip.right, b),
          ];
  }

  /// Places a navigation bar in the longest clear run that fits its controls.
  /// On a vertical-bar edge, a corner occlusion can account for the entire
  /// horizontal safe inset. The strip below it is available for navigation.
  /// [viewport] excludes the keyboard, and [safeArea] also excludes edge insets.
  /// Supply [edge] to place an app-owned bar on a specific physical edge.
  Rect? navigationBarIn(
    Rect viewport,
    Rect safeArea, {
    required double thickness,
    required double minimumLength,
    DuoBarEdge? edge,
  }) {
    final safe = safeArea.intersect(viewport);
    if (safe.isEmpty || thickness <= 0) return null;
    final placement = edge ?? barEdge;
    final axis = placement == DuoBarEdge.bottom
        ? Axis.horizontal
        : Axis.vertical;
    Rect? longest(Rect strip) {
      final runs = clearRunsIn(strip, axis);
      double length(Rect r) => axis == Axis.horizontal ? r.width : r.height;
      Rect? best;
      for (final run in runs) {
        if (length(run) >= minimumLength &&
            (best == null || length(run) > length(best))) {
          best = run;
        }
      }
      return best;
    }

    if (placement == DuoBarEdge.bottom) {
      return longest(
        Rect.fromLTRB(
          safe.left,
          math.max(safe.top, safe.bottom - thickness),
          safe.right,
          safe.bottom,
        ),
      );
    }

    final left = placement == DuoBarEdge.left;
    Rect strip(Rect area, double width) => Rect.fromLTRB(
      left ? area.left : math.max(area.left, area.right - width),
      safe.top,
      left ? math.min(area.right, area.left + width) : area.right,
      safe.bottom,
    );
    final inset = left
        ? safe.left - viewport.left
        : viewport.right - safe.right;
    if (inset > 0 &&
        occlusions.any(
          (r) => left
              ? r.left <= viewport.left && r.right >= safe.left
              : r.right >= viewport.right && r.left <= safe.right,
        )) {
      final outer = longest(strip(viewport, math.max(thickness, inset)));
      if (outer != null) return outer;
    }
    return longest(strip(safe, thickness));
  }

  static List<(double, double)> _gaps(
    double start,
    double end,
    List<(double, double)> bands,
  ) {
    bands.sort((a, b) => a.$1.compareTo(b.$1));
    final gaps = <(double, double)>[];
    var cursor = start;
    for (final (low, high) in bands) {
      if (low >= end) break;
      if (low > cursor) gaps.add((cursor, low));
      cursor = math.max(cursor, high);
    }
    if (cursor < end) gaps.add((cursor, end));
    return gaps;
  }

  @override
  bool operator ==(Object other) =>
      other is DuoLayout &&
      viewSize == other.viewSize &&
      barEdge == other.barEdge &&
      hingeStatus == other.hingeStatus &&
      supportsReservedRegions == other.supportsReservedRegions &&
      listEquals(occlusions, other.occlusions) &&
      listEquals(divisions, other.divisions);

  @override
  int get hashCode => Object.hash(
    viewSize,
    barEdge,
    hingeStatus,
    supportsReservedRegions,
    Object.hashAll(occlusions),
    Object.hashAll(divisions),
  );
}
