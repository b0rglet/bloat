import 'dart:math' as math;

import 'package:glass/glass.dart';

import '../core/appearance.dart';
import 'color_picker.dart';
import 'glass_widgets.dart';
import 'native_widgets.dart';

enum _Slot {
  background('Background'),
  panel('Panels'),
  text('Text'),
  accent('Accent'),
  glow('Glow');

  const _Slot(this.label);
  final String label;
}

/// A fresh id for a custom theme.
String newCustomThemeId() =>
    '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
    '${math.Random().nextInt(1 << 20).toRadixString(36)}';

/// A new theme that starts from the colors of the theme in use.
CustomTheme customThemeFrom(
  AppearancePreferences preferences, {
  required String name,
}) {
  final palette = bloatGlassTheme(preferences).palette;
  final gradient = bloatBackgroundGradient(preferences);
  return CustomTheme(
    id: newCustomThemeId(),
    name: name,
    background: palette.background.toARGB32(),
    panel: palette.surface.toARGB32(),
    text: palette.foreground.toARGB32(),
    accent: palette.accent.toARGB32(),
    glow: gradient?.colors.last.toARGB32(),
  );
}

/// The contrast ratio of two colors, from 1 to 21.
double contrastRatio(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + .05) / (math.min(x, y) + .05);
}

/// Edits a custom theme's name and colors. Pops the edited theme, or null.
class CustomThemeEditor extends StatefulWidget {
  const CustomThemeEditor({super.key, required this.theme});

  final CustomTheme theme;

  @override
  State<CustomThemeEditor> createState() => _CustomThemeEditorState();
}

class _CustomThemeEditorState extends State<CustomThemeEditor> {
  late var _theme = widget.theme;
  late final _name = TextEditingController(text: widget.theme.name);
  late int _lastGlow =
      widget.theme.glow ??
      Color.lerp(
        Color(widget.theme.background),
        Color(widget.theme.accent),
        .45,
      )!.toARGB32();
  var _slot = _Slot.background;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  int? _value(_Slot slot) => switch (slot) {
    _Slot.background => _theme.background,
    _Slot.panel => _theme.panel,
    _Slot.text => _theme.text,
    _Slot.accent => _theme.accent,
    _Slot.glow => _theme.glow,
  };

  void _setColor(Color color) {
    final value = color.toARGB32();
    setState(
      () => _theme = switch (_slot) {
        _Slot.background => _theme.copyWith(background: value),
        _Slot.panel => _theme.copyWith(panel: value),
        _Slot.text => _theme.copyWith(text: value),
        _Slot.accent => _theme.copyWith(accent: value),
        _Slot.glow => _theme.copyWith(glow: () => _lastGlow = value),
      },
    );
  }

  String get _trimmedName => _name.text.trim();

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final small = BloatTheme.of(context).text.small;
    final glowOn = _theme.glow != null;
    final slot = !glowOn && _slot == _Slot.glow ? _Slot.background : _slot;
    final readable =
        contrastRatio(Color(_theme.text), Color(_theme.background)) >= 4.5 &&
        contrastRatio(Color(_theme.text), Color(_theme.panel)) >= 4.5;
    return BloatDialog(
      scrollable: true,
      title: const Text('Custom theme'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BloatTextField(
              key: const ValueKey('custom-theme-name'),
              controller: _name,
              label: 'Name',
              maxLength: CustomTheme.maxNameLength,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 14),
            _ThemePreview(theme: _theme),
            if (!readable) ...[
              const SizedBox(height: 6),
              Text(
                'Text may be hard to read on these backgrounds.',
                key: const ValueKey('custom-theme-contrast'),
                style: small.copyWith(color: colors.error),
              ),
            ],
            const SizedBox(height: 14),
            BloatSwitchTile(
              key: const ValueKey('custom-theme-glow'),
              dense: true,
              title: const Text('Gradient background'),
              subtitle: const Text(
                'Warm the background toward the glow color from the middle '
                'of the window to the bottom right.',
              ),
              value: glowOn,
              onChanged: (value) => setState(() {
                _theme = _theme.copyWith(glow: () => value ? _lastGlow : null);
                _slot = value ? _Slot.glow : _Slot.background;
              }),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final option in _Slot.values)
                  if (option != _Slot.glow || glowOn)
                    Semantics(
                      selected: option == slot,
                      inMutuallyExclusiveGroup: true,
                      child: GlassButton(
                        key: ValueKey('custom-theme-slot-${option.name}'),
                        style: option == slot
                            ? GlassButtonStyle.tinted
                            : GlassButtonStyle.plain,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        borderRadius: BorderRadius.circular(6),
                        onPressed: () => setState(() => _slot = option),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 14,
                              height: 14,
                              decoration: BoxDecoration(
                                color: Color(_value(option)!),
                                borderRadius: BorderRadius.circular(3),
                                border: Border.all(color: colors.border),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(option.label),
                          ],
                        ),
                      ),
                    ),
              ],
            ),
            const SizedBox(height: 12),
            BloatColorPicker(
              key: const ValueKey('custom-theme-picker'),
              color: Color(_value(slot)!),
              onChanged: (color) {
                _slot = slot;
                _setColor(color);
              },
            ),
          ],
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        BloatButton(
          key: const ValueKey('custom-theme-save'),
          onPressed: _trimmedName.isEmpty
              ? null
              : () =>
                    Navigator.pop(context, _theme.copyWith(name: _trimmedName)),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

/// A small window drawn in [theme]'s colors.
class _ThemePreview extends StatelessWidget {
  const _ThemePreview({required this.theme});

  final CustomTheme theme;

  @override
  Widget build(BuildContext context) {
    final palette = customThemePalette(theme);
    final border = BloatTheme.of(context).colors.border;
    Widget line(Color color, {double? width, double height = 5}) => Container(
      width: width,
      height: height,
      margin: const EdgeInsets.only(bottom: 7),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(2),
      ),
    );
    return ExcludeSemantics(
      child: Container(
        key: const ValueKey('custom-theme-preview'),
        height: 110,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: palette.background,
          gradient: theme.glow == null ? null : customThemeGradient(theme),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: border),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 96,
              padding: const EdgeInsets.all(10),
              color: palette.surface,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  line(palette.accent, width: 50),
                  line(palette.foreground.withValues(alpha: .8), width: 64),
                  line(palette.secondaryForeground, width: 44),
                  line(palette.secondaryForeground, width: 56),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Alice',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: palette.accent,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Messages look like this.',
                      style: TextStyle(fontSize: 12, color: palette.foreground),
                    ),
                    const Spacer(),
                    Container(
                      height: 24,
                      decoration: BoxDecoration(
                        color: palette.material,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: palette.border),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
