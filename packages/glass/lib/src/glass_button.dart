import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'glass_tooltip.dart';

import 'glass_surface.dart';
import 'glass_theme.dart';

enum GlassButtonStyle {
  glass,
  filled,
  plain,

  /// A selected or secondary control on an existing material plane.
  /// Uses a solid, lightly tinted fill without another backdrop blur.
  tinted,

  /// A neutral desktop action on an existing surface, without accent tint or
  /// backdrop blur. Selection and primary actions use their own styles.
  secondary,

  /// A menu row whose pointer and keyboard highlight share the focus node.
  /// Its enclosing menu owns arrow navigation and type-to-select.
  menu,
}

// Focus restoration does not identify whether a mouse or keyboard opened the
// route. Keep that information across a modal detour, without retaining buttons
// in global listeners. The shared observers are removed with the last button.
class _ButtonInput {
  static int _users = 0;
  static bool pointer = false;
  static bool _key(KeyEvent event) {
    if (event is KeyDownEvent || event is KeyRepeatEvent) pointer = false;
    return false;
  }

  static void _pointer(PointerEvent event) {
    if (event is PointerDownEvent) pointer = true;
  }

  static void attach() {
    if (_users++ == 0) {
      HardwareKeyboard.instance.addHandler(_key);
      GestureBinding.instance.pointerRouter.addGlobalRoute(_pointer);
    }
  }

  static void detach() {
    if (--_users == 0) {
      HardwareKeyboard.instance.removeHandler(_key);
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_pointer);
      pointer = false;
    }
  }
}

/// A pointer and keyboard accessible control with a brief press response.
class GlassButton extends StatefulWidget {
  const GlassButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.style = GlassButtonStyle.glass,
    this.padding,
    this.size = GlassControlSize.regular,
    this.borderRadius = const BorderRadius.all(Radius.circular(100)),
    this.focusNode,
    this.autofocus = false,
    this.semanticLabel,
    this.shadow = true,
  });
  final VoidCallback? onPressed;
  final Widget child;
  final GlassButtonStyle style;

  /// Insets around centered content. Defaults adapt to desktop/touch input.
  final EdgeInsetsGeometry? padding;
  final GlassControlSize size;
  final BorderRadius borderRadius;
  final FocusNode? focusNode;
  final bool autofocus;
  final String? semanticLabel;
  final bool shadow;

  @override
  State<GlassButton> createState() => _GlassButtonState();
}

class _GlassButtonState extends State<GlassButton> {
  final _localFocus = FocusNode();
  bool _hovered = false, _focused = false, _pressed = false, _hasFocus = false;
  bool _pointerFocus = false;
  bool get _showFocusRing => _enabled && _focused && !_pointerFocus;
  FocusNode get _focusNode => widget.focusNode ?? _localFocus;
  bool get _enabled => widget.onPressed != null;
  @override
  void initState() {
    super.initState();
    _ButtonInput.attach();
  }

  @override
  void didUpdateWidget(GlassButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_enabled) _pressed = false;
  }

  @override
  void dispose() {
    _ButtonInput.detach();
    _localFocus.dispose();
    super.dispose();
  }

  void _press() {
    if (_enabled) widget.onPressed!();
  }

  void _release() {
    // Disabling during a press clears this in didUpdateWidget. Disposing the
    // old tap recognizer can then cancel synchronously while its child builds.
    if (!_pressed) return;
    setState(() => _pressed = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final reducedMotion = GlassTheme.reduceMotionOf(context);
    final macOS = GlassTheme.platformOf(context) == TargetPlatform.macOS;
    final active = !macOS || theme.windowActive;
    final hovered = _hovered && active;
    final pressed = _pressed && active;
    final showFocusRing = _showFocusRing && active;
    final filled = widget.style == GlassButtonStyle.filled;
    final tinted = widget.style == GlassButtonStyle.tinted;
    final secondary = widget.style == GlassButtonStyle.secondary;
    final menu = widget.style == GlassButtonStyle.menu;
    final menuSelected = menu && _hasFocus && active;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final color = !_enabled
        ? theme.disabledForeground
        : filled || menuSelected
        ? theme.accentForeground
        : theme.foreground;
    final padding = widget.padding ?? widget.size.padding(context);
    final minimum = widget.size.minimumDimension(context);
    final label = DefaultTextStyle.merge(
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: widget.size.fontSize(context),
        height: 1.2,
        leadingDistribution: TextLeadingDistribution.even,
        fontWeight: macOS && !filled ? FontWeight.w400 : FontWeight.w600,
        color: color,
      ),
      child: IconTheme.merge(
        data: IconThemeData(size: 17, color: color),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          // Selectable text otherwise claims the I-beam over the button label.
          child: DefaultSelectionStyle.merge(
            mouseCursor: MouseCursor.defer,
            child: widget.child,
          ),
        ),
      ),
    );
    Widget body;
    if (widget.style == GlassButtonStyle.glass) {
      body = GlassSurface(
        borderRadius: widget.borderRadius,
        padding: padding,
        focused: showFocusRing,
        highlighted: hovered || pressed,
        shadow: false,
        child: label,
      );
    } else {
      body = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: widget.borderRadius,
          color: menu
              ? menuSelected
                    ? theme.accent.withValues(alpha: 1)
                    : const Color(0x00000000)
              : filled
              ? _enabled
                    ? theme.accent.withValues(alpha: 1)
                    : Color.alphaBlend(
                        theme.disabledForeground.withValues(alpha: .12),
                        theme.solidSurface,
                      )
              : secondary
              ? Color.alphaBlend(
                  (theme.isDark
                          ? const Color(0xffffffff)
                          : const Color(0xff000000))
                      .withValues(
                        alpha: !_enabled || !active
                            ? .025
                            : pressed
                            ? .14
                            : hovered
                            ? .10
                            : theme.isDark
                            ? .07
                            : 0,
                      ),
                  theme.isDark ? theme.palette.material : theme.solidSurface,
                )
              : tinted
              ? Color.alphaBlend(
                  (!_enabled
                          ? theme.disabledForeground
                          : active
                          ? theme.accent
                          : theme.foreground)
                      .withValues(
                        alpha: !macOS
                            ? (_hovered || _pressed ? .22 : .12)
                            : pressed
                            ? .24
                            : hovered
                            ? .18
                            : active
                            ? .12
                            : .07,
                      ),
                  theme.solidSurface,
                )
              : (hovered || pressed
                    ? theme.foreground.withValues(
                        alpha: !macOS
                            ? .08
                            : pressed
                            ? .14
                            : .07,
                      )
                    : const Color(0x00000000)),
          border: showFocusRing && !menu
              ? Border.all(
                  color: filled ? theme.accentForeground : theme.focusRing,
                  width: 2,
                )
              : tinted || secondary
              ? Border.all(
                  color: highContrast ? theme.foreground : theme.palette.border,
                  width: highContrast ? 2 : 1,
                )
              : null,
          boxShadow: secondary && _enabled && widget.shadow && !highContrast
              ? [
                  BoxShadow(
                    color: const Color(0xff000000)
                        .withValues(alpha: active ? .12 : .06),
                    blurRadius: 1.5,
                    offset: const Offset(0, .5),
                  ),
                ]
              : filled && _enabled && widget.shadow
              ? [
                  BoxShadow(
                    color: theme.accent.withValues(alpha: .20),
                    blurRadius: 16,
                    offset: const Offset(0, 5),
                  ),
                ]
              : null,
        ),
        child: Padding(padding: padding, child: label),
      );
    }
    return Semantics(
      button: true,
      enabled: _enabled,
      focusable: _enabled,
      focused: _enabled ? _hasFocus : null,
      selected: menu ? menuSelected : null,
      label: widget.semanticLabel,
      onTap: _enabled ? _press : null,
      excludeSemantics: widget.semanticLabel != null,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) {
          if (_pointerFocus && event is KeyDownEvent) {
            setState(() => _pointerFocus = false);
          }
          // Consume repeats before an app-level default shortcut can activate
          // the same button again after our non-repeating shortcut declines it.
          if (_enabled &&
              event is KeyRepeatEvent &&
              (event.logicalKey == LogicalKeyboardKey.enter ||
                  event.logicalKey == LogicalKeyboardKey.space)) {
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: FocusableActionDetector(
          focusNode: _focusNode,
          autofocus: widget.autofocus,
          enabled: _enabled,
          onFocusChange: (value) => setState(() {
            _hasFocus = value;
            if (value) _pointerFocus = _ButtonInput.pointer;
          }),
          mouseCursor: _enabled && !macOS
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          onShowFocusHighlight: (value) => setState(() => _focused = value),
          onShowHoverHighlight: (value) => setState(() => _hovered = value),
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
                ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
                ActivateIntent(),
          },
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                if (_pointerFocus) setState(() => _pointerFocus = false);
                _press();
                return null;
              },
            ),
          },
          child: MouseRegion(
            onHover: menu && _enabled
                ? (_) {
                    if (_focusNode.hasFocus) return;
                    _focusNode.requestFocus();
                  }
                : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: _enabled ? _press : null,
              onTapDown: _enabled
                  ? (_) {
                      // Pointer focus keeps traversal/semantics, but should not
                      // leave a keyboard ring looking like a selected toggle.
                      setState(() {
                        _pointerFocus = true;
                        _pressed = true;
                      });
                      _focusNode.requestFocus();
                    }
                  : null,
              onTapUp: _enabled ? (_) => _release() : null,
              onTapCancel: _enabled ? _release : null,
              child: AnimatedScale(
                scale: _pressed && !reducedMotion && !macOS && !menu ? .97 : 1,
                duration: reducedMotion || macOS || menu
                    ? Duration.zero
                    : const Duration(milliseconds: 110),
                curve: Curves.easeOutCubic,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: minimum,
                    minHeight: minimum,
                  ),
                  child: body,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class GlassIconButton extends StatelessWidget {
  const GlassIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.style = GlassButtonStyle.glass,
    this.focusNode,
    this.size = GlassControlSize.regular,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final GlassButtonStyle style;
  final FocusNode? focusNode;
  final GlassControlSize size;

  @override
  Widget build(BuildContext context) => GlassTooltip(
    message: label,
    // The button's semantic label already says this.
    excludeFromSemantics: true,
    child: GlassButton(
      onPressed: onPressed,
      semanticLabel: label,
      style: style,
      focusNode: focusNode,
      size: size,
      padding: const EdgeInsets.all(6),
      child: Icon(icon),
    ),
  );
}
