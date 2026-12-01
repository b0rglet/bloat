import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:glass/glass.dart';

sealed class BloatMenuEntry<T> {
  const BloatMenuEntry();
}

class BloatMenuItem<T> extends BloatMenuEntry<T> {
  const BloatMenuItem({
    this.value,
    required this.child,
    this.enabled = true,
    this.searchLabel,
  });
  final T? value;
  final Widget child;
  final bool enabled;

  /// Type-to-select label for composed children. Plain Text is read directly.
  final String? searchLabel;
}

class BloatMenuDivider<T> extends BloatMenuEntry<T> {
  const BloatMenuDivider();
}

class BloatMenuIcon<T> extends BloatMenuItem<T> {
  const BloatMenuIcon({
    required super.value,
    required super.child,
    required this.label,
    this.toggled,
  }) : super(searchLabel: label);

  final String label;
  final bool? toggled;
}

class BloatMenuIconRow<T> extends BloatMenuEntry<T> {
  const BloatMenuIconRow(this.items, {this.columns});
  final List<BloatMenuIcon<T>> items;

  /// Rows with the same count share their columns' widths, so a short last
  /// row lines up under the one above. By default each row fills its width.
  final int? columns;
}

/// Desktop context-menu activation for a focusable child.
class BloatContextMenuRegion extends StatelessWidget {
  const BloatContextMenuRegion({
    super.key,
    required this.onOpen,
    required this.child,
  });
  final ValueChanged<Offset> onOpen;
  final Widget child;

  static Offset anchor(BuildContext context) {
    final box = context.findRenderObject()! as RenderBox;
    return box.localToGlobal(Offset(0, box.size.height));
  }

  @override
  Widget build(BuildContext context) {
    void open() => onOpen(anchor(context));
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f10, shift: true): open,
        const SingleActivator(LogicalKeyboardKey.contextMenu): open,
      },
      child: GestureDetector(
        onSecondaryTapUp: (details) => onOpen(details.globalPosition),
        child: child,
      ),
    );
  }
}

Future<T?> showBloatMenu<T>({
  required BuildContext context,
  required Offset position,
  required List<BloatMenuEntry<T>> items,
  double maxWidth = 340,
}) {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final anchor = overlay.globalToLocal(position);
  return Navigator.of(context).push<T>(_MenuRoute<T>(anchor, items, maxWidth));
}

class _MenuRoute<T> extends PopupRoute<T> {
  _MenuRoute(this.anchor, this.items, this.maxWidth);
  final Offset anchor;
  final List<BloatMenuEntry<T>> items;
  final double maxWidth;
  @override
  Color? get barrierColor => null;
  @override
  bool get barrierDismissible => true;
  @override
  String get barrierLabel => 'Dismiss menu';
  @override
  Duration get transitionDuration => Duration.zero;
  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> a,
    Animation<double> b,
  ) => CustomSingleChildLayout(
    delegate: _MenuPosition(anchor, maxWidth),
    child: _MenuBody<T>(items: items),
  );
}

class _MenuPosition extends SingleChildLayoutDelegate {
  _MenuPosition(this.anchor, this.maxWidth);
  final Offset anchor;
  final double maxWidth;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) => BoxConstraints(
    minWidth: math.min(math.min(180, maxWidth), math.max(0, c.maxWidth - 16)),
    maxWidth: math.min(maxWidth, math.max(0, c.maxWidth - 16)),
    maxHeight: math.max(0, c.maxHeight - 16),
  );
  @override
  Offset getPositionForChild(Size size, Size child) => Offset(
    anchor.dx.clamp(8.0, math.max(8.0, size.width - child.width - 8)),
    anchor.dy.clamp(8.0, math.max(8.0, size.height - child.height - 8)),
  );
  @override
  bool shouldRelayout(_MenuPosition old) =>
      old.anchor != anchor || old.maxWidth != maxWidth;
}

class _MenuBody<T> extends StatefulWidget {
  const _MenuBody({required this.items});
  final List<BloatMenuEntry<T>> items;
  @override
  State<_MenuBody<T>> createState() => _MenuBodyState<T>();
}

class _MenuBodyState<T> extends State<_MenuBody<T>> {
  late final _rows = <List<BloatMenuItem<T>>>[
    for (final entry in widget.items)
      if (entry is BloatMenuItem<T> && entry.enabled)
        [entry]
      else if (entry is BloatMenuIconRow<T> && entry.items.isNotEmpty)
        entry.items,
  ];
  late final _enabled = _rows.expand((row) => row).toList();
  late final _nodes = [for (final _ in _enabled) FocusNode()];
  String _prefix = '';
  Timer? _prefixReset;

  void _clearPrefix() {
    _prefixReset?.cancel();
    _prefixReset = null;
    _prefix = '';
  }

  void _select(int next, int previous) {
    _nodes[next].requestFocus();
    final target = _nodes[next].context;
    if (target != null) {
      unawaited(
        Scrollable.ensureVisible(
          target,
          duration: Duration.zero,
          alignmentPolicy: next >= previous
              ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
              : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ),
      );
    }
  }

  String _label(BloatMenuItem<T> item) =>
      (item.searchLabel ??
              switch (item.child) {
                Text(:final data, :final textSpan) =>
                  data ?? textSpan?.toPlainText(),
                _ => null,
              } ??
              '')
          .trimLeft()
          .toLowerCase();

  int? _arrowTarget(LogicalKeyboardKey key, int index) {
    if (key == LogicalKeyboardKey.home) return 0;
    if (key == LogicalKeyboardKey.end) return _enabled.length - 1;
    final current = index < 0 ? null : _enabled[index];
    final row = _rows.indexWhere((items) => items.contains(current));
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowUp) {
      final down = key == LogicalKeyboardKey.arrowDown;
      final next = row < 0
          ? (down ? 0 : _rows.length - 1)
          : (row + (down ? 1 : -1)) % _rows.length;
      return _enabled.indexOf(_rows[next].first);
    }
    if (row < 0 || _rows[row].length == 1) return null;
    if (key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight) {
      return null;
    }
    final right = key == LogicalKeyboardKey.arrowRight;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final items = _rows[row];
    final column = items.indexOf(current!);
    return _enabled.indexOf(
      items[(column + (right != rtl ? 1 : -1)) % items.length],
    );
  }

  KeyEventResult _typeToSelect(KeyEvent event, int current) {
    final keyboard = HardwareKeyboard.instance;
    final character = event.character?.toLowerCase();
    if (keyboard.isMetaPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        character == null ||
        character.trim().isEmpty ||
        character.runes.any((rune) => rune < 32)) {
      return KeyEventResult.ignored;
    }
    final extended = _prefix + character;
    int match(String prefix, {required bool includeCurrent}) {
      final start = includeCurrent && current >= 0 ? current : current + 1;
      for (var offset = 0; offset < _enabled.length; offset++) {
        final index = (start + offset) % _enabled.length;
        if (_label(_enabled[index]).startsWith(prefix)) return index;
      }
      return -1;
    }

    var found = match(extended, includeCurrent: _prefix.isNotEmpty);
    _prefix = extended;
    if (found < 0) {
      // A repeated initial cycles matches; an unmatched prefix starts afresh.
      _prefix = character;
      found = match(character, includeCurrent: false);
    }
    _prefixReset?.cancel();
    _prefixReset = Timer(const Duration(seconds: 1), _clearPrefix);
    if (found >= 0) _select(found, current);
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _clearPrefix();
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    return Focus(
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
          return KeyEventResult.ignored;
        }
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          Navigator.pop(context);
          return KeyEventResult.handled;
        }
        if (_nodes.isEmpty) return KeyEventResult.ignored;
        final index = _nodes.indexWhere((n) => n.hasFocus);
        final key = event.logicalKey;
        final next = _arrowTarget(key, index);
        if (next == null) return _typeToSelect(event, index);
        _clearPrefix();
        _select(next, index);
        return KeyEventResult.handled;
      },
      child: GlassSurface(
        borderRadius: BorderRadius.circular(8),
        padding: const EdgeInsets.all(4),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final entry in widget.items)
                switch (entry) {
                  BloatMenuDivider<T>() => Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Container(height: .5, color: theme.palette.border),
                  ),
                  BloatMenuIconRow<T>() => Row(
                    children: [
                      for (final item in entry.items)
                        Expanded(child: _iconButton(item, theme)),
                      for (
                        var i = entry.items.length;
                        i < (entry.columns ?? 0);
                        i++
                      )
                        const Spacer(),
                    ],
                  ),
                  BloatMenuItem<T>() => MouseRegion(
                    onHover: (_) => _clearPrefix(),
                    child: GlassButton(
                      style: GlassButtonStyle.menu,
                      borderRadius: BorderRadius.circular(4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 6,
                      ),
                      size: GlassControlSize.small,
                      autofocus: entry.enabled && _enabled.indexOf(entry) == 0,
                      focusNode: entry.enabled
                          ? _nodes[_enabled.indexOf(entry)]
                          : null,
                      onPressed: entry.enabled
                          ? () => Navigator.pop(context, entry.value)
                          : null,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: DefaultTextStyle.merge(
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w400,
                          ),
                          textAlign: TextAlign.start,
                          child: entry.child,
                        ),
                      ),
                    ),
                  ),
                },
            ],
          ),
        ),
      ),
    );
  }

  Widget _iconButton(BloatMenuIcon<T> item, GlassThemeData theme) {
    final index = _enabled.indexOf(item);
    return GlassTooltip(
      message: item.label,
      excludeFromSemantics: true,
      child: Semantics(
        toggled: item.toggled,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: item.toggled == true
                ? theme.accent.withValues(alpha: .15)
                : null,
            border: item.toggled == true
                ? Border.all(color: theme.accent.withValues(alpha: .65))
                : null,
            borderRadius: BorderRadius.circular(4),
          ),
          child: MouseRegion(
            onHover: (_) => _clearPrefix(),
            child: GlassButton(
              style: GlassButtonStyle.menu,
              size: GlassControlSize.small,
              padding: const EdgeInsets.symmetric(vertical: 4),
              borderRadius: BorderRadius.circular(4),
              focusNode: _nodes[index],
              autofocus: index == 0,
              semanticLabel: item.label,
              onPressed: () => Navigator.pop(context, item.value),
              child: FittedBox(fit: BoxFit.scaleDown, child: item.child),
            ),
          ),
        ),
      ),
    );
  }
}

class BloatMenuButton<T> extends StatefulWidget {
  const BloatMenuButton({
    super.key,
    required this.itemBuilder,
    this.icon,
    this.child,
    this.tooltip,
    this.enabled = true,
    this.onSelected,
    this.onOpened,
    this.onCanceled,
  });
  final List<BloatMenuEntry<T>> Function(BuildContext) itemBuilder;
  final Widget? icon, child;
  final String? tooltip;
  final bool enabled;
  final ValueChanged<T>? onSelected;
  final VoidCallback? onOpened, onCanceled;
  @override
  State<BloatMenuButton<T>> createState() => _BloatMenuButtonState<T>();
}

class _BloatMenuButtonState<T> extends State<BloatMenuButton<T>> {
  final _anchor = GlobalKey();
  bool _open = false;
  Future<void> _show() async {
    if (_open) return;
    _open = true;
    final selected = widget.onSelected, cancelled = widget.onCanceled;
    var didSelect = false;
    try {
      widget.onOpened?.call();
      final box = _anchor.currentContext!.findRenderObject()! as RenderBox;
      final result = await showBloatMenu<T>(
        context: context,
        position: box.localToGlobal(Offset(0, box.size.height + 4)),
        items: widget.itemBuilder(context),
      );
      if (result != null && mounted) {
        didSelect = true;
        selected?.call(result);
      }
    } finally {
      _open = false;
      // Failed opening and disposal also balance the opener's visibility hold.
      if (!didSelect) cancelled?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final button = GlassButton(
      key: _anchor,
      onPressed: widget.enabled ? () => unawaited(_show()) : null,
      semanticLabel: widget.tooltip,
      style: GlassButtonStyle.plain,
      size: GlassControlSize.small,
      padding: const EdgeInsets.all(5),
      borderRadius: BorderRadius.circular(5),
      child: widget.child ?? widget.icon!,
    );
    // The button's semantic label already says this; a screen reader would
    // otherwise read the tooltip as well.
    return widget.tooltip == null
        ? button
        : GlassTooltip(
            message: widget.tooltip!,
            excludeFromSemantics: true,
            child: button,
          );
  }
}
