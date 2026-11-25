import 'dart:math' as math;

import 'package:glass/glass.dart';

import '../../app/native_widgets.dart';
import '../../app/chrome.dart';
import 'mobile_thread_header.dart';

/// Shared inspector chrome; content owns its own navigation and scroll state.
class ConversationSidebar extends StatelessWidget {
  const ConversationSidebar({
    super.key,
    required this.title,
    required this.subtitle,
    required this.actions,
    required this.child,
    this.leading,
    this.mobileHeader,
    this.floatingHeader = false,
  });
  final String title, subtitle;
  final Widget? leading, mobileHeader;
  final bool floatingHeader;
  final List<Widget> actions;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    if (mobileHeader case final header?) {
      return ColoredBox(
        color: BloatTheme.of(context).colors.background,
        child: Column(
          children: [
            if (!floatingHeader) header,
            Expanded(child: child),
            if (!floatingHeader)
              SizedBox(
                height:
                    MobileThreadNavigation.maybeOf(context)?.bottomInset ?? 0,
              ),
          ],
        ),
      );
    }
    return _desktop(context);
  }

  Widget _desktop(BuildContext context) => Column(
    children: [
      BloatChromeSurface(
        role: BloatChromeRole.toolbar,
        child: Container(
          key: const ValueKey('inspector-toolbar'),
          constraints: BoxConstraints(
            minHeight: math.max(
              44,
              MediaQuery.textScalerOf(context).scale(13) * 1.5 +
                  MediaQuery.textScalerOf(context).scale(11) * 1.5 +
                  4,
            ),
          ),
          color: BloatChromeScope.isMacOSOf(context)
              ? null
              : GlassTheme.of(context).palette.material,
          foregroundDecoration: BloatChromeScope.isMacOSOf(context)
              ? null
              : BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: BloatTheme.of(context).colors.border,
                    ),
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
      ),
      Expanded(
        child: BloatChromeScope.isMacOSOf(context)
            ? ColoredBox(
                color: BloatTheme.of(context).colors.surface,
                child: child,
              )
            : child,
      ),
    ],
  );
}
