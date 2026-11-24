import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Axis;

/// Physical placement for an app-owned bar. UIKit resolves the reading direction.
enum DuoBarEdge { bottom, left, right }

/// Geometry in logical pixels from the top left of the hosting Flutter view.
/// Rectangles include UIKit's reserved margins. Edge safe areas and the keyboard
/// are independently available through MediaQuery.
@immutable
class DuoLayout {
  factory DuoLayout({
    required Size viewSize,
    required bool supportsReservedRegions,
    DuoBarEdge barEdge = DuoBarEdge.bottom,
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
      _clip(occlusions, view, allowLine: false),
      _clip(divisions, view, allowLine: true),
    );
  }

  const DuoLayout._(
    this.viewSize,
    this.supportsReservedRegions,
    this.barEdge,
    this.occlusions,
    this.divisions,
  );

  static const empty = DuoLayout._(Size.zero, false, DuoBarEdge.bottom, [], []);

  final Size viewSize;
  final bool supportsReservedRegions;
  final DuoBarEdge barEdge;
  final List<Rect> occlusions;
  final List<Rect> divisions;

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
      supportsReservedRegions == other.supportsReservedRegions &&
      listEquals(occlusions, other.occlusions) &&
      listEquals(divisions, other.divisions);

  @override
  int get hashCode => Object.hash(
    viewSize,
    barEdge,
    supportsReservedRegions,
    Object.hashAll(occlusions),
    Object.hashAll(divisions),
  );
}
