import 'package:flutter/widgets.dart';

import 'layout.dart';
import 'scope.dart';

/// Arranges an app-owned bar below or beside its content. The builder receives
/// the bar's long axis. Put SafeArea around this widget when needed. Native
/// UITabBarController and UINavigationController already position their own bars.
class DuoBarLayout extends StatelessWidget {
  const DuoBarLayout({super.key, required this.body, required this.barBuilder});

  final Widget body;
  final Widget Function(BuildContext context, Axis axis) barBuilder;

  @override
  Widget build(BuildContext context) {
    final edge = DuoLayoutScope.of(context).barEdge;
    final bottom = edge == DuoBarEdge.bottom;
    return Flex(
      direction: bottom ? Axis.vertical : Axis.horizontal,
      textDirection: edge == DuoBarEdge.left
          ? TextDirection.rtl
          : TextDirection.ltr,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: body),
        barBuilder(context, bottom ? Axis.horizontal : Axis.vertical),
      ],
    );
  }
}
