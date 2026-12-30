import 'package:bloat/app/appearance_panel.dart';
import 'package:bloat/app/color_picker.dart';
import 'package:bloat/app/custom_theme_editor.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/generic_platform.dart';

const _sunset = CustomTheme(
  id: 'sunset',
  name: 'Sunset',
  background: 0xff201020,
  panel: 0xff2c1830,
  text: 0xfff4ecf6,
  accent: 0xffff8a3d,
  glow: 0xff7a2a3a,
);

void main() {
  useGenericPlatform();

  group('preferences', () {
    test('custom themes and the chosen one survive a round trip', () {
      final saved = const AppearancePreferences(
        customThemes: [_sunset],
        customThemeId: 'sunset',
      ).toJson();
      final restored = AppearancePreferences.fromJson(saved);
      expect(restored.customThemes, [_sunset]);
      expect(restored.customTheme, _sunset);
      expect(restored.themeLabel, 'Sunset');
    });

    test('unreadable themes are dropped and a missing choice falls back', () {
      final restored = AppearancePreferences.fromJson({
        'palette': 'green',
        'customThemes': [
          _sunset.toJson(),
          {'id': 'x', 'name': '', 'background': 0, 'panel': 0, 'text': 0},
          {'id': 'y', 'name': 'Bad', 'background': 'red'},
          'nonsense',
        ],
        'customThemeId': 'gone',
      });
      expect(restored.customThemes, [_sunset]);
      expect(restored.customTheme, isNull);
      expect(restored.themeLabel, 'Green');
      expect(
        bloatGlassTheme(restored).palette.accent,
        bloatGlassTheme(
          const AppearancePreferences(palette: BloatPalette.green),
        ).palette.accent,
      );
    });

    test('a theme without a glow has no gradient', () {
      final plain = _sunset.copyWith(glow: () => null);
      final preferences = AppearancePreferences(
        customThemes: [plain],
        customThemeId: plain.id,
      );
      expect(bloatBackgroundGradient(preferences), isNull);
      final glowing = AppearancePreferences(
        customThemes: const [_sunset],
        customThemeId: _sunset.id,
      );
      final gradient = bloatBackgroundGradient(glowing)!;
      expect(gradient.colors.first, const Color(0xff201020));
      expect(gradient.colors.last, const Color(0xff7a2a3a));
      expect(gradient.stops![2], .5);
    });

    test('the derived palette uses the chosen colors', () {
      final glass = bloatGlassTheme(
        const AppearancePreferences(
          customThemes: [_sunset],
          customThemeId: 'sunset',
        ),
      );
      expect(glass.brightness, Brightness.dark);
      expect(glass.palette.background, const Color(0xff201020));
      expect(glass.palette.surface, const Color(0xff2c1830));
      expect(glass.palette.foreground, const Color(0xfff4ecf6));
      expect(glass.palette.accent, const Color(0xffff8a3d));
      final light = bloatGlassTheme(
        AppearancePreferences(
          customThemes: [
            _sunset.copyWith(background: 0xfff8f4ee, text: 0xff201a18),
          ],
          customThemeId: 'sunset',
        ),
      );
      expect(light.brightness, Brightness.light);
    });

    test('hex values parse and print', () {
      expect(parseHexColor('#FF8A3D'), const Color(0xffff8a3d));
      expect(parseHexColor('ff8a3d'), const Color(0xffff8a3d));
      expect(parseHexColor('#ff8a3'), isNull);
      expect(parseHexColor('#gg8a3d'), isNull);
      expect(hexOfColor(const Color(0xff00010a)), '#00010a');
    });
  });

  Future<AppearancePreferences Function()> open(
    WidgetTester tester, [
    AppearancePreferences initial = const AppearancePreferences(),
  ]) async {
    tester.view.physicalSize = const Size(900, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var current = initial;
    await tester.pumpWidget(
      BloatApplication(
        home: StatefulBuilder(
          builder: (context, setState) => AppearancePanel(
            preferences: current,
            onChanged: (value) => setState(() => current = value),
          ),
        ),
      ),
    );
    return () => current;
  }

  genericTestWidgets(
    'theme names use the editor’s character limit when restored',
    (tester) async {
      final current = await open(tester);
      await tester.tap(find.byKey(const ValueKey('custom-theme-new')));
      await tester.pumpAndSettle();
      final label = '🌅' * CustomTheme.maxNameLength;
      await tester.enterText(
        find.byKey(const ValueKey('custom-theme-name')),
        label,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('custom-theme-save')));
      await tester.pumpAndSettle();
      final saved = current();
      expect(saved.customTheme?.name, label);
      expect(
        AppearancePreferences.fromJson(saved.toJson()).customTheme,
        saved.customTheme,
      );
      expect(
        CustomTheme.tryParse(_sunset.copyWith(name: '${label}x').toJson()),
        isNull,
      );
    },
  );

  genericTestWidgets('window gradients cover native glass behind clear pages', (
    tester,
  ) async {
    for (final preferences in const [
      AppearancePreferences(palette: BloatPalette.alpenglow),
      AppearancePreferences(customThemes: [_sunset], customThemeId: 'sunset'),
    ]) {
      final theme = bloatTheme(
        Brightness.dark,
        glass: bloatGlassTheme(preferences),
        preferences: preferences,
      );
      await tester.pumpWidget(
        BloatApplication(
          nativeBackdrop: true,
          theme: theme,
          home: ColoredBox(color: theme.windowFill),
        ),
      );
      await tester.pumpAndSettle();
      expect(theme.windowFill.a, 0);
      final gradient = theme.backgroundGradient!;
      expect(gradient.colors.map((color) => color.a), everyElement(1));
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).gradient == gradient,
        ),
        findsOneWidget,
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  genericTestWidgets('a new theme is saved, chosen, edited and deleted', (
    tester,
  ) async {
    final current = await open(
      tester,
      const AppearancePreferences(palette: BloatPalette.alpenglow),
    );

    await tester.tap(find.byKey(const ValueKey('custom-theme-new')));
    await tester.pumpAndSettle();
    // It starts from the theme in use, Alpenglow, glow included.
    expect(
      tester
          .widget<BloatSwitchTile>(
            find.byKey(const ValueKey('custom-theme-glow')),
          )
          .value,
      isTrue,
    );
    await tester.enterText(
      find.byKey(const ValueKey('custom-theme-name')),
      'Sunset',
    );
    await tester.tap(find.byKey(const ValueKey('custom-theme-slot-accent')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('color-picker-hex')),
      '#ff8a3d',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('custom-theme-save')));
    await tester.pumpAndSettle();

    var saved = current();
    expect(saved.customThemes, hasLength(1));
    final theme = saved.customTheme!;
    expect(theme.name, 'Sunset');
    expect(theme.accent, 0xffff8a3d);
    expect(theme.glow, isNotNull);
    expect(bloatGlassTheme(saved).palette.accent, const Color(0xffff8a3d));
    expect(find.text('Sunset'), findsOneWidget);

    // A built-in theme can be chosen again, then the custom one.
    await tester.tap(find.byKey(const ValueKey('theme-dark')));
    await tester.pumpAndSettle();
    expect(current().customTheme, isNull);
    expect(current().palette, BloatPalette.dark);
    expect(current().customThemes, hasLength(1));
    await tester.tap(find.byKey(ValueKey('theme-custom-${theme.id}')));
    await tester.pumpAndSettle();
    expect(current().customTheme?.id, theme.id);

    // Editing replaces the saved theme rather than adding one.
    await tester.tap(find.byKey(const ValueKey('custom-theme-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('custom-theme-glow')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('custom-theme-save')));
    await tester.pumpAndSettle();
    saved = current();
    expect(saved.customThemes, hasLength(1));
    expect(saved.customTheme!.glow, isNull);
    expect(bloatBackgroundGradient(saved), isNull);

    await tester.tap(find.byKey(const ValueKey('custom-theme-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('custom-theme-delete-confirm')));
    await tester.pumpAndSettle();
    saved = current();
    expect(saved.customThemes, isEmpty);
    expect(saved.customTheme, isNull);
    expect(saved.palette, BloatPalette.dark);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets('cancelling the editor saves nothing', (tester) async {
    final current = await open(tester);
    await tester.tap(find.byKey(const ValueKey('custom-theme-new')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(current().customThemes, isEmpty);
  });

  genericTestWidgets('an empty name cannot be saved and low contrast warns', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.byKey(const ValueKey('custom-theme-new')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('custom-theme-name')),
      '  ',
    );
    await tester.pump();
    expect(
      tester
          .widget<BloatButton>(find.byKey(const ValueKey('custom-theme-save')))
          .onPressed,
      isNull,
    );
    expect(find.byKey(const ValueKey('custom-theme-contrast')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('custom-theme-slot-text')));
    await tester.pumpAndSettle();
    // Dark's background is near black; near-black text is unreadable on it.
    await tester.enterText(
      find.byKey(const ValueKey('color-picker-hex')),
      '#202022',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('custom-theme-contrast')), findsOneWidget);
  });

  genericTestWidgets('dragging the picker changes the color', (tester) async {
    Color? picked;
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: SizedBox(
            width: 300,
            child: BloatColorPicker(
              color: const Color(0xff808080),
              onChanged: (color) => picked = color,
            ),
          ),
        ),
      ),
    );
    final area = find.byKey(const ValueKey('color-picker-area'));
    // The top right corner is the brightest, most saturated color.
    await tester.tapAt(tester.getTopRight(area) + const Offset(-1, 1));
    await tester.pump();
    final hsv = HSVColor.fromColor(picked!);
    expect(hsv.saturation, greaterThan(.95));
    expect(hsv.value, greaterThan(.95));

    final hue = find.byKey(const ValueKey('color-picker-hue'));
    await tester.tapAt(tester.getCenter(hue));
    await tester.pump();
    expect(HSVColor.fromColor(picked!).hue, closeTo(180, 4));
    expect(find.text(hexOfColor(picked!)), findsOneWidget);
  });

  test('a new theme starts from the theme in use', () {
    final theme = customThemeFrom(
      const AppearancePreferences(palette: BloatPalette.green),
      name: 'Mine',
    );
    final green = bloatGlassTheme(
      const AppearancePreferences(palette: BloatPalette.green),
    ).palette;
    expect(theme.background, green.background.toARGB32());
    expect(theme.accent, green.accent.toARGB32());
    expect(theme.glow, isNull);
  });
}
