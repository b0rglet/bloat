import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import 'native_widgets.dart';

/// A solid preference group. The enclosing window owns any glass treatment.
class BloatSettingsGroup extends StatelessWidget {
  const BloatSettingsGroup({
    super.key,
    required this.title,
    required this.children,
    this.footer,
  });
  final String title;
  final List<Widget> children;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final mobile = defaultTargetPlatform == TargetPlatform.iOS;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    return Padding(
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 12, bottom: 8),
            child: Text(
              title,
              style: mobile
                  ? theme.text.small.copyWith(fontSize: 13)
                  : theme.text.title,
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.colors.surface,
              borderRadius: BorderRadius.circular(mobile ? 14 : 10),
              border: mobile && !highContrast
                  ? null
                  : Border.all(
                      color: highContrast
                          ? theme.colors.text
                          : theme.colors.border.withValues(alpha: .6),
                      width: highContrast ? 1 : .5,
                    ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, child) in children.indexed) ...[
                  if (index > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Container(
                        height: .5,
                        color: theme.colors.border.withValues(alpha: .5),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: mobile ? 16 : 12,
                      vertical: mobile ? 4 : 10,
                    ),
                    child: mobile
                        ? ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 44),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [child],
                            ),
                          )
                        : child,
                  ),
                ],
              ],
            ),
          ),
          if (footer != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: DefaultTextStyle.merge(
                style: theme.text.small,
                child: footer!,
              ),
            ),
        ],
      ),
    );
  }
}

/// Labels and their controls share a row where space permits; larger text and
/// narrow windows get a full-width control beneath its label.
class BloatSettingsRow extends StatelessWidget {
  const BloatSettingsRow({
    super.key,
    required this.label,
    required this.control,
    this.subtitle,
    this.controlWidth = 280,
  });
  final String label;
  final Widget control;
  final Widget? subtitle;
  final double controlWidth;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final description = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label),
          if (subtitle != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: DefaultTextStyle.merge(
                style: BloatTheme.of(context).text.small,
                child: subtitle!,
              ),
            ),
        ],
      );
      final compactSwitch =
          defaultTargetPlatform == TargetPlatform.iOS && controlWidth <= 72;
      final stacked =
          constraints.maxWidth < (compactSwitch ? 240 : 460) ||
          MediaQuery.textScalerOf(context).scale(13) > 18;
      // Keep the same widget parents across a resize: a field's focus, editing
      // selection and IME composition belong to its state, not its arrangement.
      return Flex(
        direction: stacked ? Axis.vertical : Axis.horizontal,
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: stacked
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          Flexible(fit: FlexFit.loose, child: description),
          SizedBox(width: stacked ? 0 : 20, height: stacked ? 8 : 0),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: stacked ? constraints.maxWidth : controlWidth,
            ),
            child: control,
          ),
        ],
      );
    },
  );
}
