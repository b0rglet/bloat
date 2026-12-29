import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:glass/glass.dart';

import '../core/appearance.dart';

/// A monospace family the platform has. Flutter hands family names to the
/// platform as they are, and the generic "monospace" is only an alias on
/// Android and Linux, so name a real font elsewhere.
String get bloatMonospaceFamily => switch (defaultTargetPlatform) {
  TargetPlatform.macOS || TargetPlatform.iOS => 'Menlo',
  TargetPlatform.windows => 'Consolas',
  TargetPlatform.android => 'monospace',
  _ => 'DejaVu Sans Mono',
};
const bloatMonospaceFallback = ['monospace'];

@immutable
class ChatColors {
  const ChatColors({
    this.senderColor,
    this.fontSize = 14,
    this.rowPadding = 3,
    this.sendKey = SendKey.enter,
  });
  final Color? senderColor;
  final double fontSize, rowPadding;
  final SendKey sendKey;
}

/// Mountain light after sunset: deep violet panels, pink accents and an
/// orange focus ring.
const alpenglowPalette = GlassPalette(
  background: Color(0xff1d1433),
  surface: Color(0xff281d47),
  material: Color(0xff352760),
  foreground: Color(0xfff8f2ff),
  secondaryForeground: Color(0xffcdbdea),
  disabledForeground: Color(0xff9483b8),
  border: Color(0xff5c4888),
  highlight: Color(0xff7a5fb3),
  shadow: Color(0xff110a21),
  accent: Color(0xffff6fb8),
  focusRing: Color(0xffffa45c),
);

/// The window behind Alpenglow's chrome and conversations: night violet at
/// the top left, turning rose from the middle of the window to the bottom
/// right.
const alpenglowGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [
    Color(0xff181030),
    Color(0xff2a1949),
    Color(0xff481e56),
    Color(0xff6a2652),
  ],
  stops: [0, .32, .5, 1],
);

/// The background of a custom theme with a glow: its background color until
/// the middle of the window, then warming to the glow at the bottom right.
LinearGradient customThemeGradient(CustomTheme theme) {
  final background = Color(theme.background), glow = Color(theme.glow!);
  return LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [
      background,
      Color.lerp(background, glow, .08)!,
      Color.lerp(background, glow, .35)!,
      glow,
    ],
    stops: const [0, .32, .5, 1],
  );
}

bool _isLight(Color color) => color.computeLuminance() > .4;

/// The full palette of a custom theme, derived from its few colors.
GlassPalette customThemePalette(CustomTheme theme) {
  final background = Color(theme.background),
      panel = Color(theme.panel),
      text = Color(theme.text),
      accent = Color(theme.accent);
  final light = _isLight(background);
  Color mix(Color a, Color b, double t) => Color.lerp(a, b, t)!;
  return GlassPalette(
    background: background,
    surface: panel,
    material: mix(panel, text, .05),
    foreground: text,
    secondaryForeground: mix(text, panel, .3),
    disabledForeground: mix(text, panel, .5),
    border: mix(panel, text, .2),
    highlight: light ? const Color(0xffffffff) : mix(panel, text, .35),
    shadow: light
        ? const Color(0xff0e1729)
        : mix(background, const Color(0xff000000), .55),
    accent: accent,
    focusRing: accent,
  );
}

GlassThemeData bloatGlassTheme(AppearancePreferences preferences) {
  final custom = preferences.customTheme;
  if (custom != null) {
    return GlassThemeData(
      brightness: _isLight(Color(custom.background))
          ? Brightness.light
          : Brightness.dark,
      palette: customThemePalette(custom),
      reduceTransparency: preferences.reduceTransparency,
      reduceMotion: preferences.reduceMotion,
    );
  }
  return GlassThemeData(
    brightness: preferences.palette == BloatPalette.light
        ? Brightness.light
        : Brightness.dark,
    palette: switch (preferences.palette) {
      BloatPalette.light => GlassPalette.light.copyWith(
        background: const Color(0xfffdfdfd),
        surface: const Color(0xffffffff),
        material: const Color(0xfff0f0f3),
        foreground: const Color(0xff1d1d1f),
        secondaryForeground: const Color(0xff6e6e73),
        border: const Color(0xffd1d1d6),
      ),
      BloatPalette.dark => GlassPalette.dark.copyWith(
        background: const Color(0xff1c1c1e),
        surface: const Color(0xff242426),
        material: const Color(0xff2b2b2e),
        foreground: const Color(0xffe7e7eb),
        secondaryForeground: const Color(0xffa6a6ad),
        border: const Color(0xff48484c),
        accent: const Color(0xff419cff),
      ),
      BloatPalette.oneDarkVivid => GlassPalette.oneDarkVivid,
      BloatPalette.green => GlassPalette.green,
      BloatPalette.orange => GlassPalette.orange,
      BloatPalette.alpenglow => alpenglowPalette,
    },
    reduceTransparency: preferences.reduceTransparency,
    reduceMotion: preferences.reduceMotion,
  );
}

/// The gradient painted behind the whole window for [preferences], if any.
Gradient? bloatBackgroundGradient(AppearancePreferences preferences) {
  if (preferences.customTheme case final custom?) {
    return custom.glow == null ? null : customThemeGradient(custom);
  }
  return preferences.palette == BloatPalette.alpenglow
      ? alpenglowGradient
      : null;
}

@immutable
class BloatColors {
  const BloatColors(this.glass);
  final GlassThemeData glass;
  @override
  bool operator ==(Object other) =>
      other is BloatColors && other.glass == glass;
  @override
  int get hashCode => glass.hashCode;
  GlassPalette get palette => glass.palette;
  Brightness get brightness => glass.brightness;
  Color get accent => glass.accent;
  Color get accentText => glass.accentForeground;
  Color get text => palette.foreground;
  Color get secondaryText => palette.secondaryForeground;
  Color get surface => palette.surface;
  Color get background => palette.background;
  Color get material => palette.material;
  Color get border => palette.border;
  Color get mutedSurface =>
      Color.alphaBlend(text.withValues(alpha: .04), surface);
  Color get selection =>
      Color.alphaBlend(accent.withValues(alpha: .14), surface);
  Color get error =>
      glass.isDark ? const Color(0xffff8e86) : const Color(0xffb42318);
  Color get errorSurface =>
      Color.alphaBlend(error.withValues(alpha: .10), surface);
  Color get warningSurface =>
      Color.alphaBlend(secondaryText.withValues(alpha: .07), surface);
}

@immutable
class BloatTextStyles {
  const BloatTextStyles(this.colors);
  final BloatColors colors;
  @override
  bool operator ==(Object other) =>
      other is BloatTextStyles && other.colors == colors;
  @override
  int get hashCode => colors.hashCode;
  TextStyle get body => TextStyle(
    fontFamily: '.AppleSystemUIFont',
    fontFamilyFallback: const ['Apple Color Emoji'],
    fontSize: 13,
    color: colors.text,
  );
  TextStyle get small =>
      body.copyWith(fontSize: 12, color: colors.secondaryText);
  TextStyle get title => body.copyWith(fontWeight: FontWeight.w600);
  TextStyle get heading =>
      body.copyWith(fontSize: 20, fontWeight: FontWeight.w600);
  TextStyle get labelLarge => title;
  TextStyle get headlineSmall => heading;
  TextStyle get largeHeading =>
      body.copyWith(fontSize: 26, fontWeight: FontWeight.w600);
}

@immutable
class BloatThemeData {
  const BloatThemeData({
    this.glass = const GlassThemeData(),
    this.preferences = const AppearancePreferences(),
  });
  final GlassThemeData glass;
  final AppearancePreferences preferences;
  BloatColors get colors => BloatColors(glass);

  /// Painted once behind the whole window when the palette has one.
  Gradient? get backgroundGradient => bloatBackgroundGradient(preferences);

  /// The fill of areas that sit directly on the window, such as the
  /// conversation: clear when a gradient shows through, otherwise the
  /// palette's solid background.
  Color get windowFill =>
      backgroundGradient == null ? colors.background : const Color(0x00000000);
  BloatTextStyles get text => BloatTextStyles(colors);
  ChatColors get chat => ChatColors(
    fontSize: preferences.messageTextSize,
    rowPadding: preferences.rowPadding,
    sendKey: preferences.sendKey,
    senderColor:
        preferences.customTheme == null &&
            (preferences.palette == BloatPalette.green ||
                preferences.palette == BloatPalette.orange)
        ? glass.accent
        : null,
  );
  CupertinoThemeData get cupertino => CupertinoThemeData(
    brightness: glass.brightness,
    primaryColor: glass.accent,
    primaryContrastingColor: glass.accentForeground,
    scaffoldBackgroundColor: glass.palette.background,
    barBackgroundColor: glass.palette.material,
    textTheme: CupertinoTextThemeData(
      textStyle: text.body,
      actionTextStyle: text.body.copyWith(color: glass.accent),
      navTitleTextStyle: text.title,
    ),
  );
}

BloatThemeData bloatTheme(
  Brightness brightness, {
  GlassThemeData? glass,
  AppearancePreferences preferences = const AppearancePreferences(),
}) => BloatThemeData(
  glass: glass ?? GlassThemeData(brightness: brightness),
  preferences: preferences,
);

class BloatTheme extends InheritedWidget {
  const BloatTheme({super.key, required this.data, required super.child});
  final BloatThemeData data;
  static BloatThemeData of(BuildContext context) {
    final inherited = context
        .dependOnInheritedWidgetOfExactType<BloatTheme>()
        ?.data;
    return BloatThemeData(
      glass: GlassTheme.of(context),
      preferences: inherited?.preferences ?? const AppearancePreferences(),
    );
  }

  @override
  bool updateShouldNotify(BloatTheme old) => data != old.data;
}

class BloatMark extends StatelessWidget {
  const BloatMark({super.key, this.size = 38});
  final double size;
  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: colors.accent,
        borderRadius: BorderRadius.circular(size * .3),
      ),
      child: Text(
        'b',
        style: TextStyle(
          color: colors.accentText,
          fontSize: size * .8,
          height: 1,
          fontWeight: FontWeight.w800,
          fontFamily: 'monospace',
        ),
      ),
    );
  }
}

class BloatControlInk extends InheritedWidget {
  const BloatControlInk({super.key, required this.color, required super.child});
  final Color color;
  static Color? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BloatControlInk>()?.color;
  @override
  bool updateShouldNotify(BloatControlInk old) => color != old.color;
}
