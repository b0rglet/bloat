import 'package:flutter/widgets.dart';

import 'glass_surface.dart';
import 'glass_theme.dart';

/// Shows a dismissible, focus-contained glass panel. Escape and the barrier
/// follow Flutter route behavior; reduced motion removes the fade transition.
Future<T?> showGlassDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  String barrierLabel = 'Dismiss',
}) {
  final theme = GlassTheme.of(context);
  final platform = GlassTheme.platformOf(context);
  final textStyle = DefaultTextStyle.of(context).style;
  final reducedMotion = GlassTheme.reduceMotionOf(context);
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: barrierLabel,
    barrierColor: const Color(0xff081225)
        .withValues(alpha: theme.isDark ? .50 : .24),
    transitionDuration: reducedMotion
        ? Duration.zero
        : const Duration(milliseconds: 180),
    transitionBuilder: (context, animation, secondaryAnimation, child) =>
        FadeTransition(opacity: animation, child: child),
    pageBuilder: (context, animation, secondaryAnimation) => AnimatedPadding(
      padding: MediaQuery.viewInsetsOf(context),
      duration: reducedMotion
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      // The panel already avoids these insets. Children must not reserve the
      // keyboard a second time when keeping their editing caret visible.
      child: MediaQuery.removeViewInsets(
        context: context,
        removeLeft: true,
        removeTop: true,
        removeRight: true,
        removeBottom: true,
        child: DefaultTextStyle(
          style: textStyle,
          child: GlassTheme(
            data: theme,
            platform: platform,
            child: SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: FocusTraversalGroup(
                      child: GlassSurface(
                        borderRadius: BorderRadius.circular(30),
                        padding: const EdgeInsets.all(26),
                        child: SingleChildScrollView(
                          child: Builder(builder: builder),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
