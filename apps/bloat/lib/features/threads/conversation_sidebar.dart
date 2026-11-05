import 'dart:math' as math;

import 'package:glass/glass.dart';

import '../../app/native_widgets.dart';

/// Shared inspector chrome; content owns its own navigation and scroll state.
class ConversationSidebar extends StatelessWidget {
  const ConversationSidebar({
    super.key,
    required this.title,
    required this.subtitle,
    required this.actions,
    required this.child,
    this.leading,
  });
  final String title, subtitle;
  final Widget? leading;
  final List<Widget> actions;
  final Widget child;
  @override
  Widget build(BuildContext context) => Column(
    children: [
      Container(
        key: const ValueKey('inspector-toolbar'),
        constraints: BoxConstraints(
          minHeight: math.max(
            44,
            MediaQuery.textScalerOf(context).scale(13) * 1.5 +
                MediaQuery.textScalerOf(context).scale(11) * 1.5 +
                4,
          ),
        ),
        color: GlassTheme.of(context).palette.material,
        foregroundDecoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: BloatTheme.of(context).colors.border),
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        child: Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 8)],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.5,
                      color: BloatTheme.of(context).colors.secondaryText,
                    ),
                  ),
                ],
              ),
            ),
            ...actions,
          ],
        ),
      ),
      Expanded(child: child),
    ],
  );
}
