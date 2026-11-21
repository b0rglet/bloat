import 'package:cupertino_ui/cupertino_ui.dart';

import 'glass_button.dart';
import 'glass_surface.dart';
import 'glass_theme.dart';

@immutable
class GlassNavigationItem {
  const GlassNavigationItem({required this.icon, required this.label});
  final IconData icon;
  final String label;
}

/// A floating navigation bar. Labels remain visible at larger text scales.
class GlassNavigationBar extends StatelessWidget {
  const GlassNavigationBar({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
    this.material = GlassMaterial.regular,
  });
  final List<GlassNavigationItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final GlassMaterial material;

  @override
  Widget build(BuildContext context) {
    assert(items.length >= 2);
    assert(selectedIndex >= 0 && selectedIndex < items.length);
    final theme = GlassTheme.of(context);
    return GlassSurface(
      material: material,
      padding: const EdgeInsets.all(6),
      borderRadius: BorderRadius.circular(30),
      child: IntrinsicWidth(
        child: IntrinsicHeight(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++)
                Expanded(
                  child: Semantics(
                    selected: selectedIndex == i,
                    child: GlassButton(
                      onPressed: () {
                        if (i != selectedIndex) onSelected(i);
                      },
                      style: selectedIndex == i
                          ? GlassButtonStyle.tinted
                          : GlassButtonStyle.plain,
                      borderRadius: BorderRadius.circular(24),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            items[i].icon,
                            color: selectedIndex == i
                                ? theme.accent
                                : theme.secondaryForeground,
                          ),
                          const SizedBox(height: 5),
                          Text(
                            items[i].label,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 11,
                              color: selectedIndex == i
                                  ? theme.foreground
                                  : theme.secondaryForeground,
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
}

/// Groups controls on one glass plane, avoiding a blur on every item.
class GlassToolbar extends StatelessWidget {
  const GlassToolbar({
    super.key,
    required this.children,
    this.padding = const EdgeInsets.all(6),
    this.spacing = 8,
    this.material = GlassMaterial.regular,
  });
  final List<Widget> children;
  final EdgeInsetsGeometry padding;
  final double spacing;
  final GlassMaterial material;

  @override
  Widget build(BuildContext context) => GlassSurface(
    material: material,
    borderRadius: BorderRadius.circular(
      GlassTheme.platformOf(context) == TargetPlatform.macOS ? 12 : 100,
    ),
    padding: padding,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) SizedBox(width: spacing),
          children[i],
        ],
      ],
    ),
  );
}
