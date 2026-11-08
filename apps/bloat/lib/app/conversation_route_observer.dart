import 'package:flutter/widgets.dart';

/// Covers the conversation while a dialog, menu, or sign-in route is above it.
/// The app rebinds this hold when another account becomes active underneath.
class ConversationRouteObserver extends NavigatorObserver {
  ConversationRouteObserver(this.onChanged);

  final VoidCallback onChanged;
  final _routes = <Route<dynamic>>[];
  bool get covered => _routes.length > 1;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    onChanged();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    onChanged();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    onChanged();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        _routes.removeAt(index);
      } else {
        _routes[index] = newRoute;
      }
    } else if (newRoute != null) {
      _routes.add(newRoute);
    }
    onChanged();
  }
}
