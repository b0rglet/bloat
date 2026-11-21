import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import 'glass_surface.dart';
import 'glass_theme.dart';

/// Keeps Flutter's Cupertino switch gestures, keyboard handling and semantics.
class GlassSwitch extends StatelessWidget {
  const GlassSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
    this.focusNode,
  });
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final control = CupertinoSwitch(
      value: value,
      onChanged: onChanged,
      focusNode: focusNode,
      activeTrackColor: theme.accent,
      focusColor: theme.focusRing,
      inactiveTrackColor: theme.foreground.withValues(alpha: .16),
      thumbColor: highContrast || theme.palette.controlThumb != null
          ? theme.accentForeground
          : const Color(0xffffffff),
      inactiveThumbColor: highContrast
          ? theme.foreground
          : theme.palette.controlThumb,
    );
    return Semantics(
      label: semanticLabel,
      // Preserve Cupertino's drag, keyboard and accessibility implementation;
      // only its visual and layout bounds adapt to a pointer-sized Mac control.
      child: GlassTheme.platformOf(context) == TargetPlatform.macOS
          ? SizedBox(width: 38, height: 24, child: FittedBox(child: control))
          : control,
    );
  }
}

/// A Cupertino slider with keyboard arrows, Home/End and value semantics.
class GlassSlider extends StatefulWidget {
  const GlassSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.min = 0,
    this.max = 1,
    this.divisions,
    this.semanticLabel,
    this.onChangeStart,
    this.onChangeEnd,
    this.focusNode,
  }) : assert(min <= max),
       assert(value >= min && value <= max),
       assert(divisions == null || divisions > 0);
  final double value, min, max;
  final int? divisions;
  final ValueChanged<double>? onChanged, onChangeStart, onChangeEnd;
  final String? semanticLabel;
  final FocusNode? focusNode;

  @override
  State<GlassSlider> createState() => _GlassSliderState();
}

class _SliderIntent extends Intent {
  const _SliderIntent(this.step, {this.edge});
  final int step;
  final bool? edge;
}

class _GlassSliderState extends State<GlassSlider> {
  final _localFocus = FocusNode();
  bool _focused = false;
  FocusNode get _focus => widget.focusNode ?? _localFocus;
  bool get _enabled => widget.onChanged != null && widget.max > widget.min;
  @override
  void dispose() {
    _localFocus.dispose();
    super.dispose();
  }

  void _adjust(_SliderIntent intent) {
    if (!_enabled) return;
    final step = (widget.max - widget.min) / (widget.divisions ?? 100);
    final next = widget.divisions == null
        ? widget.value + step * intent.step
        : widget.min +
              (((widget.value - widget.min) / step).round() + intent.step) *
                  step;
    final value = intent.edge == null
        ? next.clamp(widget.min, widget.max)
        : (intent.edge! ? widget.max : widget.min);
    if (value == widget.value) return;
    widget.onChangeStart?.call(widget.value);
    widget.onChanged!(value);
    widget.onChangeEnd?.call(value);
  }

  Widget _slider(BuildContext context) {
    final control = CupertinoSlider(
      // CupertinoSlider normalizes by (max - min), including when disabled.
      // A fixed value needs a safe noninteractive render range.
      value: widget.max == widget.min ? 0 : widget.value,
      min: widget.max == widget.min ? 0 : widget.min,
      max: widget.max == widget.min ? 1 : widget.max,
      divisions: widget.divisions,
      onChanged: _enabled ? widget.onChanged : null,
      onChangeStart: _enabled ? widget.onChangeStart : null,
      onChangeEnd: _enabled ? widget.onChangeEnd : null,
      activeColor: GlassTheme.of(context).accent,
      thumbColor:
          GlassTheme.of(context).palette.controlThumb ??
          const Color(0xffffffff),
    );
    if (GlassTheme.platformOf(context) != TargetPlatform.macOS) return control;
    // Scale both axes uniformly so the thumb stays circular, while the outer
    // focus ring remains full-sized. FittedBox maps pointer input to the existing
    // Cupertino track; drag/keyboard/value handling still belongs to that control.
    return SizedBox(
      height: 28,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.hasBoundedWidth
              ? constraints.maxWidth
              : 176.0;
          return SizedBox(
            width: width,
            child: FittedBox(
              child: SizedBox(width: width / .7, height: 40, child: control),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    focusNode: _focus,
    enabled: _enabled,
    onShowFocusHighlight: (value) => setState(() => _focused = value),
    shortcuts: {
      const SingleActivator(LogicalKeyboardKey.arrowLeft): _SliderIntent(
        Directionality.of(context) == TextDirection.rtl ? 1 : -1,
      ),
      const SingleActivator(LogicalKeyboardKey.arrowDown): const _SliderIntent(
        -1,
      ),
      const SingleActivator(LogicalKeyboardKey.arrowRight): _SliderIntent(
        Directionality.of(context) == TextDirection.rtl ? -1 : 1,
      ),
      const SingleActivator(LogicalKeyboardKey.arrowUp): const _SliderIntent(1),
      const SingleActivator(LogicalKeyboardKey.home): const _SliderIntent(
        0,
        edge: false,
      ),
      const SingleActivator(LogicalKeyboardKey.end): const _SliderIntent(
        0,
        edge: true,
      ),
    },
    actions: {
      _SliderIntent: CallbackAction<_SliderIntent>(
        onInvoke: (intent) {
          _adjust(intent);
          return null;
        },
      ),
    },
    child: Listener(
      onPointerDown: _enabled ? (_) => _focus.requestFocus() : null,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: _focused
              ? Border.all(color: GlassTheme.of(context).focusRing, width: 2)
              : null,
        ),
        child: MergeSemantics(
          child: Semantics(
            label: widget.semanticLabel,
            child: _slider(context),
          ),
        ),
      ),
    ),
  );
}

/// A native-editing Flutter text field inside a bounded glass surface.
class GlassTextField extends StatefulWidget {
  const GlassTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.onChanged,
    this.onSubmitted,
    this.prefix,
    this.enabled = true,
    this.clearButton = true,
    this.size = GlassControlSize.regular,
  });
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? placeholder;
  final ValueChanged<String>? onChanged, onSubmitted;
  final Widget? prefix;
  final bool enabled, clearButton;
  final GlassControlSize size;

  @override
  State<GlassTextField> createState() => _GlassTextFieldState();
}

class _GlassTextFieldState extends State<GlassTextField> {
  TextEditingController? _local;
  final _localFocus = FocusNode();
  FocusNode get _focus => widget.focusNode ?? _localFocus;
  TextEditingController get _controller =>
      widget.controller ?? (_local ??= TextEditingController());
  @override
  void initState() {
    super.initState();
    _controller.addListener(_changed);
    _focus.addListener(_changed);
  }

  void _changed() => setState(() {});
  @override
  void didUpdateWidget(GlassTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _localFocus).removeListener(_changed);
      _focus.addListener(_changed);
    }
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _local)?.removeListener(_changed);
      if (widget.controller == null) {
        final value = oldWidget.controller?.value;
        if (_local == null) {
          _local = TextEditingController.fromValue(value);
        } else if (value != null) {
          _local!.value = value;
        }
      }
      _controller.addListener(_changed);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_changed);
    _focus.removeListener(_changed);
    _localFocus.dispose();
    _local?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final minimum = widget.size.minimumDimension(context);
    final fontSize = widget.size.fontSize(context);
    final showClear =
        widget.clearButton && widget.enabled && _controller.text.isNotEmpty;
    return GlassSurface(
      borderRadius: BorderRadius.circular(12),
      shadow: false,
      focused: _focus.hasFocus,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minimum),
        child: CupertinoTextField(
          controller: _controller,
          focusNode: _focus,
          placeholder: widget.placeholder,
          enabled: widget.enabled,
          onChanged: widget.onChanged,
          onSubmitted: widget.onSubmitted,
          cursorColor: theme.accent,
          cursorOpacityAnimates: !{
            TargetPlatform.macOS,
            TargetPlatform.linux,
            TargetPlatform.windows,
          }.contains(GlassTheme.platformOf(context)),
          style: TextStyle(
            fontSize: fontSize,
            height: 1.3,
            color: widget.enabled ? theme.foreground : theme.disabledForeground,
          ),
          placeholderStyle: TextStyle(
            fontSize: fontSize,
            height: 1.3,
            color: theme.secondaryForeground,
          ),
          padding: EdgeInsetsDirectional.fromSTEB(
            widget.prefix == null ? 12 : 8,
            6,
            widget.clearButton ? 8 : 12,
            6,
          ),
          decoration: null,
          prefix: widget.prefix == null
              ? null
              : Padding(
                  padding: const EdgeInsetsDirectional.only(start: 12),
                  child: widget.prefix,
                ),
          // The custom glyph keeps the package independent of icon-font packages.
          clearButtonMode: OverlayVisibilityMode.never,
          suffix: widget.clearButton
              ? Visibility(
                  visible: showClear,
                  maintainState: true,
                  maintainAnimation: true,
                  maintainSize: true,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(end: 4),
                    child: CupertinoButton(
                      padding: const EdgeInsets.all(6),
                      minimumSize: Size.square(minimum),
                      focusColor: theme.focusRing,
                      onPressed: () {
                        _controller.clear();
                        widget.onChanged?.call('');
                      },
                      child: Semantics(
                        label: 'Clear text',
                        button: true,
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CustomPaint(
                            painter: _ClearGlyph(theme.secondaryForeground),
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              : null,
        ),
      ),
    );
  }
}

class _ClearGlyph extends CustomPainter {
  const _ClearGlyph(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawCircle(
      size.center(Offset.zero),
      size.width / 2,
      Paint()..color = color.withValues(alpha: .16),
    );
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      const Offset(6, 6),
      Offset(size.width - 6, size.height - 6),
      paint,
    );
    canvas.drawLine(
      Offset(size.width - 6, 6),
      Offset(6, size.height - 6),
      paint,
    );
  }

  @override
  bool shouldRepaint(_ClearGlyph old) => color != old.color;
}
