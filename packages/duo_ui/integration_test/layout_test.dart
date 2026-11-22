import 'package:duo_ui/duo_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('native plugin reports the hosting view on every subscription', (
    tester,
  ) async {
    for (var mount = 0; mount < 2; mount++) {
      DuoLayout latest = DuoLayout.empty;
      Size logicalSize = Size.zero;
      var tapped = false;
      await tester.pumpWidget(
        DuoLayoutScope(
          child: Builder(
            builder: (context) {
              latest = DuoLayoutScope.of(context);
              final view = View.of(context);
              logicalSize = view.physicalSize / view.devicePixelRatio;
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => tapped = true,
                child: const SizedBox.expand(),
              );
            },
          ),
        ),
      );
      final deadline = tester.binding.clock.fromNowBy(
        const Duration(seconds: 15),
      );
      const expectedFold = String.fromEnvironment('DUO_EXPECT_FOLD');
      bool matchesPosture() {
        if (latest.viewSize.isEmpty) return false;
        final panes = latest.panesIn(Offset.zero & latest.viewSize);
        return switch (expectedFold) {
          '' => true,
          'flat' => latest.divisions.isEmpty,
          'vertical' =>
            panes.length == 2 && panes.first.right <= panes.last.left,
          'horizontal' =>
            panes.length == 2 && panes.first.bottom <= panes.last.top,
          _ => throw ArgumentError.value(expectedFold, 'DUO_EXPECT_FOLD'),
        };
      }

      while (!matchesPosture() &&
          tester.binding.clock.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(
        latest.viewSize.isEmpty,
        isFalse,
        reason: 'No view geometry from UIKit',
      );
      expect(latest.viewSize.width, closeTo(logicalSize.width, 1));
      expect(latest.viewSize.height, closeTo(logicalSize.height, 1));
      expect(
        matchesPosture(),
        isTrue,
        reason: 'Expected $expectedFold, got ${latest.divisions}',
      );
      const expected = String.fromEnvironment('DUO_EXPECT_REGIONS');
      if (expected.isNotEmpty) {
        expect(latest.supportsReservedRegions, expected == 'true');
      }
      if (!latest.supportsReservedRegions) {
        expect(latest.divisions, isEmpty);
        expect(latest.occlusions, isEmpty);
        expect(latest.barEdge, DuoBarEdge.bottom);
      }
      await tester.tapAt(logicalSize.center(Offset.zero));
      await tester.pump();
      expect(tapped, isTrue);
      await tester.pumpWidget(const SizedBox());
    }
  });

  if (const bool.fromEnvironment('DUO_TEST_ROTATION')) {
    testWidgets(
      'rotating the phone updates UIKit geometry without remounting',
      (tester) async {
        var latest = DuoLayout.empty;
        await tester.pumpWidget(
          DuoLayoutScope(
            child: Builder(
              builder: (context) {
                latest = DuoLayoutScope.of(context);
                return const SizedBox.expand();
              },
            ),
          ),
        );
        addTearDown(
          () => SystemChrome.setPreferredOrientations(DeviceOrientation.values),
        );
        for (final orientation in [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.portraitUp,
        ]) {
          final portrait = orientation == DeviceOrientation.portraitUp;
          await SystemChrome.setPreferredOrientations([orientation]);
          final deadline = tester.binding.clock.fromNowBy(
            const Duration(seconds: 12),
          );
          bool matches() =>
              !latest.viewSize.isEmpty &&
              ((latest.viewSize.height > latest.viewSize.width) == portrait);
          while (!matches() && tester.binding.clock.now().isBefore(deadline)) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(
            matches(),
            isTrue,
            reason: '$orientation, reported ${latest.viewSize}',
          );
        }
      },
    );
  }
}
