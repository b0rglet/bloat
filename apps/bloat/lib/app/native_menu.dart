import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:glass/glass.dart';

sealed class BloatMenuEntry<T> {
  const BloatMenuEntry();
}

class BloatMenuItem<T> extends BloatMenuEntry<T> {
  const BloatMenuItem({this.value, required this.child, this.enabled = true});
  final T? value;
  final Widget child;
  final bool enabled;
}

class BloatMenuDivider<T> extends BloatMenuEntry<T> {
  const BloatMenuDivider();
}

Future<T?> showBloatMenu<T>({
  required BuildContext context,
  required Offset position,
  required List<BloatMenuEntry<T>> items,
}) {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final anchor = overlay.globalToLocal(position);
  return Navigator.of(context).push<T>(_MenuRoute<T>(anchor, items));
}

class _MenuRoute<T> extends PopupRoute<T> {
  _MenuRoute(this.anchor, this.items);
  final Offset anchor;
  final List<BloatMenuEntry<T>> items;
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
    delegate: _MenuPosition(anchor),
    child: _MenuBody<T>(items: items),
  );
}

class _MenuPosition extends SingleChildLayoutDelegate {
  _MenuPosition(this.anchor);
  final Offset anchor;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) => BoxConstraints(
    minWidth: math.min(180, math.max(0, c.maxWidth - 16)),
    maxWidth: math.min(340, math.max(0, c.maxWidth - 16)),
    maxHeight: math.max(0, c.maxHeight - 16),
  );
  @override
  Offset getPositionForChild(Size size, Size child) => Offset(
    anchor.dx.clamp(8.0, math.max(8.0, size.width - child.width - 8)),
    anchor.dy.clamp(8.0, math.max(8.0, size.height - child.height - 8)),
  );
  @override
  bool shouldRelayout(_MenuPosition old) => old.anchor != anchor;
}

class _MenuBody<T> extends StatefulWidget {
  const _MenuBody({required this.items});
  final List<BloatMenuEntry<T>> items;
  @override
  State<_MenuBody<T>> createState() => _MenuBodyState<T>();
}

class _MenuBodyState<T> extends State<_MenuBody<T>> {
  late final _enabled = widget.items
      .whereType<BloatMenuItem<T>>()
      .where((e) => e.enabled)
      .toList();
  late final _nodes = [for (final _ in _enabled) FocusNode()];
  @override
  void dispose() {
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
        final next = key == LogicalKeyboardKey.arrowDown
            ? (index + 1) % _nodes.length
            : key == LogicalKeyboardKey.arrowUp
            ? (index - 1) % _nodes.length
            : key == LogicalKeyboardKey.home
            ? 0
            : key == LogicalKeyboardKey.end
            ? _nodes.length - 1
            : null;
        if (next == null) return KeyEventResult.ignored;
        _nodes[next].requestFocus();
        final target = _nodes[next].context;
        if (target != null) {
          unawaited(
            Scrollable.ensureVisible(
              target,
              duration: Duration.zero,
              alignmentPolicy: next >= index
                  ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
                  : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
            ),
          );
        }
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
                  BloatMenuItem<T>() => GlassButton(
                    style: GlassButtonStyle.plain,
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
                        child: entry.child,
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
    return widget.tooltip == null
        ? button
        : GlassTooltip(message: widget.tooltip!, child: button);
  }
}
