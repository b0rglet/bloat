import 'dart:ui' show PointerDeviceKind;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

double contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return ((x > y ? x : y) + .05) / ((x > y ? y : x) + .05);
}

Widget themed(
  Widget child,
  GlassThemeData theme, {
  bool highContrast = false,
}) => CupertinoApp(
  home: MediaQuery(
    data: MediaQueryData(highContrast: highContrast),
    child: GlassTheme(
      platform: TargetPlatform.macOS,
      data: theme,
      child: CupertinoPageScaffold(
        backgroundColor: theme.palette.background,
        child: Center(child: child),
      ),
    ),
  ),
);

// Read the actual opaque/composited ancestor fills, rather than reconstructing
// a button's theme formula. The fixture supplies the fallback scaffold color.
Color paintedBackground(Element element, Color fallback) {
  var composite = const Color(0x00000000);
  element.visitAncestorElements((ancestor) {
    final widget = ancestor.widget;
    if (widget is DecoratedBox && widget.decoration is BoxDecoration) {
      final decoration = widget.decoration as BoxDecoration;
      expect(
        decoration.gradient,
        isNull,
        reason: 'Increase Contrast should use opaque material fills.',
      );
      if (decoration.color case final color?) {
        composite = Color.alphaBlend(composite, color);
      }
    }
    return composite.a < 1;
  });
  return Color.alphaBlend(composite, fallback);
}

void main() {
  for (final entry in const {
    'light': GlassThemeData(),
    'dark': GlassThemeData(brightness: Brightness.dark),
    'One Dark Vivid': GlassThemeData.oneDarkVivid(),
    'Green': GlassThemeData.green(),
    'Orange': GlassThemeData.orange(),
  }.entries) {
    test(
      '${entry.key} palette keeps text, disabled labels and focus legible',
      () {
        final theme = entry.value, palette = theme.palette;
        for (final background in [
          palette.background,
          palette.surface,
          palette.material,
        ]) {
          expect(
            contrast(palette.foreground, background),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            contrast(palette.secondaryForeground, background),
            greaterThanOrEqualTo(4.5),
          );
          // Disabled controls are WCAG-exempt; Glass keeps a 3:1 readability goal.
          expect(
            contrast(palette.disabledForeground, background),
            greaterThanOrEqualTo(3),
          );
          expect(
            contrast(palette.focusRing, background),
            greaterThanOrEqualTo(3),
          );
        }
        expect(
          contrast(theme.accentForeground, theme.accent),
          greaterThanOrEqualTo(4.5),
        );
      },
    );

    testWidgets(
      '${entry.key} disabled labels use their readable palette role',
      (tester) async {
        await tester.pumpWidget(
          themed(
            const GlassButton(onPressed: null, child: Text('Unavailable')),
            entry.value,
          ),
        );
        final context = tester.element(find.text('Unavailable'));
        expect(
          DefaultTextStyle.of(context).style.color,
          entry.value.disabledForeground,
        );
        expect(
          find.ancestor(
            of: find.text('Unavailable'),
            matching: find.byType(Opacity),
          ),
          findsNothing,
          reason: 'Dimming the whole material also destroys its contrast with content below.',
        );
      },
    );
  }

  for (final entry in const {
    'Green': GlassThemeData.green(),
    'Orange': GlassThemeData.orange(),
  }.entries) {
    testWidgets(
      '${entry.key} separates opaque panels from black content without blur or gloss',
      (tester) async {
        await tester.pumpWidget(
          themed(const GlassSurface(child: Text('Solid surface')), entry.value),
        );
        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          paintedBackground(
            tester.element(find.text('Solid surface')),
            entry.value.palette.background,
          ),
          entry.value.palette.surface,
        );
        expect(
          entry.value.palette.surface,
          isNot(entry.value.palette.background),
        );
        final copy = entry.value.palette.copyWith(
          accent: const Color(0xffcccccc),
        );
        expect(copy.opaqueSurfaces, isTrue);
        expect(copy, isNot(copy.copyWith(opaqueSurfaces: false)));
      },
    );

    testWidgets('${entry.key} controls keep their monochrome tint', (
      tester,
    ) async {
      final theme = entry.value;
      for (final highContrast in [false, true]) {
        await tester.pumpWidget(
          themed(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GlassSlider(value: .5, onChanged: (_) {}),
                GlassSwitch(value: true, onChanged: (_) {}),
              ],
            ),
            theme,
            highContrast: highContrast,
          ),
        );
        final slider = tester.widget<CupertinoSlider>(
          find.byType(CupertinoSlider),
        );
        final toggle = tester.widget<CupertinoSwitch>(
          find.byType(CupertinoSwitch),
        );
        expect(slider.thumbColor, theme.accent);
        expect(toggle.thumbColor, theme.accentForeground);
        expect(
          toggle.inactiveThumbColor,
          highContrast ? theme.foreground : theme.palette.controlThumb,
        );
      }
    });

    testWidgets('${entry.key} Increase Contrast keeps dark controls readable', (
      tester,
    ) async {
      final theme = entry.value;
      final focus = FocusNode();
      addTearDown(focus.dispose);
      Widget controls() => SizedBox(
        width: 360,
        child: DecoratedBox(
          decoration: BoxDecoration(color: theme.solidSurface),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GlassButton(
                  key: const ValueKey('contrast-focus'),
                  focusNode: focus,
                  onPressed: () {},
                  child: const Text('Glass'),
                ),
                GlassButton(
                  style: GlassButtonStyle.filled,
                  onPressed: () {},
                  child: const Text('Filled'),
                ),
                GlassButton(
                  key: const ValueKey('contrast-tinted'),
                  style: GlassButtonStyle.tinted,
                  onPressed: () {},
                  child: const Text('Tinted'),
                ),
                GlassButton(
                  style: GlassButtonStyle.plain,
                  onPressed: () {},
                  child: const Text('Plain'),
                ),
                const GlassButton(onPressed: null, child: Text('Unavailable')),
                GlassSegmentedControl<int>(
                  segments: const {0: Text('Alpha'), 1: Text('Beta')},
                  selected: 0,
                  onChanged: (_) {},
                ),
                const GlassTextField(placeholder: 'Find a control'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpWidget(themed(controls(), theme));
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.pumpWidget(themed(controls(), theme, highContrast: true));
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      expect(
        GlassTheme.of(tester.element(find.text('Glass'))).palette.background,
        const Color(0xff000000),
      );
      void checkText() {
        for (final label in [
          'Glass',
          'Filled',
          'Tinted',
          'Plain',
          'Unavailable',
          'Alpha',
          'Beta',
          'Find a control',
        ]) {
          final finder = find.text(label);
          final paragraph = tester.renderObject<RenderParagraph>(finder);
          final foreground = paragraph.text.style!.color!;
          final background = paintedBackground(
            tester.element(finder),
            theme.palette.background,
          );
          expect(
            contrast(foreground, background),
            greaterThanOrEqualTo(label == 'Unavailable' ? 3 : 4.5),
            reason: '$label must remain readable against its actual fill.',
          );
        }
      }

      checkText();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      final focusPaint = find
          .descendant(
            of: find.byKey(const ValueKey('contrast-focus')),
            matching: find.byType(CustomPaint),
          )
          .first;
      expect(
        tester.renderObject(focusPaint),
        paints..something((method, args) {
          if (method != #drawRRect) return false;
          final brush = args.last as Paint;
          return brush.style == PaintingStyle.stroke &&
              brush.color.toARGB32() == theme.focusRing.toARGB32();
        }),
      );
      expect(
        contrast(theme.focusRing, theme.solidSurface),
        greaterThanOrEqualTo(3),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey('contrast-tinted'))),
      );
      await tester.pumpAndSettle();
      checkText();
      await mouse.removePointer();
    });

    testWidgets('${entry.key} high-contrast switch separates thumb and track', (
      tester,
    ) async {
      var value = true;
      final theme = entry.value;
      final specimen = StatefulBuilder(
        builder: (context, setState) => GlassSurface(
          padding: const EdgeInsets.all(16),
          child: GlassSwitch(
            value: value,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
      );
      CupertinoSwitch current() =>
          tester.widget<CupertinoSwitch>(find.byType(CupertinoSwitch));
      await tester.pumpWidget(themed(specimen, theme));
      expect(current().thumbColor, theme.accentForeground);
      expect(current().inactiveThumbColor, theme.palette.controlThumb);
      await tester.pumpWidget(themed(specimen, theme, highContrast: true));
      await tester.pumpAndSettle();
      for (final expected in [true, false]) {
        final control = tester.widget<CupertinoSwitch>(
          find.byType(CupertinoSwitch),
        );
        expect(control.value, expected);
        final thumb = expected
            ? control.thumbColor!
            : control.inactiveThumbColor ?? control.thumbColor!;
        final track = Color.alphaBlend(
          expected ? control.activeTrackColor! : control.inactiveTrackColor!,
          theme.solidSurface,
        );
        // This is Glass's graphical-control readability target, not an Apple
        // specification for this particular switch's thumb.
        expect(
          contrast(thumb, track),
          greaterThanOrEqualTo(3),
          reason: 'Increase Contrast must distinguish the moving thumb.',
        );
        if (expected) {
          await tester.tap(find.byType(GlassSwitch));
          await tester.pumpAndSettle();
        }
      }
      await tester.pumpWidget(themed(specimen, theme));
      await tester.pumpAndSettle();
      expect(current().value, isFalse);
      expect(current().thumbColor, theme.accentForeground);
      expect(current().inactiveThumbColor, theme.palette.controlThumb);
    });
  }

  for (final entry in const {
    'light': GlassThemeData(),
    'dark': GlassThemeData(brightness: Brightness.dark),
    'One Dark Vivid': GlassThemeData.oneDarkVivid(),
  }.entries) {
    testWidgets('${entry.key} keeps its native white control thumbs', (
      tester,
    ) async {
      await tester.pumpWidget(
        themed(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GlassSlider(value: .5, onChanged: (_) {}),
              GlassSwitch(value: false, onChanged: (_) {}),
            ],
          ),
          entry.value,
        ),
      );
      final slider = tester.widget<CupertinoSlider>(
        find.byType(CupertinoSlider),
      );
      final toggle = tester.widget<CupertinoSwitch>(
        find.byType(CupertinoSwitch),
      );
      expect(slider.thumbColor, const Color(0xffffffff));
      expect(toggle.thumbColor, const Color(0xffffffff));
      expect(toggle.inactiveThumbColor, isNull);
    });
  }

  testWidgets(
    'custom roles reach controls, opaque materials and keyboard focus',
    (tester) async {
      final palette = GlassPalette.oneDarkVivid.copyWith(
        surface: const Color(0xff11271e),
        foreground: const Color(0xfff0f5ee),
        focusRing: const Color(0xffe8dca8),
        accent: const Color(0xffb9d9a7),
      );
      final theme = GlassThemeData(
        brightness: Brightness.dark,
        palette: palette,
      );
      final focus = FocusNode();
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        themed(
          GlassButton(
            focusNode: focus,
            onPressed: () {},
            child: const Text('Custom'),
          ),
          theme,
          highContrast: true,
        ),
      );
      final data = GlassTheme.of(tester.element(find.text('Custom')));
      expect(data.palette, palette);
      expect(
        DefaultTextStyle.of(tester.element(find.text('Custom'))).style.color,
        palette.foreground,
      );
      final fills = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((box) => box.decoration)
          .whereType<BoxDecoration>();
      expect(
        fills.any(
          (fill) => fill.color == palette.surface && fill.gradient == null,
        ),
        isTrue,
      );
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      focus.requestFocus();
      await tester.pumpAndSettle();
      expect(
        tester.widget<GlassSurface>(find.byType(GlassSurface)).focused,
        isTrue,
      );
      expect(data.focusRing, palette.focusRing);
      expect(
        contrast(data.focusRing, data.solidSurface),
        greaterThanOrEqualTo(3),
      );
    },
  );

  test('Green uses pure terminal green on black', () {
    const green = GlassPalette.green;
    expect(green.background, const Color(0xff000000));
    expect(green.surface, isNot(green.background));
    expect(green.material, isNot(green.surface));
    expect(green.foreground, const Color(0xff00ff00));
    expect(green.accent, const Color(0xff00ff00));
  });

  test('Orange uses the requested orange and grey over black', () {
    const orange = GlassPalette.orange;
    expect(orange.background, const Color(0xff000000));
    expect(orange.surface, isNot(orange.background));
    expect(orange.material, isNot(orange.surface));
    expect(orange.accent, const Color(0xffff6600));
    expect(orange.border, const Color(0xff4c4c4c));
    expect(orange.highlight, const Color(0xff4c4c4c));
  });

  test('new presets retain custom overrides and appearance settings', () {
    for (final theme in const [
      GlassThemeData.green(blur: 18, reduceMotion: true),
      GlassThemeData.orange(blur: 18, reduceTransparency: true),
    ]) {
      expect(theme.isDark, isTrue);
      expect(theme.palette.background.computeLuminance(), lessThan(.005));
      final changed = theme.copyWith(accent: const Color(0xffedc7a5));
      expect(changed.palette, theme.palette);
      expect(changed.blur, 18);
      expect(changed.reduceMotion, theme.reduceMotion);
      expect(changed.reduceTransparency, theme.reduceTransparency);
      expect(changed.accent, const Color(0xffedc7a5));
    }
    expect(const GlassThemeData.green().palette, GlassPalette.green);
    expect(const GlassThemeData.orange().palette, GlassPalette.orange);
    expect(
      GlassPalette.green.accent.g,
      greaterThan(GlassPalette.green.accent.r),
    );
    expect(
      GlassPalette.orange.accent.r,
      greaterThan(GlassPalette.orange.accent.g),
    );
  });

  test('custom palettes and motion settings survive copyWith', () {
    final original = GlassThemeData.oneDarkVivid(
      reduceMotion: true,
      reduceTransparency: true,
    );
    final changed = original.copyWith(
      blur: 12,
      palette: original.palette.copyWith(background: const Color(0xff0a160e)),
    );
    expect(changed.palette.background, const Color(0xff0a160e));
    expect(changed.palette.material, original.palette.material);
    expect(changed.reduceMotion, isTrue);
    expect(changed.reduceTransparency, isTrue);
    expect(changed, changed.copyWith());
    expect(changed.hashCode, changed.copyWith().hashCode);
    expect(changed, isNot(original));
  });
}
