import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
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
