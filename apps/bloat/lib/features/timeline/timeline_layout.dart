import 'package:flutter/foundation.dart';

/// Shared by conversations so changing rooms does not reset the name column.
class TimelineLayout extends ChangeNotifier {
  static const defaultUsernameWidth = 144.0;
  static const minUsernameWidth = 72.0;
  static const maxUsernameWidth = 320.0;
  static const horizontalPadding = 16.0;
  static const verticalPadding = 16.0;
  static const timestampWidth = 48.0;
  static const separatorWidth = 14.0;
  static const messageRightPadding = 24.0;
  static const minMessageWidth = 160.0;

  double _usernameWidth = defaultUsernameWidth;
  double get usernameWidth => _usernameWidth;

  void resizeUsernameColumn(double width) {
    if (!width.isFinite) return;
    final next = width.clamp(minUsernameWidth, maxUsernameWidth);
    if (next == _usernameWidth) return;
    _usernameWidth = next;
    notifyListeners();
  }

  void resetUsernameColumn() => resizeUsernameColumn(defaultUsernameWidth);

  double maxWidthForViewport(double width) =>
      (width -
              horizontalPadding -
              timestampWidth -
              separatorWidth -
              messageRightPadding -
              minMessageWidth)
          .clamp(minUsernameWidth, maxUsernameWidth);

  double widthForViewport(double width) =>
      _usernameWidth.clamp(minUsernameWidth, maxWidthForViewport(width));
}
