import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:glass/glass.dart';

import 'chrome.dart';
import 'mobile_layout.dart';
import 'theme.dart';
import 'scroll_behavior.dart';
import '../platform/mobile_platform.dart';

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
    this.nativeBackdrop = false,
    this.alwaysShowScrollbars = false,
    this.nativeWindow = false,
  });
  final GlobalKey<NavigatorState>? navigatorKey;
  final List<NavigatorObserver> navigatorObservers;
  final String title;
  final BloatThemeData? theme;
  final Widget? home;
  final ScrollBehavior scrollBehavior;
  final TransitionBuilder? builder;
  final bool nativeBackdrop, alwaysShowScrollbars, nativeWindow;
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
      builder: (context, child) => _WindowChrome(
        theme: data,
        nativeBackdrop: nativeBackdrop,
        nativeWindow: nativeWindow,
        alwaysShowScrollbars: alwaysShowScrollbars,
        builder: builder,
        child: child!,
      ),
      home: home,
    );
  }
}

/// Native focus affects chrome, while the read coordinator separately owns
/// whether a conversation is exposed. No account state lives in this widget.
class _WindowChrome extends StatefulWidget {
  const _WindowChrome({
    required this.theme,
    required this.child,
    required this.nativeBackdrop,
    required this.nativeWindow,
    required this.alwaysShowScrollbars,
    this.builder,
  });
  final BloatThemeData theme;
  final Widget child;
  final TransitionBuilder? builder;
  final bool nativeBackdrop, alwaysShowScrollbars, nativeWindow;

  @override
  State<_WindowChrome> createState() => _WindowChromeState();
}

class _WindowChromeState extends State<_WindowChrome> {
  StreamSubscription<os.DesktopEvent>? _events;
  int? _viewId;
  bool _bound = false;
  bool _active = true;
  int _generation = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _watchWindow();
  }

  @override
  void didUpdateWidget(_WindowChrome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nativeWindow != widget.nativeWindow) _watchWindow();
  }

  void _watchWindow() {
    if (!widget.nativeWindow || defaultTargetPlatform != TargetPlatform.macOS) {
      _generation++;
      unawaited(_events?.cancel());
      _events = null;
      _bound = false;
      _active = true;
      return;
    }
    final id = View.maybeOf(context)?.viewId;
    // Implicit-view fixtures use the plugin's primary-window binding.
    final viewId = id == 0 ? null : id;
    if (_bound && _viewId == viewId) return;
    _bound = true;
    _viewId = viewId;
    unawaited(_events?.cancel());
    final generation = ++_generation;
    final desktop = os.DesktopServices(viewId: viewId);
    unawaited(() async {
      try {
        final initial = await desktop.window.state();
        if (!mounted || generation != _generation) return;
        _updateActive(initial.focused);
        var receivedFocus = false;
        _events = desktop.events.listen((event) {
          if (event is os.DesktopFocusChanged && generation == _generation) {
            receivedFocus = true;
            _updateActive(event.focused);
          }
        }, onError: (Object _) {});
        final latest = await desktop.window.state();
        if (generation == _generation && !receivedFocus) {
          _updateActive(latest.focused);
        }
      } catch (_) {}
    }());
  }

  void _updateActive(bool active) {
    if (mounted && _active != active) setState(() => _active = active);
  }

  @override
  void dispose() {
    _generation++;
    unawaited(_events?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.theme;
    return BloatTheme(
      data: data,
      child: GlassTheme(
        platform: const BloatScrollBehavior().getPlatform(context),
        data: data.glass.copyWith(windowActive: _active),
        child: BloatChromeScope(
          active: _active,
          nativeBackdrop: widget.nativeBackdrop,
          alwaysShowScrollbars: widget.alwaysShowScrollbars,
          child: DefaultTextStyle(
            style: data.text.body,
            child: IconTheme(
              data: IconThemeData(color: data.colors.text, size: 17),
              child: DefaultSelectionStyle(
                selectionColor: data.colors.accent.withValues(alpha: .22),
                cursorColor: data.colors.accent,
                child: BloatNoticeHost(
                  child: DecoratedBox(
                    // A palette's gradient sits behind every page; pages that
                    // would fill with the solid background leave it clear.
                    decoration: BoxDecoration(
                      gradient: widget.nativeBackdrop
                          ? null
                          : data.backgroundGradient,
                    ),
                    child: Builder(
                      builder: (context) =>
                          widget.builder?.call(context, widget.child) ??
                          widget.child,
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
}

Future<T?> showBloatDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  final reduced = GlassTheme.reduceMotionOf(context);
  final mobile = mobilePlatform;
  final anchor = mobile ? mobilePopupAnchor(context) : null;
  return Navigator.of(context, rootNavigator: true).push<T>(
    RawDialogRoute<T>(
      pageBuilder: (routeContext, _, _) => mobile
          ? Builder(builder: builder)
          : SafeArea(child: builder(routeContext)),
      barrierDismissible: barrierDismissible,
      barrierLabel: CupertinoLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: GlassTheme.of(context).palette.shadow
          .withValues(alpha: .30),
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      transitionDuration: reduced
          ? Duration.zero
          : const Duration(milliseconds: 100),
      // Place the entire mobile route before RawDialogRoute's sub-screen
      // wrapper. The shared layout consumes the fold and keyboard once.
      transitionBuilder: (_, animation, _, child) => FadeTransition(
        opacity: animation,
        child: mobile
            ? BloatOverlayAlignment(anchorPoint: anchor, child: child)
            : child,
      ),
    ),
  );
}

Future<T?> showBloatActionSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Offset? anchorPoint,
}) {
  final route = _BloatActionSheetRoute<T>(
    builder: builder,
    anchorPoint: anchorPoint ?? mobilePopupAnchor(context),
    reduceMotion: GlassTheme.reduceMotionOf(context),
    barrierLabel: CupertinoLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: CupertinoDynamicColor.resolve(
      kCupertinoModalBarrierColor,
      context,
    ),
  );
  return Navigator.of(context, rootNavigator: true).push(route);
}

class _BloatActionSheetRoute<T> extends PopupRoute<T> {
  _BloatActionSheetRoute({
    required this.builder,
    required this.anchorPoint,
    required this.barrierColor,
    required this.barrierLabel,
    required this.reduceMotion,
  });
  final bool reduceMotion;
  final WidgetBuilder builder;
  final Offset? anchorPoint;
  @override
  final Color barrierColor;
  @override
  final String barrierLabel;
  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration =>
      reduceMotion ? Duration.zero : const Duration(milliseconds: 280);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => BloatOverlayAlignment(
    alignment: Alignment.bottomCenter,
    anchorPoint: anchorPoint,
    child: SlideTransition(
      position: animation
          .drive(CurveTween(curve: Curves.easeOutCubic))
          .drive(Tween(begin: const Offset(0, 1), end: Offset.zero)),
      child: CupertinoUserInterfaceLevel(
        data: CupertinoUserInterfaceLevelData.elevated,
        child: Semantics(
          scopesRoute: true,
          explicitChildNodes: true,
          child: Builder(builder: builder),
        ),
      ),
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
        Positioned.fill(
          child: BloatOverlayAlignment(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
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
