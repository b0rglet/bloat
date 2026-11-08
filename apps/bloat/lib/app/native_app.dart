import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:glass/glass.dart';

import 'theme.dart';
import 'scroll_behavior.dart';

/// The desktop application root uses Cupertino editing, routes and localization.
class BloatApplication extends StatelessWidget {
  const BloatApplication({
    super.key,
    this.title = 'Bloat',
    this.theme,
    this.home,
    this.scrollBehavior = const BloatScrollBehavior(),
    this.builder,
    this.navigatorKey,
    this.navigatorObservers = const [],
  });
  final GlobalKey<NavigatorState>? navigatorKey;
  final List<NavigatorObserver> navigatorObservers;
  final String title;
  final BloatThemeData? theme;
  final Widget? home;
  final ScrollBehavior scrollBehavior;
  final TransitionBuilder? builder;
  @override
  Widget build(BuildContext context) {
    final data = theme ?? bloatTheme(Brightness.dark);
    return CupertinoApp(
      navigatorKey: navigatorKey,
      navigatorObservers: navigatorObservers,
      title: title,
      debugShowCheckedModeBanner: false,
      theme: data.cupertino,
      scrollBehavior: scrollBehavior,
      builder: (context, child) => BloatTheme(
        data: data,
        child: GlassTheme(
          platform: const BloatScrollBehavior().getPlatform(context),
          data: data.glass,
          child: DefaultTextStyle(
            style: data.text.body,
            child: IconTheme(
              data: IconThemeData(color: data.colors.text, size: 17),
              child: DefaultSelectionStyle(
                selectionColor: data.colors.accent.withValues(alpha: .22),
                cursorColor: data.colors.accent,
                child: BloatNoticeHost(
                  child: builder?.call(context, child) ?? child!,
                ),
              ),
            ),
          ),
        ),
      ),
      home: home,
    );
  }
}

Future<T?> showBloatDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  final reduced = GlassTheme.reduceMotionOf(context);
  return Navigator.of(context, rootNavigator: true).push<T>(
    RawDialogRoute<T>(
      pageBuilder: (routeContext, _, _) =>
          SafeArea(child: builder(routeContext)),
      barrierDismissible: barrierDismissible,
      barrierLabel: CupertinoLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: GlassTheme.of(context).palette.shadow
          .withValues(alpha: .30),
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      transitionDuration: reduced
          ? Duration.zero
          : const Duration(milliseconds: 100),
      transitionBuilder: (_, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

class BloatNoticeHost extends StatefulWidget {
  const BloatNoticeHost({super.key, required this.child});
  final Widget child;
  @override
  State<BloatNoticeHost> createState() => _BloatNoticeHostState();
}

class _BloatNoticeHostState extends State<BloatNoticeHost> {
  String? _message;
  Timer? _timer;
  void show(String message) {
    _timer?.cancel();
    setState(() => _message = message);
    _timer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _message = null);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      widget.child,
      if (_message != null)
        Positioned(
          left: 20,
          right: 20,
          bottom: 20,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Semantics(
                liveRegion: true,
                child: GlassSurface(
                  borderRadius: BorderRadius.circular(8),
                  padding: const EdgeInsets.fromLTRB(12, 8, 5, 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: Text(_message!)),
                      CupertinoButton(
                        padding: const EdgeInsets.all(5),
                        minimumSize: Size.zero,
                        onPressed: () {
                          _timer?.cancel();
                          setState(() => _message = null);
                        },
                        child: Icon(
                          CupertinoIcons.xmark,
                          size: 14,
                          color: GlassTheme.of(context).secondaryForeground,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

void showBloatNotice(BuildContext context, String message) {
  final host = context.findAncestorStateOfType<_BloatNoticeHostState>();
  if (host != null) {
    host.show(message);
    return;
  }
  // Embedders without the application root still receive an actionable error.
  unawaited(
    showBloatDialog<void>(
      context: context,
      builder: (c) => CupertinoAlertDialog(
        content: Text(message),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(c),
            child: const Text('OK'),
          ),
        ],
      ),
    ),
  );
}
