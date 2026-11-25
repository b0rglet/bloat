import 'package:glass/glass.dart';

import 'native_widgets.dart';

/// The presenting route provides the safe bounds of the originating pane.
class MobileSheetSurface extends StatelessWidget {
  const MobileSheetSurface({
    super.key,
    required this.child,
    this.width = 480,
    this.height,
    this.material = GlassMaterial.regular,
  });
  final Widget child;
  final double width;
  final double? height;
  final GlassMaterial material;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(8),
    child: LayoutBuilder(
      builder: (context, bounds) {
        final fillsPane = height != null && height! >= bounds.maxHeight * .9;
        final shape = BorderRadius.circular(28);
        final content = SizedBox(width: width, height: height, child: child);
        return Dismissible(
          key: const ValueKey('mobile-sheet-dismiss'),
          direction: DismissDirection.down,
          resizeDuration: null,
          onDismissed: (_) {
            if (ModalRoute.of(context)?.isCurrent == true) {
              Navigator.pop(context);
            }
          },
          // A resizing sheet can change material while the user is typing.
          // Keep the editor and scroll view mounted across that transition.
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: fillsPane
                    ? DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: shape,
                          color: BloatTheme.of(context).colors.surface,
                          border: Border.all(
                            color: BloatTheme.of(context).colors.border,
                          ),
                        ),
                      )
                    : GlassSurface(
                        material: material,
                        borderRadius: shape,
                        child: const SizedBox.expand(),
                      ),
              ),
              ClipRRect(borderRadius: shape, child: content),
            ],
          ),
        );
      },
    ),
  );
}

/// The close target stays separate from a sheet's title or query.
class MobileSheetHeader extends StatelessWidget {
  const MobileSheetHeader({
    super.key,
    required this.child,
    this.closeLabel = 'Cancel',
    this.closeAtEnd = false,
  });
  final Widget child;
  final String closeLabel;
  final bool closeAtEnd;

  @override
  Widget build(BuildContext context) {
    final close = Semantics(
      container: true,
      child: CupertinoButton(
        minimumSize: const Size.square(44),
        padding: EdgeInsets.zero,
        onPressed: () => Navigator.pop(context),
        child: Icon(
          CupertinoIcons.xmark_circle_fill,
          size: 25,
          color: BloatTheme.of(context).colors.secondaryText,
          semanticLabel: closeLabel,
        ),
      ),
    );
    return Row(
      children: [
        if (!closeAtEnd) ...[close, const SizedBox(width: 4)],
        Expanded(child: child),
        if (closeAtEnd) ...[const SizedBox(width: 4), close],
      ],
    );
  }
}

class MobileChoiceSheet extends StatelessWidget {
  const MobileChoiceSheet({
    super.key,
    required this.title,
    this.message,
    required this.actions,
  });
  final String title;
  final String? message;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return MobileSheetSurface(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MobileSheetHeader(
              child: Padding(
                padding: const EdgeInsetsDirectional.only(end: 44),
                child: Semantics(
                  container: true,
                  header: true,
                  namesRoute: true,
                  child: Text(
                    title,
                    textAlign: TextAlign.center,
                    style: theme.text.title.copyWith(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (message != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 2, 6, 8),
                        child: Text(
                          message!,
                          textAlign: TextAlign.center,
                          style: theme.text.small.copyWith(
                            color: theme.colors.secondaryText,
                          ),
                        ),
                      ),
                    ...actions,
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MobileSheetAction extends StatelessWidget {
  const MobileSheetAction(
    this.label, {
    super.key,
    required this.onPressed,
    this.icon,
    this.selected,
  });
  final String label;
  final VoidCallback onPressed;
  final IconData? icon;
  final bool? selected;

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    return Semantics(
      container: true,
      selected: selected,
      child: CupertinoButton(
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        onPressed: onPressed,
        child: Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 20, color: theme.colors.secondaryText),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Text(
                label,
                style: theme.text.body.copyWith(
                  fontSize: 16,
                  color: theme.colors.text,
                ),
              ),
            ),
            if (selected == true)
              Icon(
                CupertinoIcons.check_mark,
                size: 19,
                color: theme.colors.accent,
              ),
          ],
        ),
      ),
    );
  }
}
