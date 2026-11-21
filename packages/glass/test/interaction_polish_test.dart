import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

Widget polishHost(
  Widget child, {
  TextDirection direction = TextDirection.ltr,
}) => CupertinoApp(
  home: GlassTheme(
    platform: TargetPlatform.macOS,
    data: const GlassThemeData(),
    child: CupertinoPageScaffold(
      child: Directionality(
        textDirection: direction,
        child: Center(child: SizedBox(width: 360, child: child)),
      ),
    ),
  ),
);

void main() {
  testWidgets('Mac grouped selection uses a solid control surface', (
    tester,
  ) async {
    await tester.pumpWidget(
      polishHost(
        GlassSegmentedControl<int>(
          segments: const {0: Text('Regular'), 1: Text('Clear')},
          selected: 0,
          onChanged: (_) {},
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsNothing);
    await tester.pumpWidget(
      polishHost(
        GlassNavigationBar(
          items: const [
            GlassNavigationItem(icon: CupertinoIcons.compass, label: 'Explore'),
            GlassNavigationItem(icon: CupertinoIcons.bookmark, label: 'Saved'),
          ],
          selectedIndex: 0,
          onSelected: (_) {},
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);
  });

  for (final direction in TextDirection.values) {
    testWidgets('segments support one Tab stop and arrows in $direction', (
      tester,
    ) async {
      var selected = 1;
      final after = FocusNode();
      addTearDown(after.dispose);
      await tester.pumpWidget(
        polishHost(
          StatefulBuilder(
            builder: (context, setState) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GlassSegmentedControl<int>(
                  segments: const {
                    0: Text('First'),
                    1: Text('Middle'),
                    2: Text('Last'),
                  },
                  selected: selected,
                  onChanged: (value) => setState(() => selected = value),
                ),
                GlassButton(
                  focusNode: after,
                  onPressed: () {},
                  child: const Text('Continue'),
                ),
              ],
            ),
          ),
          direction: direction,
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(Focus.of(tester.element(find.text('Middle'))).hasFocus, isTrue);
      await tester.sendKeyEvent(
        direction == TextDirection.ltr
            ? LogicalKeyboardKey.arrowRight
            : LogicalKeyboardKey.arrowLeft,
      );
      await tester.pumpAndSettle();
      expect(selected, 2);
      expect(Focus.of(tester.element(find.text('Last'))).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(selected, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      expect(selected, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(after.hasFocus, isTrue);
    });
  }

  testWidgets('slider horizontal arrows follow the visible RTL track', (
    tester,
  ) async {
    var value = .5;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      polishHost(
        StatefulBuilder(
          builder: (context, setState) => GlassSlider(
            value: value,
            divisions: 10,
            focusNode: focus,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
        direction: TextDirection.rtl,
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(value, closeTo(.6, .0001));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(value, closeTo(.5, .0001));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(value, closeTo(.6, .0001));
  });

  testWidgets('dialog body inherits readable typography from its caller', (
    tester,
  ) async {
    await tester.pumpWidget(
      polishHost(
        DefaultTextStyle(
          style: const TextStyle(fontSize: 19, height: 1.4),
          child: Builder(
            builder: (context) => GlassButton(
              onPressed: () => showGlassDialog<void>(
                context: context,
                builder: (_) => const Text('Dialog content'),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final style = DefaultTextStyle.of(
      tester.element(find.text('Dialog content')),
    ).style;
    expect(style.fontSize, 19);
    expect(style.height, 1.4);
    expect(style.decoration, isNot(TextDecoration.underline));
    expect(style.color, const GlassThemeData().foreground);
  });
}
