import 'dart:math' as math;

import 'package:glass/glass.dart' show GlassSurface, GlassMaterial;

import 'native_widgets.dart';
import 'mobile_layout.dart';

enum MobileDestination {
  chats('Chats', CupertinoIcons.chat_bubble_2_fill),
  account('Account', CupertinoIcons.person_crop_circle_fill),
  settings('Settings', CupertinoIcons.gear);

  const MobileDestination(this.label, this.icon);
  final String label;
  final IconData icon;
}

typedef MobileSideAction = ({
  String label,
  IconData icon,
  VoidCallback? onPressed,
});

/// The side-bar slot is already clipped to a continuous run clear of the
/// camera, fold and system controls. Keep actions and destinations in that run.
class MobileSideNavigation extends StatelessWidget {
  const MobileSideNavigation({
    super.key,
    required this.onLeft,
    required this.selected,
    required this.onSelected,
    this.axis = Axis.vertical,
    this.actions = const [],
  });

  final bool onLeft;
  final Axis axis;
  final MobileDestination selected;
  final ValueChanged<MobileDestination>? onSelected;
  final List<MobileSideAction> actions;

  static const double extent = MobileLayout.sideControlExtent;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final colors = BloatTheme.of(context).colors;
      VoidCallback? select(MobileDestination item) =>
          onSelected == null ? null : () => onSelected!(item);
      if (axis == Axis.horizontal) {
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: GlassSurface(
              borderRadius: BorderRadius.circular(32),
              child: Row(
                children: [
                  for (final item in MobileDestination.values)
                    Expanded(
                      child: Semantics(
                        selected: selected == item,
                        child: CupertinoButton(
                          key: ValueKey('mobile-tab-${item.label}'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 4,
                          ),
                          onPressed: select(item),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                item.icon,
                                size: 22,
                                color: selected == item
                                    ? colors.accent
                                    : colors.secondaryText,
                              ),
                              Text(
                                item.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: selected == item
                                      ? colors.accent
                                      : colors.secondaryText,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      }
      // The glass sits beside the pane. The entire strip at that height
      // accepts taps, including the margin towards the physical edge.
      final spare = math.max(0.0, constraints.maxWidth - extent);
      final inner = math.min(10.0, spare / 2);
      final inset = EdgeInsets.only(
        left: onLeft ? spare - inner : inner,
        right: onLeft ? inner : spare - inner,
      );
      Widget button(
        String label,
        IconData icon,
        VoidCallback? tap, {
        bool? selected,
      }) => Expanded(
        child: Semantics(
          selected: selected,
          child: CupertinoButton(
            key: ValueKey('mobile-tab-$label'),
            onPressed: tap,
            padding: EdgeInsets.zero,
            child: Padding(
              padding: inset.add(const EdgeInsets.all(3)),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: selected == true
                      ? colors.text.withValues(alpha: .12)
                      : null,
                  borderRadius: BorderRadius.circular(extent),
                ),
                child: Center(
                  child: Icon(
                    icon,
                    size: 23,
                    semanticLabel: label,
                    color: selected == true ? colors.accent : colors.text,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      Widget capsule(List<Widget> buttons) => SizedBox(
        height: extent * buttons.length,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Padding(
              padding: inset,
              child: const GlassSurface(
                borderRadius: BorderRadius.all(Radius.circular(extent)),
                child: SizedBox.expand(),
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: buttons,
            ),
          ],
        ),
      );
      final destinations = capsule([
        for (final item in MobileDestination.values)
          button(
            item.label,
            item.icon,
            select(item),
            selected: item == selected,
          ),
      ]);
      final scroll =
          constraints.maxHeight <
          MobileLayout.sideControlsHeight(actions.length);
      final controls = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, action) in actions.indexed) ...[
            if (index > 0)
              const SizedBox(height: MobileLayout.sideActionSpacing),
            capsule([button(action.label, action.icon, action.onPressed)]),
          ],
          if (!scroll)
            const Spacer()
          else if (actions.isNotEmpty)
            const SizedBox(height: MobileLayout.sideGroupSpacing),
          destinations,
        ],
      );
      return scroll ? SingleChildScrollView(child: controls) : controls;
    },
  );
}

/// Center the title over the timeline when possible. On compact screens give
/// it the unused space beside Back before truncating the room name.
class MobileConversationHeader extends StatelessWidget {
  const MobileConversationHeader({
    super.key,
    required this.title,
    this.back,
    this.actions = const [],
  });
  final Widget title;
  final MobileToolbarButton? back;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    const extent = MobileToolbarButton.extent;
    final leading = back == null ? 0.0 : extent;
    final trailing = extent * actions.length;
    final wider = math.max(leading, trailing);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Keep three button widths for the title, its padding and info
          // icon before reserving empty space to balance the two ends.
          final balance = math.min(
            wider,
            constraints.maxWidth - wider - 3 * extent,
          );
          return Row(
            children: [
              SizedBox(
                width: math.max(leading, balance),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: back,
                ),
              ),
              Expanded(child: Center(child: title)),
              SizedBox(
                width: math.max(trailing, balance),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: actions,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// A bounded title capsule leaves the spaces between toolbar controls clear.
class MobileGlassTitle extends StatelessWidget {
  const MobileGlassTitle({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      GlassSurface(material: GlassMaterial.clear, shadow: false, child: child);
}

class MobileToolbarButton extends StatelessWidget {
  const MobileToolbarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.selected,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool? selected;
  static const extent = 44.0;
  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    label: label,
    selected: selected,
    child: GlassSurface(
      material: GlassMaterial.clear,
      shadow: false,
      borderRadius: BorderRadius.circular(24),
      child: CupertinoButton(
        padding: EdgeInsets.zero,
        minimumSize: const Size.square(extent),
        onPressed: onPressed,
        child: Icon(
          icon,
          size: 21,
          color: selected == true
              ? BloatTheme.of(context).colors.accent
              : BloatTheme.of(context).colors.text,
        ),
      ),
    ),
  );
}
