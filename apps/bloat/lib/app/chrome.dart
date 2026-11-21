import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:glass/glass.dart';

/// Window presentation only. Account/read state remains owned by BloatApp.
class BloatChromeScope extends InheritedWidget {
  const BloatChromeScope({
    super.key,
    this.active = true,
    this.nativeBackdrop = false,
    this.alwaysShowScrollbars = false,
    required super.child,
  });

  final bool active, nativeBackdrop, alwaysShowScrollbars;

  static BloatChromeScope? _of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BloatChromeScope>();

  static bool isMacOSOf(BuildContext context) =>
      GlassTheme.platformOf(context) == TargetPlatform.macOS;
  static bool activeOf(BuildContext context) => _of(context)?.active ?? true;
  static bool nativeBackdropOf(BuildContext context) =>
      isMacOSOf(context) &&
      !GlassTheme.opaqueOf(context) &&
      (_of(context)?.nativeBackdrop ?? false);
  static bool alwaysShowScrollbarsOf(BuildContext context) =>
      isMacOSOf(context) && (_of(context)?.alwaysShowScrollbars ?? false);

  @override
  bool updateShouldNotify(BloatChromeScope oldWidget) =>
      active != oldWidget.active ||
      nativeBackdrop != oldWidget.nativeBackdrop ||
      alwaysShowScrollbars != oldWidget.alwaysShowScrollbars;
}

enum BloatChromeRole { sidebar, toolbar }

/// One structural material plane. Native glass is already rendered beneath the
/// Flutter view, so it needs only a light tint here, never another blur.
class BloatChromeSurface extends StatelessWidget {
  const BloatChromeSurface({
    super.key,
    required this.role,
    required this.child,
  });

  final BloatChromeRole role;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!BloatChromeScope.isMacOSOf(context)) return child;
    final theme = GlassTheme.of(context);
    final opaque = GlassTheme.opaqueOf(context);
    final native = BloatChromeScope.nativeBackdropOf(context);
    final active = BloatChromeScope.activeOf(context);
    final toolbar = role == BloatChromeRole.toolbar;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final content = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: toolbar
            ? Border(
                bottom: BorderSide(
                  width: highContrast ? 1 : .5,
                  color: highContrast
                      ? theme.foreground
                      : theme.palette.border.withValues(
                          alpha: opaque ? 1 : (active ? .45 : .3),
                        ),
                ),
              )
            : null,
      ),
      child: child,
    );
    // Material changes must not replace the content subtree: its scroll
    // positions and input focus belong to the user, independent of appearance.
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: _background(
            theme,
            opaque: opaque,
            native: native,
            active: active,
          ),
        ),
        content,
      ],
    );
  }

  Widget _background(
    GlassThemeData theme, {
    required bool opaque,
    required bool native,
    required bool active,
  }) {
    final toolbar = role == BloatChromeRole.toolbar;
    if (opaque) {
      return ColoredBox(
        color: toolbar ? theme.palette.material : theme.palette.surface,
      );
    }
    if (native) {
      final tint = theme.palette.material.withValues(
        alpha: toolbar ? (theme.isDark ? .20 : .26) : .10,
      );
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.alphaBlend(
                theme.palette.highlight.withValues(
                  alpha: active ? (theme.isDark ? .035 : .10) : .02,
                ),
                tint,
              ),
              tint,
            ],
          ),
        ),
      );
    }
    if (role != BloatChromeRole.sidebar) {
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.alphaBlend(
                theme.palette.highlight.withValues(
                  alpha: theme.isDark ? .035 : .08,
                ),
                theme.palette.material,
              ),
              theme.palette.material,
            ],
          ),
        ),
      );
    }
    return GlassSurface(
      borderRadius: BorderRadius.zero,
      showBorder: false,
      shadow: false,
      child: const SizedBox.expand(),
    );
  }
}
