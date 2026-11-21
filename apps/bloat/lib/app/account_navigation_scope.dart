import 'package:flutter/widgets.dart';

import '../core/account_navigation.dart';

/// Lets links opened from either timeline or an overlaid dialog find joined
/// rooms across the accounts in this window.
class AccountNavigationScope extends InheritedWidget {
  const AccountNavigationScope({
    super.key,
    required this.navigation,
    required super.child,
  });

  final AccountNavigation navigation;
  static AccountNavigation? maybeOf(BuildContext context) => context
      .getInheritedWidgetOfExactType<AccountNavigationScope>()
      ?.navigation;

  @override
  bool updateShouldNotify(AccountNavigationScope oldWidget) =>
      oldWidget.navigation != navigation;
}
