import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

Widget _host(
  Widget child, {
  TargetPlatform platform = TargetPlatform.macOS,
  GlassThemeData theme = const GlassThemeData(),
}) => CupertinoApp(
  home: GlassTheme(
    platform: platform,
    data: theme,
    child: CupertinoPageScaffold(child: Center(child: child)),
  ),
);

void main() {
  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      '$platform uses its own switch and segmented-control proportions',
      (tester) async {
        await tester.pumpWidget(
          _host(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GlassSwitch(value: true, onChanged: (_) {}),
                GlassSegmentedControl<int>(
                  segments: const {0: Text('First'), 1: Text('Second')},
                  selected: 0,
                  onChanged: (_) {},
                ),
              ],
            ),
            platform: platform,
          ),
        );
        final switchSize = tester.getSize(find.byType(GlassSwitch));
        final segmentSize = tester.getSize(
          find.byType(GlassSegmentedControl<int>),
        );
        final selected = tester.widget<GlassButton>(
          find.byType(GlassButton).first,
        );
        final paragraph = tester.renderObject<RenderParagraph>(
          find.text('First'),
        );
        if (platform == TargetPlatform.macOS) {
          expect(switchSize, const Size(38, 24));
          expect(segmentSize.height, closeTo(26, .01));
          expect(selected.style, GlassButtonStyle.secondary);
          expect(selected.borderRadius, BorderRadius.circular(5));
          expect(paragraph.text.style!.fontWeight, FontWeight.w400);
          expect(find.byType(BackdropFilter), findsNothing);
        } else {
          expect(switchSize.height, greaterThan(24));
          expect(segmentSize.height, greaterThan(26));
          expect(selected.style, GlassButtonStyle.tinted);
          expect(paragraph.text.style!.fontWeight, FontWeight.w600);
        }
      },
    );

    testWidgets('$platform button feedback preserves platform geometry', (
      tester,
    ) async {
      var presses = 0;
      await tester.pumpWidget(
        _host(
          GlassButton(
            onPressed: () => presses++,
            style: GlassButtonStyle.plain,
            child: const Text('Run action'),
          ),
          platform: platform,
        ),
      );
      final label = find.text('Run action');
      final before = tester.getRect(label);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: before.center);
      await mouse.down(before.center);
      await tester.pumpAndSettle();
      final held = tester.getRect(label);
      if (platform == TargetPlatform.macOS) {
        expect(held, before);
      } else {
        expect(held.width, lessThan(before.width));
      }
      final detector = tester.widget<FocusableActionDetector>(
        find.descendant(
          of: find.byType(GlassButton),
          matching: find.byType(FocusableActionDetector),
        ),
      );
      expect(
        detector.mouseCursor,
        platform == TargetPlatform.macOS
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click,
      );
      await mouse.up();
      await mouse.removePointer();
      await tester.pumpAndSettle();
      expect(presses, 1);
    });

    testWidgets('$platform window activation changes only Mac selection ink', (
      tester,
    ) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      var presses = 0;
      Widget button() => GlassButton(
        focusNode: focus,
        style: GlassButtonStyle.tinted,
        onPressed: () => presses++,
        child: const Text('Selected conversation'),
      );
      Color fill() =>
          (tester
                      .widget<DecoratedBox>(
                        find
                            .descendant(
                              of: find.byType(GlassButton),
                              matching: find.byType(DecoratedBox),
                            )
                            .first,
                      )
                      .decoration
                  as BoxDecoration)
              .color!;
      await tester.pumpWidget(_host(button(), platform: platform));
      final active = fill();
      await tester.pumpWidget(
        _host(
          button(),
          platform: platform,
          theme: const GlassThemeData(windowActive: false),
        ),
      );
      if (platform == TargetPlatform.macOS) {
        expect(fill(), isNot(active));
      } else {
        expect(fill(), active);
      }
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(
        presses,
        1,
        reason: 'Inactive appearance never disables controls.',
      );
    });
  }

  testWidgets(
    'compact Mac switch retains drag input and large-text segments expand',
    (tester) async {
      var value = false;
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) => MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(2)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GlassSwitch(
                    value: value,
                    onChanged: (next) => setState(() => value = next),
                  ),
                  GlassSegmentedControl<int>(
                    segments: const {0: Text('First'), 1: Text('Second')},
                    selected: 0,
                    onChanged: (_) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.drag(find.byType(GlassSwitch), const Offset(56, 0));
      await tester.pumpAndSettle();
      expect(value, isTrue);
      expect(
        tester.getSize(find.byType(GlassSegmentedControl<int>)).height,
        greaterThan(26),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('secondary action stays neutral when accent changes', (
    tester,
  ) async {
    Color? initial;
    for (final accent in const [Color(0xff0066ff), Color(0xffff6600)]) {
      await tester.pumpWidget(
        _host(
          GlassButton(
            style: GlassButtonStyle.secondary,
            onPressed: () {},
            child: const Text('Choose file…'),
          ),
          theme: GlassThemeData(accent: accent),
        ),
      );
      final decoration =
          tester
                  .widget<DecoratedBox>(
                    find
                        .descendant(
                          of: find.byType(GlassButton),
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      initial ??= decoration.color;
      expect(decoration.color, initial);
      expect(decoration.border, isNotNull);
      expect(find.byType(BackdropFilter), findsNothing);
    }
  });

  testWidgets(
    'scaled Mac slider maps taps, drags, keys and accessibility to its value',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final focus = FocusNode();
      addTearDown(focus.dispose);
      var value = 0.0;
      var enabled = true;
      late StateSetter update;
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return SizedBox(
                width: 240,
                child: GlassSlider(
                  value: value,
                  focusNode: focus,
                  divisions: 10,
                  semanticLabel: 'Text size',
                  onChanged: enabled
                      ? (next) => setState(() => value = next)
                      : null,
                ),
              );
            },
          ),
        ),
      );
      final slider = find.byType(GlassSlider);
      expect(tester.getSize(slider), const Size(240, 28));
      final rect = tester.getRect(slider);
      await tester.tapAt(rect.center);
      await tester.pumpAndSettle();
      // Cupertino sliders focus on tap, and change value on drag or keyboard.
      expect(value, 0);
      expect(focus.hasFocus, isTrue);
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
      }
      expect(value, closeTo(.5, .01));
      await tester.dragFrom(rect.center, const Offset(110, 0));
      await tester.pumpAndSettle();
      expect(value, greaterThanOrEqualTo(.9));
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(value, 0);
      final node = tester.getSemantics(find.bySemanticsLabel('Text size'));
      node.owner!.performAction(node.id, SemanticsAction.increase);
      await tester.pumpAndSettle();
      expect(value, closeTo(.1, .01));
      update(() => enabled = false);
      await tester.pumpAndSettle();
      await tester.tapAt(rect.centerRight - const Offset(6, 0));
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      expect(value, closeTo(.1, .01));
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  test(
    'window activation survives theme copies and participates in equality',
    () {
      const themes = [
        GlassThemeData(windowActive: false),
        GlassThemeData.oneDarkVivid(windowActive: false),
        GlassThemeData.green(windowActive: false),
        GlassThemeData.orange(windowActive: false),
      ];
      for (final theme in themes) {
        final copy = theme.copyWith(blur: 12);
        expect(copy.windowActive, isFalse);
        expect(copy, copy.copyWith());
        expect(copy.hashCode, copy.copyWith().hashCode);
        expect(copy, isNot(copy.copyWith(windowActive: true)));
        expect(copy.accent, theme.accent);
        expect(copy.foreground, theme.foreground);
      }
    },
  );
}
