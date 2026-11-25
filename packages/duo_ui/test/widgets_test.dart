import 'package:duo_ui/duo_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const size = Size(800, 600);
const bodyKey = Key('body');
const barKey = Key('bar');

DuoLayout layout(DuoBarEdge edge) =>
    DuoLayout(viewSize: size, supportsReservedRegions: true, barEdge: edge);

void main() {
  testWidgets('centered panels move only as far as an obstruction requires', (
    tester,
  ) async {
    final source = ValueNotifier(DuoLayout.empty);
    addTearDown(source.dispose);
    var taps = 0;
    Future<Rect> show({
      Size panel = const Size(420, 300),
      EdgeInsets padding = EdgeInsets.zero,
      double keyboard = 0,
      List<Rect> cameras = const [],
      List<Rect> divisions = const [],
      Size snapshotSize = size,
    }) async {
      source.value = DuoLayout(
        viewSize: snapshotSize,
        supportsReservedRegions: true,
        occlusions: cameras,
        divisions: divisions,
      );
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(
            size: size,
            viewPadding: padding,
            viewInsets: EdgeInsets.only(bottom: keyboard),
          ),
          child: DuoLayoutScope(
            source: source,
            child: DuoSafeCenter(
              child: Builder(
                builder: (context) {
                  expect(MediaQuery.viewInsetsOf(context), EdgeInsets.zero);
                  expect(MediaQuery.viewPaddingOf(context), EdgeInsets.zero);
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => taps++,
                    child: SizedBox.fromSize(key: bodyKey, size: panel),
                  );
                },
              ),
            ),
          ),
        ),
      );
      return tester.getRect(find.byKey(bodyKey));
    }

    for (final padding in const [
      EdgeInsets.fromLTRB(0, 0, 84, 34),
      EdgeInsets.fromLTRB(84, 34, 0, 0),
    ]) {
      expect((await show(padding: padding)).center, size.center(Offset.zero));
    }
    // The wide panel fits below the corner camera at its preferred center,
    // even though the largest single unobstructed rectangle is to its left.
    expect(
      (await show(
        panel: const Size(720, 300),
        cameras: const [Rect.fromLTWH(710, 0, 90, 110)],
      )).center,
      size.center(Offset.zero),
    );
    const middleCamera = Rect.fromLTWH(360, 280, 80, 40);
    final shifted = await show(
      panel: const Size(200, 100),
      cameras: [middleCamera],
    );
    expect(shifted.center, const Offset(400, 230));
    expect(shifted.overlaps(middleCamera), isFalse);
    await tester.tapAt(shifted.center);
    await tester.pump();
    expect(taps, 1);
    final wide = await show(
      panel: const Size(750, 300),
      padding: const EdgeInsets.only(right: 70),
    );
    expect(wide, const Rect.fromLTWH(0, 150, 730, 300));
    final aboveKeyboard = await show(
      keyboard: 240,
      padding: const EdgeInsets.fromLTRB(0, 54, 70, 34),
    );
    expect(aboveKeyboard, const Rect.fromLTWH(190, 54, 420, 300));
    // A small panel can center exactly in the area above the keyboard.
    expect(
      (await show(panel: const Size(100, 100), keyboard: 240)).center,
      const Offset(400, 180),
    );
    const fold = Rect.fromLTRB(390, 0, 410, 600);
    final folded = await show(divisions: [fold]);
    expect(folded, const Rect.fromLTWH(0, 150, 390, 300));
    const horizontalFold = Rect.fromLTRB(0, 290, 800, 290);
    expect(
      (await show(divisions: [horizontalFold])).center,
      const Offset(400, 445),
    );
    expect(
      (await show(divisions: [fold], snapshotSize: size.flipped)).center,
      size.center(Offset.zero),
    );
    final tall = await show(
      panel: const Size(800, 600),
      cameras: [middleCamera],
    );
    expect(tall.size, const Size(800, 280));
    expect(tall.overlaps(middleCamera), isFalse);
  });

  for (final direction in TextDirection.values) {
    testWidgets(
      'physical bar placement, hit targets and state survive rotation in $direction',
      (tester) async {
        final source = ValueNotifier(DuoLayout.empty);
        addTearDown(source.dispose);
        final axes = <Axis>[];
        await tester.pumpWidget(
          Directionality(
            textDirection: direction,
            child: DuoLayoutScope(
              source: source,
              child: DuoBarLayout(
                body: const _Counter(key: bodyKey),
                barBuilder: (_, axis) {
                  axes.add(axis);
                  return SizedBox(
                    key: barKey,
                    height: axis == Axis.horizontal ? 50 : null,
                    width: axis == Axis.vertical ? 50 : null,
                    child: const _Counter(),
                  );
                },
              ),
            ),
          ),
        );
        for (final (edge, bar, body, axis) in [
          (
            DuoBarEdge.bottom,
            const Rect.fromLTRB(0, 550, 800, 600),
            const Rect.fromLTRB(0, 0, 800, 550),
            Axis.horizontal,
          ),
          (
            DuoBarEdge.right,
            const Rect.fromLTRB(750, 0, 800, 600),
            const Rect.fromLTRB(0, 0, 750, 600),
            Axis.vertical,
          ),
          (
            DuoBarEdge.left,
            const Rect.fromLTRB(0, 0, 50, 600),
            const Rect.fromLTRB(50, 0, 800, 600),
            Axis.vertical,
          ),
          (
            DuoBarEdge.bottom,
            const Rect.fromLTRB(0, 550, 800, 600),
            const Rect.fromLTRB(0, 0, 800, 550),
            Axis.horizontal,
          ),
        ]) {
          source.value = layout(edge);
          await tester.pump();
          expect(axes.last, axis);
          expect(tester.getRect(find.byKey(barKey)), bar);
          expect(tester.getRect(find.byKey(bodyKey)), body);
          await tester.tapAt(body.center);
          await tester.tapAt(bar.center);
          await tester.pump();
        }
        expect(find.text('4'), findsNWidgets(2));
      },
    );
  }

  testWidgets('safe area, keyboard insets and text scaling stay with Flutter', (
    tester,
  ) async {
    const media = MediaQueryData(
      size: size,
      padding: EdgeInsets.fromLTRB(20, 10, 30, 0),
      viewInsets: EdgeInsets.only(bottom: 200),
      textScaler: TextScaler.linear(2),
    );
    await tester.pumpWidget(
      MediaQuery(
        data: media,
        child: SafeArea(
          child: DuoLayoutScope(
            child: DuoBarLayout(
              body: const SizedBox(key: bodyKey),
              barBuilder: (context, _) {
                expect(MediaQuery.viewInsetsOf(context).bottom, 200);
                expect(MediaQuery.textScalerOf(context).scale(12), 24);
                return const SizedBox(key: barKey, height: 50);
              },
            ),
          ),
        ),
      ),
    );
    expect(
      tester.getRect(find.byKey(bodyKey)),
      const Rect.fromLTRB(20, 10, 770, 550),
    );
    expect(
      tester.getRect(find.byKey(barKey)),
      const Rect.fromLTRB(20, 550, 770, 600),
    );
  });

  testWidgets(
    'one iOS subscription is shared, replayed, deduplicated and released',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      late MockStreamHandlerEventSink sink;
      var listens = 0;
      var cancels = 0;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockStreamHandler(
        const EventChannel('duo_ui/layout'),
        MockStreamHandler.inline(
          onListen: (_, events) {
            listens++;
            sink = events;
          },
          onCancel: (_) {
            cancels++;
          },
        ),
      );
      final seen = <DuoLayout>[];
      Widget scope(int id) => DuoLayoutScope(
        key: ValueKey(id),
        child: Builder(
          builder: (context) {
            seen.add(DuoLayoutScope.of(context));
            return const SizedBox();
          },
        ),
      );
      final first = scope(1);
      final second = scope(2);
      const event = {
        'width': 800.0,
        'height': 600,
        'barEdge': 'right',
        'supported': true,
        'occlusions': [
          [780, -20, 40, 60],
        ],
        'divisions': [
          [390, 0, 20, 600],
        ],
      };
      try {
        await tester.pumpWidget(
          Stack(textDirection: TextDirection.ltr, children: [first]),
        );
        expect(listens, 1);
        sink.success(event);
        await tester.pumpAndSettle();
        expect(seen.last.barEdge, DuoBarEdge.right);
        expect(seen.last.occlusions, [const Rect.fromLTWH(780, 0, 20, 40)]);
        expect(seen.last.divisions, [const Rect.fromLTWH(390, 0, 20, 600)]);
        final builds = seen.length;
        sink.success(event);
        await tester.pumpAndSettle();
        expect(seen.length, builds);
        expect(seen.last.hingeStatus, DuoHingeStatus.unknown);
        sink.success({...event, 'hingeStatus': 'closed'});
        await tester.pumpAndSettle();
        expect(seen.last.hingeStatus, DuoHingeStatus.closed);
        await tester.pumpWidget(
          Stack(textDirection: TextDirection.ltr, children: [first, second]),
        );
        expect(listens, 1);
        expect(seen.last.barEdge, DuoBarEdge.right);
        await tester.pumpWidget(
          Stack(textDirection: TextDirection.ltr, children: [second]),
        );
        expect(cancels, 0);
        sink.success({
          ...event,
          'divisions': [],
          'occlusions': [],
          'barEdge': 'bottom',
        });
        await tester.pumpAndSettle();
        expect(seen.last.divisions, isEmpty);
        expect(seen.last.occlusions, isEmpty);
        expect(seen.last.barEdge, DuoBarEdge.bottom);
        sink.error(code: 'view_detached');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isA<PlatformException>());
        expect(seen.last, DuoLayout.empty);
        sink.success(event);
        await tester.pumpAndSettle();
        expect(seen.last.barEdge, DuoBarEdge.right);
        await tester.pumpWidget(const SizedBox());
        expect(cancels, 1);
        await tester.pumpWidget(first);
        expect(listens, 2);
        expect(seen.last, DuoLayout.empty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'a non-iOS scope and an absent scope both allow ordinary phone layout',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final reader = Builder(
          builder: (context) {
            expect(DuoLayoutScope.of(context), DuoLayout.empty);
            return const SizedBox();
          },
        );
        await tester.pumpWidget(reader);
        await tester.pumpWidget(DuoLayoutScope(child: reader));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}

class _Counter extends StatefulWidget {
  const _Counter({super.key});
  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  var taps = 0;
  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: () => setState(() => taps++),
    child: Center(child: Text('$taps')),
  );
}
