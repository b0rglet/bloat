import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:glass/glass.dart';

import 'landscape.dart';

enum _Appearance { light, dark, custom }

enum _CustomPalette { oneDarkVivid, green, orange }

class GlassShowcaseApp extends StatefulWidget {
  const GlassShowcaseApp({super.key});
  @override
  State<GlassShowcaseApp> createState() => _GlassShowcaseAppState();
}

class _GlassShowcaseAppState extends State<GlassShowcaseApp> {
  _Appearance _appearance = _Appearance.light;
  bool get _dark => _appearance != _Appearance.light;
  bool _opaque = false, _reduceMotion = false, _highContrast = false;
  bool _saved = false, _playing = false, _notifications = true;
  double _blur = 24, _volume = .64;
  int _destination = 0;
  GlassMaterial _material = GlassMaterial.regular;
  Color? _accentOverride;
  double _paletteDepth = 1;
  _CustomPalette _customPreset = _CustomPalette.oneDarkVivid;
  Color get _accent => _glass.accent;

  GlassPalette get _customPalette {
    if (_customPreset == _CustomPalette.green) return GlassPalette.green;
    if (_customPreset == _CustomPalette.orange) return GlassPalette.orange;
    Color mix(Color a, Color b) => Color.lerp(a, b, _paletteDepth)!;
    const base = GlassPalette.dark;
    const vivid = GlassPalette.oneDarkVivid;
    return GlassPalette(
      background: mix(base.background, vivid.background),
      surface: mix(base.surface, vivid.surface),
      material: mix(base.material, vivid.material),
      foreground: mix(base.foreground, vivid.foreground),
      secondaryForeground: mix(
        base.secondaryForeground,
        vivid.secondaryForeground,
      ),
      disabledForeground: mix(
        base.disabledForeground,
        vivid.disabledForeground,
      ),
      border: mix(base.border, vivid.border),
      highlight: mix(base.highlight, vivid.highlight),
      shadow: mix(base.shadow, vivid.shadow),
      accent: mix(base.accent, vivid.accent),
      focusRing: mix(base.focusRing, vivid.focusRing),
    );
  }

  void _setAppearance(_Appearance value) => setState(() {
    _appearance = value;
    _accentOverride = null;
  });

  void _setCustomPalette(_CustomPalette value) => setState(() {
    _customPreset = value;
    _accentOverride = null;
    if (value == _CustomPalette.oneDarkVivid) _paletteDepth = 1;
  });
  String _query = '';

  GlassThemeData get _glass => GlassThemeData(
    brightness: _dark ? Brightness.dark : Brightness.light,
    accent: _accentOverride,
    palette: _appearance == _Appearance.custom ? _customPalette : null,
    blur: _blur,
    reduceTransparency: _opaque,
    reduceMotion: _reduceMotion,
  );

  @override
  Widget build(BuildContext context) => CupertinoApp(
    debugShowCheckedModeBanner: false,
    title: 'Glass Showcase',
    scrollBehavior: const CupertinoScrollBehavior(),
    theme: CupertinoThemeData(
      brightness: _dark ? Brightness.dark : Brightness.light,
      primaryColor: _accent,
      scaffoldBackgroundColor: _glass.palette.background,
      textTheme: CupertinoTextThemeData(
        textStyle: TextStyle(
          fontFamily: '.AppleSystemUIFont',
          fontSize: 14,
          height: 1.4,
          color: _glass.foreground,
        ),
      ),
    ),
    builder: (context, child) {
      final media = MediaQuery.of(context);
      return MediaQuery(
        data: media.copyWith(
          highContrast: media.highContrast || _highContrast,
          disableAnimations: media.disableAnimations || _reduceMotion,
        ),
        child: GlassTheme(data: _glass, child: child!),
      );
    },
    home: Builder(
      builder: (context) => CupertinoPageScaffold(
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < 960;
              final padding = constraints.maxWidth < 600 ? 20.0 : 40.0;
              return SingleChildScrollView(
                key: const ValueKey('showcase-scroll'),
                padding: EdgeInsets.fromLTRB(padding, 26, padding, 28),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1380),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _header(context),
                        const SizedBox(height: 34),
                        _introduction(context, narrow),
                        const SizedBox(height: 28),
                        if (narrow) ...[
                          _stage(
                            context,
                            constraints.maxWidth < 600 ? 440 : 480,
                          ),
                          const SizedBox(height: 24),
                          _inspector(context),
                        ] else
                          IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(child: _stage(context, 560)),
                                const SizedBox(width: 24),
                                SizedBox(
                                  width: 312,
                                  child: _inspector(context),
                                ),
                              ],
                            ),
                          ),
                        const SizedBox(height: 32),
                        _componentGallery(context),
                        const SizedBox(height: 28),
                        Row(
                          children: [
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: _accent,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'A separate playground. Nothing in Bloat changes.',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: _glass.secondaryForeground,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Text(
                              'GLASS / 01',
                              style: TextStyle(
                                fontSize: 10,
                                letterSpacing: 1.8,
                                color: _glass.secondaryForeground,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ),
  );

  Widget _header(BuildContext context) => Row(
    children: [
      GlassSurface(
        borderRadius: BorderRadius.circular(14),
        shadow: false,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Icon(
            CupertinoIcons.square_stack_3d_up,
            size: 28,
            color: _accent,
          ),
        ),
      ),
      const SizedBox(width: 13),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'glass',
              style: TextStyle(
                fontSize: 24,
                height: 1,
                fontWeight: FontWeight.w600,
                letterSpacing: -.8,
                color: _glass.foreground,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              'MATERIAL EXPLORER',
              style: TextStyle(
                fontSize: 10,
                letterSpacing: 2,
                fontWeight: FontWeight.w600,
                color: _glass.secondaryForeground,
              ),
            ),
          ],
        ),
      ),
      GlassIconButton(
        key: const ValueKey('theme-toggle'),
        icon: _dark ? CupertinoIcons.sun_max : CupertinoIcons.moon,
        label: _dark ? 'Use light appearance' : 'Use dark appearance',
        onPressed: () =>
            _setAppearance(_dark ? _Appearance.light : _Appearance.dark),
      ),
    ],
  );

  Widget _introduction(BuildContext context, bool narrow) {
    final title = Text(
      'A little depth.\nA lot of clarity.',
      style: TextStyle(
        fontSize: narrow ? 44 : 52,
        height: 1.04,
        fontWeight: FontWeight.w600,
        letterSpacing: -2.3,
        color: _glass.foreground,
      ),
    );
    final description = SizedBox(
      width: 312,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'APPEARANCE',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.6,
              color: _glass.secondaryForeground,
            ),
          ),
          const SizedBox(height: 10),
          GlassSegmentedControl<_Appearance>(
            key: const ValueKey('appearance-selector'),
            semanticLabel: 'Theme appearance',
            segments: const {
              _Appearance.light: Text('Light'),
              _Appearance.dark: Text('Dark'),
              _Appearance.custom: Text('Custom'),
            },
            selected: _appearance,
            onChanged: _setAppearance,
          ),
          const SizedBox(height: 9),
          Text(
            _appearance == _Appearance.custom
                ? switch (_customPreset) {
                    _CustomPalette.oneDarkVivid =>
                      'One Dark Vivid · dusky slate with blue and violet.',
                    _CustomPalette.green => 'Green · bright green on black.',
                    _CustomPalette.orange =>
                      'Orange · orange and grey on black.',
                  }
                : 'Light moves through. Clarity stays.',
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: _glass.secondaryForeground,
            ),
          ),
        ],
      ),
    );
    return narrow
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [title, const SizedBox(height: 18), description],
          )
        : Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(child: title),
              description,
            ],
          );
  }

  Widget _stage(BuildContext context, double height) => ClipRRect(
    key: const ValueKey('landscape-stage'),
    borderRadius: BorderRadius.circular(30),
    child: SizedBox(
      height:
          height +
          (MediaQuery.textScalerOf(context).scale(1) - 1).clamp(0, 2) * 160,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Landscape(night: _dark),
          Positioned(
            top: 16,
            left: 26,
            right: 16,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'FIELD NOTES / 08',
                    style: TextStyle(
                      fontSize: 10,
                      letterSpacing: 2.2,
                      fontWeight: FontWeight.w600,
                      color:
                          (_dark
                                  ? CupertinoColors.white
                                  : const Color(0xff173c40))
                              .withValues(alpha: .92),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                GlassToolbar(
                  material: _material,
                  children: [
                    GlassIconButton(
                      icon: _saved
                          ? CupertinoIcons.heart_fill
                          : CupertinoIcons.heart,
                      label: _saved ? 'Remove saved place' : 'Save place',
                      style: GlassButtonStyle.plain,
                      onPressed: () => setState(() => _saved = !_saved),
                    ),
                    GlassIconButton(
                      icon: CupertinoIcons.square_arrow_up,
                      label: 'Share collection',
                      style: GlassButtonStyle.plain,
                      onPressed: () => _share(context),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Positioned(
            left: 28,
            top: 104,
            right: 28,
            child: Text(
              switch (_destination) {
                1 =>
                  _saved
                      ? 'A place\nto come\nback to.'
                      : 'Find a place\nworth\nkeeping.',
                2 => 'Let the\nworld\nslow down.',
                _ => 'Somewhere\nbetween\nsea and sky.',
              },
              style: TextStyle(
                fontSize: 40,
                height: 1.04,
                letterSpacing: -1.5,
                fontWeight: FontWeight.w600,
                color: _dark ? CupertinoColors.white : const Color(0xff173c40),
                shadows: _dark
                    ? [
                        Shadow(
                          color: const Color(0xff1d3d45).withValues(alpha: .16),
                          blurRadius: 16,
                        ),
                      ]
                    : const [],
              ),
            ),
          ),
          if (_destination == 2)
            Positioned(
              left: 28,
              right: 28,
              bottom: 115,
              child: _player(context, compact: true),
            )
          else
            Positioned(
              left: 28,
              right: 28,
              bottom: 116,
              child: Text(
                _saved ? 'SAVED TO YOUR PLACES' : 'PACIFIC NORTHWEST · 6:42 PM',
                style: TextStyle(
                  fontSize: 10,
                  letterSpacing: 1.8,
                  fontWeight: FontWeight.w600,
                  color: CupertinoColors.white.withValues(alpha: .88),
                ),
              ),
            ),
          Positioned(
            bottom: 18,
            left: 18,
            right: 18,
            child: Center(
              child: GlassNavigationBar(
                material: _material,
                selectedIndex: _destination,
                onSelected: (value) => setState(() => _destination = value),
                items: const [
                  GlassNavigationItem(
                    icon: CupertinoIcons.compass,
                    label: 'Explore',
                  ),
                  GlassNavigationItem(
                    icon: CupertinoIcons.bookmark,
                    label: 'Saved',
                  ),
                  GlassNavigationItem(
                    icon: CupertinoIcons.waveform,
                    label: 'Listen',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _inspector(BuildContext context) => _Panel(
    key: const ValueKey('material-inspector'),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _Eyebrow('THE MATERIAL'),
        const SizedBox(height: 7),
        const Text(
          'Make it yours.',
          style: TextStyle(
            fontSize: 23,
            fontWeight: FontWeight.w600,
            letterSpacing: -.7,
          ),
        ),
        const SizedBox(height: 7),
        Text(
          'Try the controls over the landscape.',
          style: TextStyle(fontSize: 12, color: _glass.secondaryForeground),
        ),
        if (_appearance == _Appearance.custom) ...[
          const SizedBox(height: 18),
          const Text(
            'Palette',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final entry in const {
                _CustomPalette.oneDarkVivid: 'One Dark Vivid',
                _CustomPalette.green: 'Green',
                _CustomPalette.orange: 'Orange',
              }.entries)
                Semantics(
                  selected: entry.key == _customPreset,
                  inMutuallyExclusiveGroup: true,
                  child: GlassButton(
                    key: ValueKey('palette-${entry.key.name}'),
                    size: GlassControlSize.small,
                    style: entry.key == _customPreset
                        ? GlassButtonStyle.tinted
                        : GlassButtonStyle.plain,
                    onPressed: () => _setCustomPalette(entry.key),
                    child: Text(entry.value),
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 21),
        SizedBox(
          width: double.infinity,
          child: GlassSegmentedControl<GlassMaterial>(
            segments: const {
              GlassMaterial.regular: Text('Regular'),
              GlassMaterial.clear: Text('Clear'),
            },
            selected: _material,
            onChanged: (value) => setState(() => _material = value),
            semanticLabel: 'Material appearance',
          ),
        ),
        const SizedBox(height: 20),
        Row(
          children: [
            const Expanded(
              child: Text(
                'Diffusion',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              ),
            ),
            Text(
              '${_blur.round()}',
              style: TextStyle(
                fontSize: 12,
                color: _glass.secondaryForeground,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        GlassSlider(
          key: const ValueKey('blur-slider'),
          value: _blur,
          min: 0,
          max: 40,
          divisions: 20,
          semanticLabel: 'Diffusion',
          onChanged: (value) => setState(() => _blur = value),
        ),
        const SizedBox(height: 16),
        const Text(
          'Accent',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
        ),
        const SizedBox(height: 11),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final entry in {
              'Theme': _glass.palette.accent,
              'Iris': const Color(0xff7654d4),
              'Rose': const Color(0xffb63764),
              'Forest': const Color(0xff18785f),
              'Copper': const Color(0xffa74b23),
            }.entries)
              Semantics(
                selected: _accent == entry.value,
                child: GlassButton(
                  onPressed: () =>
                      setState(() => _accentOverride = entry.value),
                  semanticLabel: '${entry.key} accent',
                  padding: const EdgeInsets.all(8),
                  style: GlassButtonStyle.plain,
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: entry.value,
                      shape: BoxShape.circle,
                    ),
                    child: _accent == entry.value
                        ? Icon(
                            CupertinoIcons.checkmark,
                            color: GlassThemeData(accent: entry.value)
                                .accentForeground,
                            size: 15,
                          )
                        : null,
                  ),
                ),
              ),
          ],
        ),
        if (_appearance == _Appearance.custom &&
            _customPreset == _CustomPalette.oneDarkVivid) ...[
          const SizedBox(height: 14),
          Row(
            children: [
              const Expanded(
                child: Text('Palette depth', style: TextStyle(fontSize: 12)),
              ),
              GlassButton(
                key: const ValueKey('palette-reset'),
                size: GlassControlSize.small,
                style: GlassButtonStyle.plain,
                onPressed: () => setState(() {
                  _paletteDepth = 1;
                  _accentOverride = null;
                }),
                child: const Text('Reset'),
              ),
            ],
          ),
          GlassSlider(
            key: const ValueKey('palette-depth-slider'),
            value: _paletteDepth,
            semanticLabel: 'Palette depth',
            divisions: 10,
            onChanged: (value) => setState(() => _paletteDepth = value),
          ),
        ],
        const SizedBox(height: 21),
        Container(height: .5, color: _glass.palette.border),
        const SizedBox(height: 19),
        const _Eyebrow('COMFORT'),
        const SizedBox(height: 8),
        _setting(
          'Reduce transparency',
          _opaque || _glass.palette.opaqueSurfaces,
          _glass.palette.opaqueSurfaces
              ? null
              : (value) => setState(() => _opaque = value),
        ),
        if (_glass.palette.opaqueSurfaces)
          Text(
            'This palette uses solid surfaces.',
            style: TextStyle(fontSize: 12, color: _glass.secondaryForeground),
          ),
        _setting(
          'Reduce motion',
          _reduceMotion,
          (value) => setState(() => _reduceMotion = value),
        ),
        _setting(
          'Increase contrast',
          _highContrast,
          (value) => setState(() => _highContrast = value),
        ),
      ],
    ),
  );

  Widget _setting(
    String label,
    bool value,
    ValueChanged<bool>? onChanged,
  ) => MergeSemantics(
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(child: Text(label, style: const TextStyle(fontSize: 12))),
          const SizedBox(width: 12),
          GlassSwitch(key: ValueKey(label), value: value, onChanged: onChanged),
        ],
      ),
    ),
  );

  Widget _componentGallery(BuildContext context) {
    final examples = <String, Widget>{
      'Buttons': _Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _Eyebrow('01 / ACTIONS'),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 12,
              children: [
                GlassButton(
                  style: GlassButtonStyle.filled,
                  onPressed: () => _share(context),
                  child: const Text('Get started'),
                ),
                GlassButton(
                  onPressed: () => _share(context),
                  child: const Text('Learn more'),
                ),
                const GlassButton(onPressed: null, child: Text('Unavailable')),
              ],
            ),
            const SizedBox(height: 18),
            Text(
              'A clear response to every interaction.',
              style: TextStyle(fontSize: 12, color: _glass.secondaryForeground),
            ),
          ],
        ),
      ),
      'Input': _Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _Eyebrow('02 / INPUT'),
            const SizedBox(height: 14),
            GlassTextField(
              key: const ValueKey('control-search'),
              placeholder: 'Find a control…',
              prefix: const Icon(CupertinoIcons.search, size: 18),
              onChanged: (value) => setState(() => _query = value),
            ),
            const SizedBox(height: 10),
            _setting(
              'Notifications',
              _notifications,
              (value) => setState(() => _notifications = value),
            ),
          ],
        ),
      ),
      'Playback': _Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _Eyebrow('03 / PLAYBACK'),
            const SizedBox(height: 14),
            _player(context),
          ],
        ),
      ),
    };
    // Keep the search input visible while filtering the other samples.
    final visible = examples.entries
        .where(
          (entry) =>
              entry.key == 'Input' ||
              _query.isEmpty ||
              entry.key.toLowerCase().contains(_query.toLowerCase()),
        )
        .toList();
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth > 1100
            ? 3
            : constraints.maxWidth > 690
            ? 2
            : 1;
        final width = (constraints.maxWidth - 20 * (columns - 1)) / columns;
        return Wrap(
          spacing: 20,
          runSpacing: 20,
          children: [
            for (final entry in visible)
              SizedBox(
                key: ValueKey('sample-${entry.key}'),
                width: width,
                child: entry.value,
              ),
          ],
        );
      },
    );
  }

  Widget _player(BuildContext context, {bool compact = false}) {
    final body = Row(
      children: [
        Container(
          width: compact ? 44 : 48,
          height: compact ? 44 : 48,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xffe9b491), Color(0xff6e9690), Color(0xff355f65)],
            ),
          ),
          child: const Icon(
            CupertinoIcons.waveform,
            color: CupertinoColors.white,
            size: 24,
          ),
        ),
        const SizedBox(width: 12),
        const Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Quiet hours',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              SizedBox(height: 3),
              Text('A little room to breathe', style: TextStyle(fontSize: 11)),
            ],
          ),
        ),
        const SizedBox(width: 6),
        GlassIconButton(
          key: compact ? null : const ValueKey('play-toggle'),
          icon: _playing ? CupertinoIcons.pause : CupertinoIcons.play,
          label: _playing ? 'Pause preview' : 'Play preview',
          onPressed: () => setState(() => _playing = !_playing),
        ),
      ],
    );
    if (compact) {
      return GlassSurface(
        material: _material,
        borderRadius: BorderRadius.circular(22),
        padding: const EdgeInsets.all(12),
        child: body,
      );
    }
    return Column(
      children: [
        body,
        const SizedBox(height: 9),
        Row(
          children: [
            Icon(
              CupertinoIcons.speaker_1,
              size: 16,
              color: _glass.secondaryForeground,
            ),
            Expanded(
              child: GlassSlider(
                value: _volume,
                semanticLabel: 'Preview volume',
                onChanged: (value) => setState(() => _volume = value),
              ),
            ),
            Text(
              '${(_volume * 100).round()}%',
              style: TextStyle(
                fontSize: 11,
                color: _glass.secondaryForeground,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ],
    );
  }

  void _share(BuildContext hostContext) {
    showGlassDialog<void>(
      context: hostContext,
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'A view worth sharing.',
                  style: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -.8,
                  ),
                ),
              ),
              GlassIconButton(
                icon: CupertinoIcons.xmark,
                label: 'Close panel',
                style: GlassButtonStyle.plain,
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            'An invitation to pause, look around, and find a little clarity.',
            style: TextStyle(
              fontSize: 14,
              height: 1.6,
              color: _glass.secondaryForeground,
            ),
          ),
          const SizedBox(height: 25),
          GlassButton(
            style: GlassButtonStyle.filled,
            onPressed: () async {
              await Clipboard.setData(
                const ClipboardData(
                  text: 'https://example.invalid/field-notes',
                ),
              );
              if (!context.mounted ||
                  ModalRoute.of(context)?.isCurrent != true) {
                return;
              }
              Navigator.of(context).pop();
              if (!hostContext.mounted) return;
              await showCupertinoDialog<void>(
                context: hostContext,
                builder: (c) => CupertinoAlertDialog(
                  content: const Text('Example link copied'),
                  actions: [
                    CupertinoDialogAction(
                      onPressed: () => Navigator.pop(c),
                      child: const Text('Done'),
                    ),
                  ],
                ),
              );
            },
            child: const Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Icon(CupertinoIcons.link, size: 18),
                Text('Copy example link'),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: GlassTheme.of(context).palette.surface,
      borderRadius: BorderRadius.circular(26),
      border: Border.all(color: GlassTheme.of(context).palette.border),
    ),
    child: Padding(padding: const EdgeInsets.all(24), child: child),
  );
}

class _Eyebrow extends StatelessWidget {
  const _Eyebrow(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      letterSpacing: 1.8,
      color: GlassTheme.of(context).secondaryForeground,
    ),
  );
}
