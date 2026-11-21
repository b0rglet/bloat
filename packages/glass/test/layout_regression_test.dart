import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

Widget layoutHost(Widget child, {double textScale = 1}) => CupertinoApp(
  home: MediaQuery(
    data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
    child: GlassTheme(
      platform: TargetPlatform.macOS,
      data: const GlassThemeData(),
      child: CupertinoPageScaffold(child: Center(child: child)),
    ),
  ),
);

// Measure painted glyphs: a stretched paragraph can conceal bad alignment.
Rect glyphBounds(WidgetTester tester, String text) {
  final paragraph = tester.renderObject<RenderParagraph>(find.text(text));
  // Selecting a whole line includes whitespace/newline boxes at line ends.
  // Measure words so wrapping cannot masquerade as off-center painted text.
  final boxes = [
    for (final word in RegExp(r'\S+').allMatches(text))
      ...paragraph.getBoxesForSelection(
        TextSelection(baseOffset: word.start, extentOffset: word.end),
      ),
  ];
  return boxes
      .map((box) => box.toRect())
      .reduce((a, b) => a.expandToInclude(b))
      .shift(paragraph.localToGlobal(Offset.zero));
}

void main() {
  for (final style in GlassButtonStyle.values) {
    testWidgets('$style centers painted text in a stretched button', (
      tester,
    ) async {
      await tester.pumpWidget(
        layoutHost(
          SizedBox(
            width: 240,
            height: 64,
            child: GlassButton(
              onPressed: () {},
              style: style,
              child: const Text('Continue'),
            ),
          ),
        ),
      );
      final frame = tester.getRect(find.byType(GlassButton));
      final label = glyphBounds(tester, 'Continue');
      expect(
        label.center.dx,
        closeTo(frame.center.dx, 1),
        reason: 'The visible label must be horizontally centered, not merely its paragraph box.',
      );
      expect(label.center.dy, closeTo(frame.center.dy, 1));
    });
  }

  testWidgets('icon stays centered when its button is stretched', (
    tester,
  ) async {
    await tester.pumpWidget(
      layoutHost(
        SizedBox(
          width: 80,
          height: 64,
          child: GlassIconButton(
            icon: CupertinoIcons.add,
            label: 'Add',
            onPressed: () {},
          ),
        ),
      ),
    );
    final frame = tester.getRect(find.byType(GlassButton));
    expect(tester.getCenter(find.byIcon(CupertinoIcons.add)), frame.center);
  });

  testWidgets('segments fill equal lanes with balanced outer insets', (
    tester,
  ) async {
    await tester.pumpWidget(
      layoutHost(
        SizedBox(
          width: 320,
          child: GlassSegmentedControl<int>(
            segments: const {0: Text('Regular'), 1: Text('Clear')},
            selected: 0,
            onChanged: (_) {},
          ),
        ),
      ),
    );
    final frame = tester.getRect(find.byType(GlassSegmentedControl<int>));
    final buttons = find.byType(GlassButton);
    final first = tester.getRect(buttons.first);
    final last = tester.getRect(buttons.last);
    expect(
      first.width,
      closeTo(last.width, 1),
      reason: 'Label length must not determine the selection lane width.',
    );
    expect(
      first.left - frame.left,
      closeTo(frame.right - last.right, 1),
      reason: 'The control should not leave a large trailing blank area.',
    );
    expect(
      glyphBounds(tester, 'Regular').center.dx,
      closeTo(first.center.dx, 1),
    );
    expect(glyphBounds(tester, 'Clear').center.dx, closeTo(last.center.dx, 1));
  });

  testWidgets('navigation gives each destination equal centered space', (
    tester,
  ) async {
    await tester.pumpWidget(
      layoutHost(
        SizedBox(
          width: 360,
          child: GlassNavigationBar(
            items: const [
              GlassNavigationItem(
                icon: CupertinoIcons.compass,
                label: 'Explore',
              ),
              GlassNavigationItem(
                icon: CupertinoIcons.bookmark,
                label: 'My Saved Items',
              ),
              GlassNavigationItem(
                icon: CupertinoIcons.waveform,
                label: 'Listen',
              ),
            ],
            selectedIndex: 0,
            onSelected: (_) {},
          ),
        ),
      ),
    );
    final buttons = find.byType(GlassButton);
    final rects = [for (var i = 0; i < 3; i++) tester.getRect(buttons.at(i))];
    expect(rects[0].width, closeTo(rects[1].width, 1));
    expect(rects[1].width, closeTo(rects[2].width, 1));
    for (var i = 0; i < 3; i++) {
      final label = ['Explore', 'My Saved Items', 'Listen'][i];
      expect(
        glyphBounds(tester, label).center.dx,
        closeTo(rects[i].center.dx, 1),
      );
    }
  });

  testWidgets('typing and clearing do not change text field height', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      layoutHost(
        SizedBox(
          width: 300,
          child: GlassTextField(
            controller: controller,
            placeholder: 'Search',
            prefix: const Icon(CupertinoIcons.search, size: 18),
          ),
        ),
      ),
    );
    final empty = tester.getRect(find.byType(GlassTextField));
    await tester.enterText(find.byType(CupertinoTextField), 'matrix');
    await tester.pumpAndSettle();
    final populated = tester.getRect(find.byType(GlassTextField));
    expect(
      populated.height,
      closeTo(empty.height, .01),
      reason: 'The clear affordance must not make the field jump.',
    );
    await tester.tap(find.bySemanticsLabel('Clear text'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(GlassTextField)).height, empty.height);
  });

  testWidgets('multiline large text retains symmetric breathing room', (
    tester,
  ) async {
    await tester.pumpWidget(
      layoutHost(
        SizedBox(
          width: 240,
          child: GlassButton(
            onPressed: () {},
            child: const Text('A longer action\nwith two lines'),
          ),
        ),
        textScale: 2,
      ),
    );
    final frame = tester.getRect(find.byType(GlassButton));
    final label = glyphBounds(tester, 'A longer action\nwith two lines');
    expect(label.center.dx, closeTo(frame.center.dx, 1));
    expect(label.top - frame.top, greaterThanOrEqualTo(6));
    expect(frame.bottom - label.bottom, greaterThanOrEqualTo(6));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'desktop controls remain compact while touch targets stay usable',
    (tester) async {
      Widget control(TargetPlatform platform) => CupertinoApp(
        home: GlassTheme(
          platform: platform,
          data: const GlassThemeData(),
          child: CupertinoPageScaffold(
            child: Center(
              child: GlassButton(onPressed: () {}, child: const Text('Action')),
            ),
          ),
        ),
      );
      await tester.pumpWidget(control(TargetPlatform.macOS));
      final desktop = tester.getSize(find.byType(GlassButton));
      expect(desktop.height, greaterThanOrEqualTo(28));
      expect(desktop.height, lessThan(44));
      await tester.pumpWidget(control(TargetPlatform.iOS));
      await tester.pumpAndSettle();
      final touch = tester.getSize(find.byType(GlassButton));
      expect(touch.height, greaterThanOrEqualTo(44));
      expect(touch.height, greaterThan(desktop.height));
    },
  );

  testWidgets('toolbar groups have real gaps and balanced control insets', (
    tester,
  ) async {
    await tester.pumpWidget(
      layoutHost(
        GlassToolbar(
          children: [
            GlassIconButton(
              icon: CupertinoIcons.add,
              label: 'Add',
              onPressed: () {},
            ),
            GlassIconButton(
              icon: CupertinoIcons.share,
              label: 'Share',
              onPressed: () {},
            ),
          ],
        ),
      ),
    );
    final frame = tester.getRect(find.byType(GlassToolbar));
    final first = tester.getRect(find.byType(GlassButton).first);
    final last = tester.getRect(find.byType(GlassButton).last);
    expect(last.left - first.right, greaterThanOrEqualTo(8));
    expect(first.left - frame.left, closeTo(frame.right - last.right, .01));
    expect(first.top - frame.top, closeTo(frame.bottom - first.bottom, .01));
  });

  testWidgets('multiline segments keep equal heights at large text sizes', (
    tester,
  ) async {
    await tester.pumpWidget(
      layoutHost(
        SizedBox(
          width: 300,
          child: GlassSegmentedControl<int>(
            segments: const {0: Text('Regular material'), 1: Text('Clear')},
            selected: 0,
            onChanged: (_) {},
          ),
        ),
        textScale: 2,
      ),
    );
    final first = tester.getRect(find.byType(GlassButton).first);
    final last = tester.getRect(find.byType(GlassButton).last);
    expect(first.height, closeTo(last.height, .01));
    expect(first.top, last.top);
    expect(glyphBounds(tester, 'Clear').center.dy, closeTo(last.center.dy, 1));
    expect(tester.takeException(), isNull);
  });
}
