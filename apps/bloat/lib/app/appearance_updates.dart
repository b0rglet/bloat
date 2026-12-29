import 'package:flutter/widgets.dart';

import '../core/appearance.dart';

/// Lets a widget below the app change preferences it can already read from
/// BloatTheme, such as the composer remembering an image-compression choice.
class AppearanceUpdates extends InheritedWidget {
  const AppearanceUpdates({
    super.key,
    required this.onChanged,
    required super.child,
  });

  final ValueChanged<AppearancePreferences> onChanged;

  static ValueChanged<AppearancePreferences>? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppearanceUpdates>()?.onChanged;

  @override
  bool updateShouldNotify(AppearanceUpdates oldWidget) => false;
}
