part of 'settings_panel.dart';

extension on SettingsSection {
  String get label => switch (this) {
    SettingsSection.appearance => 'Appearance',
    SettingsSection.accounts => 'Accounts',
    SettingsSection.experimental => 'Experimental',
  };

  IconData get icon => switch (this) {
    SettingsSection.appearance => CupertinoIcons.paintbrush,
    SettingsSection.accounts => CupertinoIcons.person_crop_circle,
    SettingsSection.experimental => CupertinoIcons.lab_flask,
  };
}

class _MobileSettingsWorkspace extends StatefulWidget {
  const _MobileSettingsWorkspace({
    required this.section,
    required this.openSection,
    required this.busy,
    required this.onSection,
    required this.onBack,
    required this.onDestination,
    required this.detail,
  });
  final SettingsSection section;
  final bool openSection, busy;
  final ValueChanged<SettingsSection> onSection;
  final VoidCallback onBack;
  final ValueChanged<MobileDestination> onDestination;
  final Widget detail;
  @override
  State<_MobileSettingsWorkspace> createState() =>
      _MobileSettingsWorkspaceState();
}

class _MobileSettingsWorkspaceState extends State<_MobileSettingsWorkspace> {
  final _phone = GlobalKey<NavigatorState>();
  var _detail = GlobalKey();
  bool _split = false;
  late bool _open = widget.openSection;

  void _select(SettingsSection section) {
    if (widget.busy) return;
    widget.onSection(section);
    setState(() {
      if (!_open && !_split) _detail = GlobalKey();
      _open = true;
    });
  }

  void _toIndex() {
    if (!_open || !mounted) return;
    setState(() => _open = false);
    widget.onSection(SettingsSection.appearance);
  }

  Widget _heading(String title, {VoidCallback? back}) => Row(
    children: [
      if (back != null) ...[
        MobileToolbarButton(
          icon: CupertinoIcons.chevron_back,
          label: 'Back',
          onPressed: back,
        ),
        const SizedBox(width: 12),
      ],
      Expanded(
        child: Semantics(
          header: true,
          child: Text(title, style: BloatTheme.of(context).text.largeHeading),
        ),
      ),
    ],
  );

  Widget _index({required bool split, VoidCallback? back}) {
    final colors = BloatTheme.of(context).colors;
    return ColoredBox(
      color: colors.background,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _heading('Settings', back: back),
          const SizedBox(height: 18),
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: ColoredBox(
              color: colors.surface,
              child: Column(
                children: [
                  for (final (index, section)
                      in SettingsSection.values.indexed) ...[
                    if (index > 0)
                      const Padding(
                        padding: EdgeInsetsDirectional.only(start: 52),
                        child: BloatDivider(height: .5),
                      ),
                    Semantics(
                      selected: split && section == widget.section,
                      child: CupertinoListTile(
                        key: ValueKey('mobile-settings-${section.name}'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 4,
                        ),
                        backgroundColor: split && section == widget.section
                            ? colors.selection
                            : CupertinoColors.transparent,
                        leading: Icon(
                          section.icon,
                          color: colors.accent,
                          size: 20,
                        ),
                        title: Text(
                          section.label,
                          style: TextStyle(color: colors.text, fontSize: 16),
                        ),
                        trailing: split
                            ? null
                            : const CupertinoListTileChevron(),
                        onTap: widget.busy ? null : () => _select(section),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => MobileViewport(
    navigation: true,
    detailOpen: _open,
    builder: (context, layout) {
      final split = _split = layout.detail != null;
      final sideBack = layout.hasSideBar;
      void back() {
        if (widget.busy) return;
        if (split || !_open) {
          widget.onBack();
        } else {
          _phone.currentState?.maybePop();
        }
      }

      final index = _index(
        split: split,
        back: sideBack || widget.busy ? null : back,
      );
      final detail = KeyedSubtree(
        key: _detail,
        child: ColoredBox(
          color: BloatTheme.of(context).colors.background,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _heading(
                  widget.section.label,
                  back: split || sideBack || widget.busy ? null : back,
                ),
                const SizedBox(height: 18),
                Expanded(
                  child: DefaultTextStyle.merge(
                    style: const TextStyle(fontSize: 16),
                    child: widget.detail,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      return Stack(
        children: [
          if (split) ...[
            Positioned.fromRect(rect: layout.primary, child: index),
            Positioned.fromRect(
              rect: layout.detail!,
              child: Listener(
                onPointerDown: (_) {
                  if (!_open) setState(() => _open = true);
                },
                child: detail,
              ),
            ),
          ] else
            Positioned.fromRect(
              rect: layout.primary,
              child: NavigatorPopHandler<Object?>(
                enabled: _open,
                onPopWithResult: (_) => _phone.currentState?.maybePop(),
                child: Navigator(
                  key: _phone,
                  pages: [
                    CupertinoPage<void>(
                      key: const ValueKey('settings-index'),
                      child: index,
                    ),
                    if (_open)
                      CupertinoPage<void>(
                        key: ObjectKey(_detail),
                        child: PopScope(canPop: !widget.busy, child: detail),
                      ),
                  ],
                  onDidRemovePage: (page) {
                    if (page.key == ObjectKey(_detail)) {
                      _toIndex();
                    }
                  },
                ),
              ),
            ),
          if (layout.bar case final bar?)
            Positioned.fromRect(
              rect: bar,
              child: MobileSideNavigation(
                axis: layout.barAxis,
                onLeft: bar.right <= layout.primary.left,
                selected: MobileDestination.settings,
                onSelected: widget.busy
                    ? null
                    : (item) {
                        if (item != MobileDestination.settings) {
                          widget.onDestination(item);
                        }
                      },
                actions: [
                  if (sideBack)
                    (
                      label: 'Back',
                      icon: CupertinoIcons.chevron_back,
                      onPressed: back,
                    ),
                ],
              ),
            ),
        ],
      );
    },
  );
}
