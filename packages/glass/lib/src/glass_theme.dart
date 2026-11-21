import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

/// The two material treatments. Prefer [regular] for text-heavy controls.
enum GlassMaterial { regular, clear }

/// Semantic color roles for an entire appearance, including its materials.
///
/// Host apps can replace any role with [copyWith]. Check custom text colors
/// against both [surface] and [background], and controls against [material].
@immutable
class GlassPalette {
  const GlassPalette({
    required this.background,
    required this.surface,
    required this.material,
    required this.foreground,
    required this.secondaryForeground,
    required this.disabledForeground,
    required this.border,
    required this.highlight,
    required this.shadow,
    required this.accent,
    required this.focusRing,
    this.controlThumb,
    this.opaqueSurfaces = false,
  });

  final Color background, surface, material;
  final Color foreground, secondaryForeground, disabledForeground;
  final Color border, highlight, shadow, accent, focusRing;

  /// Slider and inactive switch thumb tint. Null keeps native white thumbs.
  /// A tinted switch uses contrasting accent ink for its active thumb.
  final Color? controlThumb;

  /// Some palettes use flat, opaque materials as part of their appearance.
  /// This is independent of the host's accessibility preference.
  final bool opaqueSurfaces;

  static const light = GlassPalette(
    background: Color(0xfff5f5f2),
    surface: Color(0xfffdfdfc),
    material: Color(0xfff5f8fb),
    foreground: Color(0xff1b242d),
    secondaryForeground: Color(0xff53616e),
    disabledForeground: Color(0xff687480),
    border: Color(0xffd6dde3),
    highlight: Color(0xffffffff),
    shadow: Color(0xff0e1729),
    accent: Color(0xff0064d6),
    focusRing: Color(0xff005fc7),
  );
  static const dark = GlassPalette(
    background: Color(0xff11181f),
    surface: Color(0xff1c252e),
    material: Color(0xff1b2834),
    foreground: Color(0xfff0f4f7),
    secondaryForeground: Color(0xffb6c2cd),
    disabledForeground: Color(0xff96a5b2),
    border: Color(0xff3d5061),
    highlight: Color(0xffe0efff),
    shadow: Color(0xff000916),
    accent: Color(0xff8bc0ff),
    focusRing: Color(0xffa1d0ff),
  );

  /// Dusky charcoal and slate with One Dark Vivid-inspired blue and violet.
  static const oneDarkVivid = GlassPalette(
    background: Color(0xff21252b),
    surface: Color(0xff2c3340),
    material: Color(0xff363e4c),
    foreground: Color(0xffd7dae0),
    secondaryForeground: Color(0xffabb2bf),
    disabledForeground: Color(0xff89919e),
    border: Color(0xff626d80),
    highlight: Color(0xffc8ccd4),
    shadow: Color(0xff16191f),
    accent: Color(0xff61afef),
    focusRing: Color(0xffc678dd),
  );

  /// Saturated terminal green on black, including text and control chrome.
  static const green = GlassPalette(
    background: Color(0xff000000),
    surface: Color(0xff161d18),
    material: Color(0xff232e26),
    foreground: Color(0xff00ff00),
    secondaryForeground: Color(0xff00cc00),
    disabledForeground: Color(0xff009400),
    border: Color(0xff3b5942),
    highlight: Color(0xff3b5942),
    shadow: Color(0xff000000),
    accent: Color(0xff00ff00),
    focusRing: Color(0xff00ff00),
    controlThumb: Color(0xff00ff00),
    opaqueSurfaces: true,
  );

  /// Black content, charcoal panels and orange/grey chrome with neutral text.
  static const orange = GlassPalette(
    background: Color(0xff000000),
    surface: Color(0xff1e1e1e),
    material: Color(0xff303030),
    foreground: Color(0xffe6e6e6),
    secondaryForeground: Color(0xffb0b0b0),
    disabledForeground: Color(0xff808080),
    border: Color(0xff4c4c4c),
    highlight: Color(0xff4c4c4c),
    shadow: Color(0xff000000),
    accent: Color(0xffff6600),
    focusRing: Color(0xffff6600),
    controlThumb: Color(0xffff6600),
    opaqueSurfaces: true,
  );

  GlassPalette copyWith({
    Color? background,
    Color? surface,
    Color? material,
    Color? foreground,
    Color? secondaryForeground,
    Color? disabledForeground,
    Color? border,
    Color? highlight,
    Color? shadow,
    Color? accent,
    Color? focusRing,
    Color? controlThumb,
    bool? opaqueSurfaces,
  }) => GlassPalette(
    background: background ?? this.background,
    surface: surface ?? this.surface,
    material: material ?? this.material,
    foreground: foreground ?? this.foreground,
    secondaryForeground: secondaryForeground ?? this.secondaryForeground,
    disabledForeground: disabledForeground ?? this.disabledForeground,
    border: border ?? this.border,
    highlight: highlight ?? this.highlight,
    shadow: shadow ?? this.shadow,
    accent: accent ?? this.accent,
    focusRing: focusRing ?? this.focusRing,
    controlThumb: controlThumb ?? this.controlThumb,
    opaqueSurfaces: opaqueSurfaces ?? this.opaqueSurfaces,
  );

  @override
  bool operator ==(Object other) =>
      other is GlassPalette &&
      background == other.background &&
      surface == other.surface &&
      material == other.material &&
      foreground == other.foreground &&
      secondaryForeground == other.secondaryForeground &&
      disabledForeground == other.disabledForeground &&
      border == other.border &&
      highlight == other.highlight &&
      shadow == other.shadow &&
      accent == other.accent &&
      focusRing == other.focusRing &&
      controlThumb == other.controlThumb &&
      opaqueSurfaces == other.opaqueSurfaces;
  @override
  int get hashCode => Object.hash(
    background,
    surface,
    material,
    foreground,
    secondaryForeground,
    disabledForeground,
    border,
    highlight,
    shadow,
    accent,
    focusRing,
    controlThumb,
    opaqueSurfaces,
  );
}

/// Pointer-sized desktop controls and larger touch controls. These are Glass
/// design metrics, not an assertion of AppKit's exact control geometry.
enum GlassControlSize {
  small,
  regular,
  large;

  bool _desktop(BuildContext context) =>
      switch (GlassTheme.platformOf(context)) {
        TargetPlatform.macOS ||
        TargetPlatform.windows ||
        TargetPlatform.linux => true,
        _ => false,
      };

  double minimumDimension(BuildContext context) => _desktop(context)
      ? switch (this) {
          small => 24,
          regular => 28,
          large => 36,
        }
      : switch (this) {
          large => 52,
          _ => 44,
        };
  double fontSize(BuildContext context) => _desktop(context)
      ? switch (this) {
          small => 12,
          regular => 13,
          large => 14,
        }
      : 14;
  EdgeInsets padding(BuildContext context) => _desktop(context)
      ? switch (this) {
          small => const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          regular => const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          large => const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
        }
      : const EdgeInsets.symmetric(horizontal: 20, vertical: 12);
}

/// Visual choices only; application state stays with the host.
@immutable
class GlassThemeData {
  const GlassThemeData({
    this.brightness = Brightness.light,
    Color? accent,
    GlassPalette? palette,
    this.blur = 24,
    this.reduceTransparency = false,
    this.reduceMotion = false,
    this.windowActive = true,
    // Keep public argument names independent of private optional override storage.
    // ignore: prefer_initializing_formals
  }) : _accent = accent,
       // ignore: prefer_initializing_formals
       _palette = palette,
       assert(blur >= 0 && blur <= 60);

  const GlassThemeData.oneDarkVivid({
    double blur = 24,
    bool reduceTransparency = false,
    bool reduceMotion = false,
    bool windowActive = true,
  }) : this(
         brightness: Brightness.dark,
         palette: GlassPalette.oneDarkVivid,
         blur: blur,
         reduceTransparency: reduceTransparency,
         reduceMotion: reduceMotion,
         windowActive: windowActive,
       );

  const GlassThemeData.green({
    double blur = 24,
    bool reduceTransparency = false,
    bool reduceMotion = false,
    bool windowActive = true,
  }) : this(
         brightness: Brightness.dark,
         palette: GlassPalette.green,
         blur: blur,
         reduceTransparency: reduceTransparency,
         reduceMotion: reduceMotion,
         windowActive: windowActive,
       );

  const GlassThemeData.orange({
    double blur = 24,
    bool reduceTransparency = false,
    bool reduceMotion = false,
    bool windowActive = true,
  }) : this(
         brightness: Brightness.dark,
         palette: GlassPalette.orange,
         blur: blur,
         reduceTransparency: reduceTransparency,
         reduceMotion: reduceMotion,
         windowActive: windowActive,
       );

  final Brightness brightness;
  final Color? _accent;
  final GlassPalette? _palette;
  GlassPalette get palette =>
      _palette ?? (isDark ? GlassPalette.dark : GlassPalette.light);
  Color get accent => _accent ?? palette.accent;

  /// Blur radius in logical pixels. All filters are clipped to their surface.
  final double blur;

  /// Connect a host's native Reduce Transparency preference here.
  ///
  /// Flutter's MediaQuery does not currently expose that distinct preference.
  /// High Contrast also selects an opaque treatment automatically.
  final bool reduceTransparency;
  final bool reduceMotion;

  /// Visual activation of the containing desktop window, supplied by its host.
  /// It changes chrome emphasis without disabling controls or dimming content.
  final bool windowActive;

  bool get isDark => brightness == Brightness.dark;
  Color get foreground => palette.foreground;
  Color get secondaryForeground => palette.secondaryForeground;
  Color get disabledForeground => palette.disabledForeground;
  Color get solidSurface => palette.surface;
  Color get focusRing => palette.focusRing;

  Color get accentForeground {
    final color = accent.withValues(alpha: 1);
    final luminance = color.computeLuminance();
    return (luminance + .05) / .05 > 1.05 / (luminance + .05)
        ? const Color(0xff000000)
        : const Color(0xffffffff);
  }

  GlassThemeData copyWith({
    Brightness? brightness,
    Color? accent,
    GlassPalette? palette,
    double? blur,
    bool? reduceTransparency,
    bool? reduceMotion,
    bool? windowActive,
  }) => GlassThemeData(
    brightness: brightness ?? this.brightness,
    accent: accent ?? _accent,
    palette: palette ?? _palette,
    blur: blur ?? this.blur,
    reduceTransparency: reduceTransparency ?? this.reduceTransparency,
    reduceMotion: reduceMotion ?? this.reduceMotion,
    windowActive: windowActive ?? this.windowActive,
  );

  @override
  bool operator ==(Object other) =>
      other is GlassThemeData &&
      brightness == other.brightness &&
      accent == other.accent &&
      palette == other.palette &&
      blur == other.blur &&
      reduceTransparency == other.reduceTransparency &&
      reduceMotion == other.reduceMotion &&
      windowActive == other.windowActive;
  @override
  int get hashCode => Object.hash(
    brightness,
    accent,
    palette,
    blur,
    reduceTransparency,
    reduceMotion,
    windowActive,
  );
}

class GlassTheme extends InheritedWidget {
  const GlassTheme({
    super.key,
    required this.data,
    this.platform,
    required super.child,
  });
  final GlassThemeData data;

  /// Optional host override for embedded previews; otherwise follows Flutter.
  final TargetPlatform? platform;
  static TargetPlatform platformOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GlassTheme>()?.platform ??
      defaultTargetPlatform;

  static GlassThemeData of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GlassTheme>()?.data ??
      GlassThemeData(
        brightness:
            MediaQuery.maybePlatformBrightnessOf(context) ?? Brightness.light,
      );

  static bool opaqueOf(BuildContext context) =>
      of(context).reduceTransparency ||
      of(context).palette.opaqueSurfaces ||
      (MediaQuery.maybeHighContrastOf(context) ?? false);

  static bool reduceMotionOf(BuildContext context) =>
      of(context).reduceMotion ||
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false) ||
      (MediaQuery.maybeAccessibleNavigationOf(context) ?? false);

  @override
  bool updateShouldNotify(GlassTheme oldWidget) =>
      data != oldWidget.data || platform != oldWidget.platform;
}
