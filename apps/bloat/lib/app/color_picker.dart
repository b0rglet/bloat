import 'native_widgets.dart';

/// `#rrggbb` for an opaque [color].
String hexOfColor(Color color) =>
    '#${(color.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0')}';

/// The opaque color written as `rrggbb` or `#rrggbb`, or null.
Color? parseHexColor(String text) {
  final digits = text.trim().replaceFirst('#', '');
  if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(digits)) return null;
  return Color(0xff000000 | int.parse(digits, radix: 16));
}

/// Picks an opaque color: saturation and brightness in a square, hue on a
/// bar below it, or a hex value typed in.
class BloatColorPicker extends StatefulWidget {
  const BloatColorPicker({
    super.key,
    required this.color,
    required this.onChanged,
  });

  final Color color;
  final ValueChanged<Color> onChanged;

  @override
  State<BloatColorPicker> createState() => _BloatColorPickerState();
}

class _BloatColorPickerState extends State<BloatColorPicker> {
  late HSVColor _hsv = HSVColor.fromColor(widget.color);
  late final _hex = TextEditingController(text: hexOfColor(widget.color));

  @override
  void didUpdateWidget(BloatColorPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Keep the hue of grays the user is dragging through; take any other
    // color handed in, such as when the picker moves to another slot.
    if (widget.color != _hsv.toColor()) {
      _hsv = HSVColor.fromColor(widget.color);
      _hex.text = hexOfColor(widget.color);
    }
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor next) {
    setState(() => _hsv = next);
    final color = next.toColor();
    _hex.text = hexOfColor(color);
    widget.onChanged(color);
  }

  void _area(Offset position, Size size) => _set(
    _hsv
        .withSaturation((position.dx / size.width).clamp(0, 1))
        .withValue(1 - (position.dy / size.height).clamp(0, 1)),
  );

  void _hue(Offset position, Size size) =>
      _set(_hsv.withHue((position.dx / size.width).clamp(0, 1) * 359.9));

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final hue = HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor();
    Widget knob(Color fill) => Container(
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: const Color(0xffffffff), width: 2),
        boxShadow: const [BoxShadow(color: Color(0x80000000), blurRadius: 3)],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, bounds) {
            final size = Size(bounds.maxWidth, 140);
            return Semantics(
              label: 'Saturation and brightness',
              value:
                  '${(_hsv.saturation * 100).round()}% saturation, '
                  '${(_hsv.value * 100).round()}% brightness',
              child: GestureDetector(
                key: const ValueKey('color-picker-area'),
                behavior: HitTestBehavior.opaque,
                onPanDown: (details) => _area(details.localPosition, size),
                onPanUpdate: (details) => _area(details.localPosition, size),
                child: SizedBox.fromSize(
                  size: size,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: colors.border),
                            gradient: LinearGradient(
                              colors: [const Color(0xffffffff), hue],
                            ),
                          ),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(6),
                              gradient: const LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [Color(0x00000000), Color(0xff000000)],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: _hsv.saturation * size.width - 8,
                        top: (1 - _hsv.value) * size.height - 8,
                        child: IgnorePointer(child: knob(_hsv.toColor())),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, bounds) {
            final size = Size(bounds.maxWidth, 16);
            return Semantics(
              slider: true,
              label: 'Hue',
              value: '${_hsv.hue.round()}°',
              increasedValue: '${((_hsv.hue + 10) % 360).round()}°',
              decreasedValue: '${((_hsv.hue + 350) % 360).round()}°',
              onIncrease: () => _set(_hsv.withHue((_hsv.hue + 10) % 360)),
              onDecrease: () => _set(_hsv.withHue((_hsv.hue + 350) % 360)),
              child: GestureDetector(
                key: const ValueKey('color-picker-hue'),
                behavior: HitTestBehavior.opaque,
                onPanDown: (details) => _hue(details.localPosition, size),
                onPanUpdate: (details) => _hue(details.localPosition, size),
                child: SizedBox.fromSize(
                  size: size,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: colors.border),
                            gradient: LinearGradient(
                              colors: [
                                for (
                                  var degrees = 0;
                                  degrees <= 360;
                                  degrees += 60
                                )
                                  HSVColor.fromAHSV(
                                    1,
                                    degrees % 360,
                                    1,
                                    1,
                                  ).toColor(),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: _hsv.hue / 360 * size.width - 8,
                        top: 0,
                        child: IgnorePointer(child: knob(hue)),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: _hsv.toColor(),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: colors.border),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: BloatTextField(
                key: const ValueKey('color-picker-hex'),
                controller: _hex,
                label: 'Hex',
                showLabel: false,
                placeholder: '#rrggbb',
                autocorrect: false,
                enableSuggestions: false,
                maxLength: 7,
                onChanged: (text) {
                  final color = parseHexColor(text);
                  if (color == null || color == _hsv.toColor()) return;
                  setState(() => _hsv = HSVColor.fromColor(color));
                  widget.onChanged(color);
                },
              ),
            ),
          ],
        ),
      ],
    );
  }
}
