import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import 'chrome.dart';

/// Keep the engine's macOS trackpad deltas and velocity tracking intact.
class BloatScrollBehavior extends ScrollBehavior {
  const BloatScrollBehavior();

  @override
  TargetPlatform getPlatform(BuildContext context) =>
      switch (defaultTargetPlatform) {
        TargetPlatform.linux => TargetPlatform.linux,
        TargetPlatform.windows => TargetPlatform.windows,
        TargetPlatform.iOS => TargetPlatform.iOS,
        TargetPlatform.android => TargetPlatform.android,
        _ => TargetPlatform.macOS,
      };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    if (getPlatform(context) == TargetPlatform.macOS) {
      return const BouncingScrollPhysics(
        decelerationRate: ScrollDecelerationRate.fast,
        parent: AlwaysScrollableScrollPhysics(
          parent: RangeMaintainingScrollPhysics(),
        ),
      );
    }
    return super.getScrollPhysics(context);
  }

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (getPlatform(context) == TargetPlatform.macOS) {
      return CupertinoScrollbar(
        controller: details.controller,
        thumbVisibility: BloatChromeScope.alwaysShowScrollbarsOf(context),
        thickness: 6,
        thicknessWhileDragging: 9,
        radius: const Radius.circular(4),
        radiusWhileDragging: const Radius.circular(4),
        child: child,
      );
    }
    return super.buildScrollbar(context, child, details);
  }
}
