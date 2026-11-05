import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

import 'glass_button.dart';
import 'glass_surface.dart';
import 'glass_theme.dart';

/// A compact, single-selection control with equal-width segments.
///
/// Tab enters on the selected segment; arrows move focus and selection within
/// the group, and Home/End select its first/last option. Horizontal keys follow
/// the reading direction. Tab leaves the group in one step.
class GlassSegmentedControl<T extends Object> extends StatefulWidget {
  const GlassSegmentedControl({
    super.key,
    required this.segments,
    required this.selected,
    required this.onChanged,
    this.semanticLabel,
  });
  final Map<T, Widget> segments;
  final T selected;
  final ValueChanged<T>? onChanged;
  final String? semanticLabel;

  @override
  State<GlassSegmentedControl<T>> createState() =>
      _GlassSegmentedControlState<T>();
}

class _GlassSegmentedControlState<T extends Object>
    extends State<GlassSegmentedControl<T>> {
  final _focusNodes = <T, FocusNode>{};

  @override
  void dispose() {
    for (final node in _focusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(GlassSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hadFocus = _focusNodes.values.any((node) => node.hasFocus);
    for (final key in _focusNodes.keys.toList()) {
      if (!widget.segments.containsKey(key)) {
        _focusNodes.remove(key)!.dispose();
      }
    }
    // The selected item can change outside a pointer/key callback, or the
    // focused option can disappear as choices are updated. Keep focus in the
    // group only when it was already there; never take it from another control.
    if (hadFocus && widget.onChanged != null) {
      _focusNodes.putIfAbsent(widget.selected, FocusNode.new).requestFocus();
    }
  }

  void _select(T key) {
    _focusNodes[key]?.requestFocus();
    if (key != widget.selected) widget.onChanged?.call(key);
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (widget.onChanged == null ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final keys = widget.segments.keys.toList();
    final index = keys.indexOf(widget.selected);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final target = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => index + (rtl ? 1 : -1),
      LogicalKeyboardKey.arrowRight => index + (rtl ? -1 : 1),
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => keys.length - 1,
      _ => null,
    };
    if (target == null) return KeyEventResult.ignored;
    _select(keys[target.clamp(0, keys.length - 1)]);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    assert(widget.segments.length >= 2, 'Provide at least two segments.');
    assert(
      widget.segments.containsKey(widget.selected),
      'The selected key must exist.',
    );
    final theme = GlassTheme.of(context);
    for (final key in widget.segments.keys) {
      final node = _focusNodes.putIfAbsent(key, FocusNode.new);
      node.skipTraversal = key != widget.selected;
    }
    return Semantics(
      label: widget.semanticLabel,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleKey,
        child: GlassSurface(
          borderRadius: BorderRadius.circular(100),
          padding: const EdgeInsets.all(4),
          shadow: false,
          child: IntrinsicWidth(
            child: IntrinsicHeight(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final entry in widget.segments.entries)
                    Expanded(
                      child: Semantics(
                        selected: entry.key == widget.selected,
                        inMutuallyExclusiveGroup: true,
                        child: GlassButton(
                          focusNode: _focusNodes[entry.key],
                          onPressed: widget.onChanged == null
                              ? null
                              : () => _select(entry.key),
                          style: entry.key == widget.selected
                              ? GlassButtonStyle.tinted
                              : GlassButtonStyle.plain,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          child: DefaultTextStyle.merge(
                            style: TextStyle(
                              color: widget.onChanged == null
                                  ? theme.disabledForeground
                                  : entry.key == widget.selected
                                  ? theme.foreground
                                  : theme.secondaryForeground,
                            ),
                            child: entry.value,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
