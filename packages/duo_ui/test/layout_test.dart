import 'dart:math';
import 'dart:ui';

import 'package:duo_ui/duo_ui.dart';
import 'package:flutter/widgets.dart' show Axis;
import 'package:flutter_test/flutter_test.dart';

const view = Size(900, 600);
const room = Rect.fromLTRB(0, 0, 900, 600);
DuoLayout layout({
  List<Rect> divisions = const [],
  List<Rect> occlusions = const [],
}) => DuoLayout(
  viewSize: view,
  supportsReservedRegions: true,
  divisions: divisions,
  occlusions: occlusions,
);

void main() {
  test('an app can place a side rail while UIKit prefers the bottom', () {
    final snapshot = layout(occlusions: [const Rect.fromLTWH(820, 0, 80, 100)]);
    Rect? bar([DuoBarEdge? edge]) => snapshot.navigationBarIn(
      room,
      room,
      thickness: 62,
      minimumLength: 88,
      edge: edge,
    );
    expect(bar(DuoBarEdge.right), const Rect.fromLTRB(838, 100, 900, 600));
    expect(bar(), const Rect.fromLTRB(0, 538, 900, 600));
  });

  test('a side bar fits under the system controls on either edge', () {
    const size = Size(951, 669);
    final viewport = Offset.zero & size;
    for (final left in [false, true]) {
      final safe = Rect.fromLTRB(left ? 84 : 0, 0, left ? 951 : 867, 635);
      final side = left ? 0.0 : 867.0;
      Rect? bar(List<Rect> occlusions) => DuoLayout(
        viewSize: size,
        supportsReservedRegions: true,
        barEdge: left ? DuoBarEdge.left : DuoBarEdge.right,
        occlusions: occlusions,
      ).navigationBarIn(viewport, safe, thickness: 62, minimumLength: 88);
      expect(
        bar([Rect.fromLTWH(side, 0, 84, 124)]),
        Rect.fromLTWH(side, 124, 84, 511),
      );
      // An unexplained inset or a full-height obstruction stays reserved.
      final inner = Rect.fromLTWH(left ? 84 : 805, 0, 62, 635);
      expect(bar([]), inner);
      expect(bar([Rect.fromLTWH(side, 0, 84, 580)]), inner);
    }
  });
  test(
    'Flutter fold and camera bounds are merged with the current native view',
    () {
      const camera = Rect.fromLTWH(830, 0, 70, 90);
      const hinge = Rect.fromLTWH(450, 0, 0, 600);
      const cutout = DisplayFeature(
        bounds: camera,
        type: DisplayFeatureType.cutout,
        state: DisplayFeatureState.unknown,
      );
      const folded = DisplayFeature(
        bounds: hinge,
        type: DisplayFeatureType.fold,
        state: DisplayFeatureState.postureHalfOpened,
      );
      const flat = DisplayFeature(
        bounds: hinge,
        type: DisplayFeatureType.fold,
        state: DisplayFeatureState.postureFlat,
      );
      final native = layout(occlusions: [camera]);
      expect(
        identical(native.forViewport(view, [cutout, flat]), native),
        isTrue,
      );
      final merged = native.forViewport(view, [cutout, folded]);
      expect(merged.divisions, [hinge]);
      expect(merged.occlusions, [camera]);
      final rotated = merged.forViewport(view.flipped, [folded]);
      expect(rotated.viewSize, view.flipped);
      expect(rotated.occlusions, isEmpty);
      expect(rotated.divisions, [hinge]);
    },
  );

  test('a flat view has one pane even with an active inner camera', () {
    final snapshot = layout(
      occlusions: [const Rect.fromLTRB(860, -10, 950, 120)],
    );
    expect(snapshot.panesIn(room), [room]);
    expect(snapshot.occlusions, [const Rect.fromLTRB(860, 0, 900, 120)]);
  });

  test('clear rectangles preserve alternative placements around a camera and a partial fold', () {
    const pane = Rect.fromLTRB(100, 50, 800, 550);
    final snapshot = layout(
      occlusions: const [Rect.fromLTRB(700, 0, 850, 100)],
      divisions: const [Rect.fromLTRB(400, 50, 400, 300)],
    );
    expect(
      snapshot.clearRectsIn(pane),
      unorderedEquals(const [
        Rect.fromLTRB(100, 50, 400, 550),
        Rect.fromLTRB(400, 50, 700, 550),
        Rect.fromLTRB(400, 100, 800, 550),
        Rect.fromLTRB(100, 300, 800, 550),
      ]),
    );
    expect(snapshot.clearRectsIn(Rect.zero), isEmpty);
    expect(layout(occlusions: [room]).clearRectsIn(pane), isEmpty);
  });

  test('book posture splits an inset content area in view coordinates', () {
    final snapshot = layout(
      divisions: [const Rect.fromLTRB(430, -10, 470, 650)],
    );
    expect(snapshot.divisions.single, const Rect.fromLTRB(430, 0, 470, 600));
    expect(snapshot.panesIn(const Rect.fromLTRB(60, 20, 840, 550)), [
      const Rect.fromLTRB(60, 20, 430, 550),
      const Rect.fromLTRB(470, 20, 840, 550),
    ]);
  });

  test('tabletop fold can be a band or a zero-width separation', () {
    for (final thickness in [0.0, 36.0]) {
      final end = 300 + thickness;
      final snapshot = layout(divisions: [Rect.fromLTRB(0, 300, 900, end)]);
      expect(snapshot.panesIn(room), [
        const Rect.fromLTRB(0, 0, 900, 300),
        Rect.fromLTRB(0, end, 900, 600),
      ]);
    }
  });

  test('partial division only splits content whose extent it spans', () {
    final snapshot = layout(
      divisions: [const Rect.fromLTRB(400, 200, 440, 500)],
    );
    expect(snapshot.panesIn(room), [room]);
    expect(snapshot.panesIn(const Rect.fromLTRB(200, 250, 700, 400)), [
      const Rect.fromLTRB(200, 250, 400, 400),
      const Rect.fromLTRB(440, 250, 700, 400),
    ]);
  });

  test('overlapping and crossing divisions leave only nonempty panes in reading order', () {
    final snapshot = layout(
      divisions: const [
        Rect.fromLTRB(420, 0, 480, 600),
        Rect.fromLTRB(0, 200, 900, 240),
        Rect.fromLTRB(400, 0, 450, 600),
        Rect.fromLTRB(480, 0, 480, 600),
      ],
    );
    expect(snapshot.panesIn(room), const [
      Rect.fromLTRB(0, 0, 400, 200),
      Rect.fromLTRB(480, 0, 900, 200),
      Rect.fromLTRB(0, 240, 400, 600),
      Rect.fromLTRB(480, 240, 900, 600),
    ]);
    expect(snapshot.panesIn(const Rect.fromLTRB(425, 0, 450, 100)), isEmpty);
    expect(snapshot.panesIn(const Rect.fromLTRB(450, 0, 500, 100)), [
      const Rect.fromLTRB(480, 0, 500, 100),
    ]);
  });

  test('disjoint, empty and invalid regions never become phantom folds', () {
    final snapshot = layout(
      divisions: const [
        Rect.fromLTRB(900, 0, 910, 600),
        Rect.fromLTRB(-20, 0, -1, 600),
        Rect.fromLTRB(50, 50, 50, 50),
        Rect.fromLTRB(100, 0, 90, 600),
        Rect.fromLTRB(double.nan, 0, 90, 600),
      ],
      occlusions: const [Rect.fromLTRB(500, 0, 500, 300)],
    );
    expect(snapshot.divisions, isEmpty);
    expect(snapshot.occlusions, isEmpty);
    expect(snapshot.panesIn(room), [room]);
    expect(snapshot.panesIn(Rect.zero), isEmpty);
    expect(
      snapshot.panesIn(Rect.largest.translate(double.infinity, 0)),
      isEmpty,
    );
    for (final size in [
      const Size(-1, 12),
      const Size(double.nan, 32),
      Size.infinite,
    ]) {
      expect(
        () => DuoLayout(viewSize: size, supportsReservedRegions: true),
        throwsArgumentError,
      );
    }
    final collapsed = DuoLayout(
      viewSize: const Size(0, 600),
      supportsReservedRegions: true,
      divisions: const [Rect.fromLTRB(0, 0, 0, 600)],
    );
    expect(collapsed.divisions, isEmpty);
  });

  test(
    'snapshots have stable value equality and own immutable region lists',
    () {
      const a = Rect.fromLTRB(2, 0, 10, 600);
      const b = Rect.fromLTRB(30, 0, 40, 600);
      final input = [b, a, a];
      final first = layout(divisions: input);
      input.clear();
      final second = layout(divisions: [a, b]);
      expect(first, second);
      expect(first.hashCode, second.hashCode);
      expect(first.divisions, [a, b]);
      expect(first.divisions.clear, throwsUnsupportedError);
      expect(first, isNot(layout(occlusions: [a, b])));
    },
  );

  test(
    'edge controls avoid the camera and fold only where they cross the strip',
    () {
      final snapshot = layout(
        divisions: const [Rect.fromLTRB(460, 0, 460, 600)],
        occlusions: const [
          Rect.fromLTRB(850, -30, 930, 100),
          Rect.fromLTRB(100, 50, 200, 90),
        ],
      );
      expect(
        snapshot.clearRunsIn(
          const Rect.fromLTRB(0, 0, 900, 50),
          Axis.horizontal,
        ),
        const [Rect.fromLTRB(0, 0, 460, 50), Rect.fromLTRB(460, 0, 850, 50)],
      );
      expect(
        snapshot.clearRunsIn(
          const Rect.fromLTRB(850, 0, 900, 600),
          Axis.vertical,
        ),
        const [Rect.fromLTRB(850, 100, 900, 600)],
      );
      expect(
        snapshot.clearRunsIn(
          const Rect.fromLTRB(855, 20, 860, 30),
          Axis.horizontal,
        ),
        isEmpty,
      );
      expect(snapshot.clearRunsIn(Rect.zero, Axis.vertical), isEmpty);
    },
  );

  test(
    'seeded band combinations partition every unobstructed cell exactly once',
    () {
      final random = Random(27);
      const size = Size(23, 17);
      for (var sample = 0; sample < 200; sample++) {
        final bands = List.generate(random.nextInt(7), (_) {
          final vertical = random.nextBool();
          final start = random.nextInt(vertical ? 23 : 17) - 3.0;
          final end = start + random.nextInt(10);
          return vertical
              ? Rect.fromLTRB(start, 0, end, 17)
              : Rect.fromLTRB(0, start, 23, end);
        });
        final snapshot = DuoLayout(
          viewSize: size,
          supportsReservedRegions: true,
          divisions: bands,
        );
        final panes = snapshot.panesIn(Offset.zero & size);
        for (var y = 0; y < 17; y++) {
          for (var x = 0; x < 23; x++) {
            final point = Offset(x + .5, y + .5);
            final hits = panes.where((p) => p.contains(point)).length;
            expect(
              hits,
              bands.any((b) => b.contains(point)) ? 0 : 1,
              reason: 'sample $sample at $point, bands $bands',
            );
          }
        }
      }
    },
  );
}
