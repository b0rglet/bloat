import 'package:flutter/gestures.dart' show DragStartBehavior;

import '../../app/native_widgets.dart';
import '../../core/account_navigation.dart';
import '../../core/models.dart';
import 'space_avatar.dart';

List<AccountRoomEntry> _spaces(AccountNavigation navigation) => [
  for (final account in navigation.accounts)
    for (final room in account.controller?.joinedSpaces ?? const <ChatRoom>[])
      AccountRoomEntry(account, room),
];

String _initials(String name) {
  final initials = name
      .trim()
      .split(RegExp(r'\s+'))
      .where((part) => part.isNotEmpty)
      .take(2)
      .map((part) => part.characters.first)
      .join()
      .toUpperCase();
  return initials.isEmpty ? '#' : initials;
}

/// The title opens the phone drawer or anchors the named Space choices.
class MobileSpacesTitle extends StatelessWidget {
  const MobileSpacesTitle({
    super.key,
    required this.navigation,
    required this.title,
    required this.paneHeight,
    this.railMenu,
    this.openDrawer,
  });

  final AccountNavigation navigation;
  final String title;
  final double paneHeight;
  final MenuController? railMenu;
  final VoidCallback? openDrawer;

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final spaces = _spaces(navigation);
    final heading = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.text.largeHeading,
    );
    if (spaces.isEmpty) return heading;
    final seen = <String>{}, duplicates = <String>{};
    for (final entry in spaces) {
      if (!seen.add(entry.room.name)) duplicates.add(entry.room.name);
    }

    Widget item(AccountRoomEntry? entry) {
      final room = entry?.room;
      final ref = entry == null
          ? null
          : (accountId: entry.account.id, spaceId: entry.room.id);
      final selected = navigation.selectedSpace == ref;
      final label = room?.name ?? 'All conversations';
      return CupertinoMenuItem(
        key: ValueKey(('mobile-space', ref)),
        constraints: const BoxConstraints(minHeight: 44),
        leading: ExcludeSemantics(
          child: Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: theme.colors.mutedSurface,
              borderRadius: BorderRadius.circular(8),
            ),
            child: entry == null
                ? const Icon(CupertinoIcons.square_grid_2x2, size: 17)
                : spaceIcon(
                    entry.account.controller!,
                    entry.room,
                    placeholder: Text(
                      _initials(label),
                      style: theme.text.small,
                    ),
                  ),
          ),
        ),
        trailing: selected
            ? Icon(
                CupertinoIcons.check_mark,
                size: 17,
                color: theme.colors.accent,
              )
            : null,
        subtitle: entry != null && duplicates.contains(label)
            ? Text(entry.account.userId)
            : null,
        onPressed: () => navigation.selectSpace(ref),
        child: Semantics(selected: selected, child: Text(label)),
      );
    }

    void toggle(MenuController menu) {
      if (menu.isOpen) {
        menu.close();
      } else {
        FocusManager.instance.primaryFocus?.unfocus();
        menu.open();
      }
    }

    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: CupertinoMenuAnchor(
        controller: railMenu,
        consumeOutsideTaps: true,
        constrainCrossAxis: true,
        constraints: BoxConstraints(
          maxWidth: MediaQuery.textScalerOf(context)
              .scale(250)
              .clamp(250.0, 340.0),
          maxHeight: (paneHeight * .65).clamp(0.0, 380.0),
        ),
        menuChildren: [
          item(null),
          const CupertinoMenuDivider(),
          for (final entry in spaces) item(entry),
        ],
        builder: (context, menu, _) => railMenu != null && openDrawer == null
            ? heading
            : Semantics(
                label:
                    'Choose a Space, ${navigation.selectedSpace == null ? 'All conversations' : title}',
                excludeSemantics: true,
                button: true,
                onTap: openDrawer ?? () => toggle(menu),
                expanded: menu.isOpen,
                child: CupertinoButton(
                  key: const ValueKey('mobile-spaces'),
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(44, 44),
                  onPressed: openDrawer ?? () => toggle(menu),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: heading),
                      const SizedBox(width: 6),
                      Icon(
                        CupertinoIcons.chevron_down,
                        size: 16,
                        color: theme.colors.secondaryText,
                      ),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

/// A compact Chats page reveals the same rail as the split workspace.
class PhoneSpacesDrawer extends StatefulWidget {
  const PhoneSpacesDrawer({
    super.key,
    required this.navigation,
    required this.enabled,
    required this.paneTop,
    required this.leftInset,
    required this.onShowNames,
    required this.rooms,
  });

  final AccountNavigation navigation;
  final bool enabled;
  final double paneTop, leftInset;
  final VoidCallback onShowNames;
  final Widget Function(VoidCallback open) rooms;

  @override
  State<PhoneSpacesDrawer> createState() => _PhoneSpacesDrawerState();
}

class _PhoneSpacesDrawerState extends State<PhoneSpacesDrawer>
    with SingleTickerProviderStateMixin {
  late final _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );
  bool? _dragStartedOpen;

  void _settle(bool open) {
    if (open) FocusManager.instance.primaryFocus?.unfocus();
    final target = open ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context)) {
      _reveal.value = target;
    } else {
      _reveal.animateTo(target, curve: Curves.easeOutCubic);
    }
  }

  @override
  void didUpdateWidget(PhoneSpacesDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && oldWidget.enabled) {
      _dragStartedOpen = null;
      _reveal.reset();
    }
  }

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rail = MobileSpacesColumn(
      navigation: widget.navigation,
      paneTop: widget.paneTop,
      onSelected: () => _settle(false),
      onShowNames: () {
        _reveal.reset();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.enabled) widget.onShowNames();
        });
      },
    );
    return AnimatedBuilder(
      animation: _reveal,
      child: widget.rooms(() => _settle(true)),
      builder: (context, rooms) {
        final visible = _reveal.value > 0;
        return Stack(
          fit: StackFit.expand,
          children: [
            Padding(
              padding: EdgeInsets.only(left: widget.leftInset),
              child: Row(
                textDirection: TextDirection.ltr,
                children: [
                  if (visible)
                    SizeTransition(
                      axis: Axis.horizontal,
                      alignment: Alignment.centerRight,
                      sizeFactor: _reveal,
                      child: rail,
                    ),
                  Expanded(
                    key: const ValueKey('phone-chats-content'),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        ExcludeFocus(
                          excluding: visible,
                          child: ExcludeSemantics(
                            excluding: visible,
                            child: rooms,
                          ),
                        ),
                        if (visible)
                          Semantics(
                            label: 'Close Spaces',
                            button: true,
                            child: GestureDetector(
                              onTap: () => _settle(false),
                              child: ColoredBox(
                                color: CupertinoColors.black.withValues(
                                  alpha: .12 * _reveal.value,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (widget.enabled)
              // A translucent detector with no child lets taps and vertical
              // scrolling reach the list, even when they start at the edge.
              Positioned(
                left: 0,
                right: visible ? 0 : null,
                width: visible ? null : widget.leftInset + 20,
                top: 0,
                bottom: 0,
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  excludeFromSemantics: true,
                  dragStartBehavior: DragStartBehavior.down,
                  onHorizontalDragStart: (_) {
                    _dragStartedOpen = _reveal.value >= .5;
                    _reveal.stop();
                    FocusManager.instance.primaryFocus?.unfocus();
                  },
                  onHorizontalDragUpdate: (drag) {
                    _reveal.value += drag.delta.dx / MobileSpacesColumn.width;
                  },
                  onHorizontalDragEnd: (drag) {
                    _dragStartedOpen = null;
                    final speed = drag.primaryVelocity ?? 0;
                    _settle(
                      speed.abs() >= 300 ? speed > 0 : _reveal.value >= .5,
                    );
                  },
                  onHorizontalDragCancel: () {
                    if (_dragStartedOpen case final open?) _settle(open);
                    _dragStartedOpen = null;
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}

/// A filter within the Chats pane. Selecting a Space keeps its neighbour's
/// conversation and scroll position intact.
class MobileSpacesColumn extends StatelessWidget {
  const MobileSpacesColumn({
    super.key,
    required this.navigation,
    required this.paneTop,
    required this.onShowNames,
    this.onSelected,
  });
  final AccountNavigation navigation;
  final double paneTop;
  final VoidCallback onShowNames;
  final VoidCallback? onSelected;
  static const double width = 54;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: navigation,
    builder: (context, _) {
      final spaces = _spaces(navigation);
      if (spaces.isEmpty) return const SizedBox.shrink();
      final theme = BloatTheme.of(context);
      final colors = theme.colors;
      Widget choice(AccountRoomEntry? entry) {
        final room = entry?.room;
        final ref = entry == null
            ? null
            : (accountId: entry.account.id, spaceId: entry.room.id);
        final selected = navigation.selectedSpace == ref;
        final name = room?.name ?? 'All conversations';
        final label = entry != null && navigation.multiple
            ? '$name, ${entry.account.userId}'
            : name;
        return Semantics(
          container: true,
          label: label,
          selected: selected,
          child: GlassTooltip(
            message: label,
            excludeFromSemantics: true,
            child: CupertinoButton(
              key: ValueKey(('space-column', ref)),
              padding: EdgeInsets.zero,
              onPressed: () {
                navigation.selectSpace(ref);
                onSelected?.call();
              },
              onLongPress: onShowNames,
              child: ExcludeSemantics(
                child: Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    color: selected ? colors.selection : colors.mutedSurface,
                    border: selected
                        ? Border.all(color: colors.accent, width: 2)
                        : null,
                  ),
                  child: entry == null
                      ? Icon(
                          CupertinoIcons.square_grid_2x2,
                          size: 19,
                          color: selected ? colors.accent : colors.text,
                        )
                      : spaceIcon(
                          entry.account.controller!,
                          entry.room,
                          placeholder: Text(
                            _initials(name),
                            style: theme.text.title.copyWith(fontSize: 14),
                          ),
                        ),
                ),
              ),
            ),
          ),
        );
      }

      return Container(
        key: const ValueKey('mobile-spaces-column'),
        width: width,
        decoration: BoxDecoration(
          border: Border(
            right: BorderSide(
              color: colors.border.withValues(alpha: .5),
              width: .5,
            ),
          ),
        ),
        // A split pane can start at the rounded physical corner or below
        // an existing system inset. Include the clearance only once.
        padding: EdgeInsets.only(top: (28 - paneTop).clamp(10.0, 28.0)),
        child: Column(
          children: [
            choice(null),
            Container(
              width: 22,
              height: .5,
              margin: const EdgeInsets.symmetric(vertical: 5),
              color: colors.border,
            ),
            Expanded(
              child: ListView.builder(
                key: const PageStorageKey('mobile-spaces-avatar-list'),
                padding: EdgeInsets.zero,
                itemCount: spaces.length,
                itemBuilder: (_, index) => choice(spaces[index]),
              ),
            ),
          ],
        ),
      );
    },
  );
}
