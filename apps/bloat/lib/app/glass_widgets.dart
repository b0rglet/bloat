import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:glass/glass.dart';

import 'theme.dart';

class BloatButton extends StatelessWidget {
  const BloatButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.autofocus = false,
    this.style = GlassButtonStyle.filled,
    this.padding,
  });
  BloatButton.icon({
    super.key,
    required this.onPressed,
    required Widget icon,
    required Widget label,
    this.autofocus = false,
    this.style = GlassButtonStyle.filled,
    this.padding,
  }) : child = Row(
         mainAxisSize: MainAxisSize.min,
         children: [
           icon,
           const SizedBox(width: 8),
           Flexible(child: label),
         ],
       );
  final VoidCallback? onPressed;
  final Widget child;
  final bool autofocus;
  final GlassButtonStyle style;
  final EdgeInsetsGeometry? padding;
  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final effectiveStyle =
        style == GlassButtonStyle.tinted &&
            GlassTheme.platformOf(context) == TargetPlatform.macOS
        ? GlassButtonStyle.secondary
        : style;
    return BloatControlInk(
      color: onPressed == null
          ? theme.disabledForeground
          : effectiveStyle == GlassButtonStyle.filled
          ? theme.accentForeground
          : theme.foreground,
      child: GlassButton(
        shadow: false,
        autofocus: autofocus,
        onPressed: onPressed,
        style: effectiveStyle,
        padding: padding,
        borderRadius: BorderRadius.circular(
          GlassTheme.platformOf(context) == TargetPlatform.macOS ? 8 : 6,
        ),
        child: child,
      ),
    );
  }
}

class BloatTextButton extends BloatButton {
  const BloatTextButton({
    super.key,
    required super.onPressed,
    required super.child,
    super.padding,
  }) : super(style: GlassButtonStyle.plain);
  BloatTextButton.icon({
    super.key,
    required super.onPressed,
    required super.icon,
    required super.label,
    super.padding,
  }) : super.icon(style: GlassButtonStyle.plain);
}

class BloatSecondaryButton extends BloatButton {
  const BloatSecondaryButton({
    super.key,
    required super.onPressed,
    required super.child,
  }) : super(style: GlassButtonStyle.tinted);
  BloatSecondaryButton.icon({
    super.key,
    required super.onPressed,
    required super.icon,
    required super.label,
  }) : super.icon(style: GlassButtonStyle.tinted);
}

class BloatIconButton extends StatelessWidget {
  const BloatIconButton({
    super.key,
    required this.onPressed,
    required this.icon,
    this.tooltip,
    this.filled = false,
    this.borderRadius,
  });
  const BloatIconButton.filled({
    super.key,
    required this.onPressed,
    required this.icon,
    this.tooltip,
    this.borderRadius,
  }) : filled = true;
  final VoidCallback? onPressed;
  final Widget icon;
  final String? tooltip;
  final bool filled;
  final BorderRadius? borderRadius;
  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final button = BloatControlInk(
      color: onPressed == null
          ? theme.disabledForeground
          : filled
          ? theme.accentForeground
          : theme.foreground,
      child: GlassButton(
        shadow: false,
        onPressed: onPressed,
        semanticLabel: tooltip,
        padding: const EdgeInsets.all(5),
        size: GlassControlSize.small,
        borderRadius:
            borderRadius ??
            BorderRadius.circular(
              GlassTheme.platformOf(context) == TargetPlatform.macOS ? 8 : 5,
            ),
        style: filled ? GlassButtonStyle.filled : GlassButtonStyle.plain,
        child: icon,
      ),
    );
    // The button's semantic label already says this; a screen reader would
    // otherwise read the tooltip as well.
    return tooltip == null
        ? button
        : GlassTooltip(
            message: tooltip!,
            excludeFromSemantics: true,
            child: button,
          );
  }
}

class BloatReactionButton extends StatelessWidget {
  const BloatReactionButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.selected = false,
    this.failed = false,
  });
  final VoidCallback? onPressed;
  final Widget child;
  final bool selected, failed;
  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected ? colors.mutedSurface : null,
        border: selected ? Border.all(color: colors.border) : null,
        borderRadius: BorderRadius.circular(5),
      ),
      child: GlassButton(
        shadow: false,
        onPressed: onPressed,
        style: GlassButtonStyle.plain,
        size: GlassControlSize.small,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        borderRadius: BorderRadius.circular(5),
        child: DefaultTextStyle.merge(
          style: TextStyle(color: failed ? colors.error : colors.secondaryText),
          child: child,
        ),
      ),
    );
  }
}

class BloatAttachmentTag extends StatelessWidget {
  const BloatAttachmentTag({super.key, required this.label, this.onDeleted});
  final Widget label;
  final VoidCallback? onDeleted;
  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(maxWidth: 260),
    padding: const EdgeInsets.only(left: 8),
    decoration: BoxDecoration(
      color: BloatTheme.of(context).colors.mutedSurface,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: label),
        BloatIconButton(
          tooltip: 'Remove attachment',
          onPressed: onDeleted,
          icon: const Icon(CupertinoIcons.xmark, size: 12),
        ),
      ],
    ),
  );
}

/// Labeled native switch with a full-row pointer target and merged semantics.
class BloatSwitchTile extends StatelessWidget {
  const BloatSwitchTile({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.dense = false,
    this.contentPadding = EdgeInsets.zero,
  });
  final Widget title;
  final Widget? subtitle;
  final bool value;
  final bool dense;
  final ValueChanged<bool>? onChanged;
  final EdgeInsetsGeometry contentPadding;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: Padding(
        padding: contentPadding.add(
          EdgeInsets.symmetric(vertical: dense ? 2 : 10),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  title,
                  if (subtitle != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: DefaultTextStyle.merge(
                        style: TextStyle(
                          fontSize: 12,
                          color: GlassTheme.of(context).secondaryForeground,
                        ),
                        child: subtitle!,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 16),
            GlassSwitch(value: value, onChanged: onChanged),
          ],
        ),
      ),
    ),
  );
}

/// A compact desktop dialog, using widget routing and a Glass surface.
class BloatDialog extends StatelessWidget {
  const BloatDialog({
    super.key,
    this.title,
    this.content,
    this.actions = const [],
    this.scrollable = false,
  });
  final Widget? title, content;
  final List<Widget> actions;
  final bool scrollable;
  @override
  Widget build(BuildContext context) {
    final requested = content is SizedBox ? (content as SizedBox).width : null;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        24,
        24,
        24 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Center(
        // A dialog route measures the panel before choosing its safe position.
        widthFactor: 1,
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: requested == null
                ? 620
                : (requested + 40).clamp(280, 620),
          ),
          child: GlassSurface(
            borderRadius: BorderRadius.circular(12),
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (title != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Semantics(
                      namesRoute: true,
                      child: DefaultTextStyle.merge(
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                        child: title!,
                      ),
                    ),
                  ),
                if (content != null)
                  Flexible(
                    child: scrollable
                        ? SingleChildScrollView(child: content!)
                        : content!,
                  ),
                if (actions.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 18),
                    child: OverflowBar(
                      alignment: MainAxisAlignment.end,
                      spacing: 8,
                      overflowSpacing: 8,
                      children: actions,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
