import 'native_widgets.dart';

import 'package:glass/glass.dart';

import '../core/appearance.dart';
import 'glass_widgets.dart';
import '../platform/desktop_shortcuts.dart';

class AppearancePanel extends StatelessWidget {
  const AppearancePanel({
    super.key,
    required this.preferences,
    required this.onChanged,
    this.groupedConversations = true,
    this.onGroupingChanged,
  });
  final AppearancePreferences preferences;
  final ValueChanged<AppearancePreferences> onChanged;
  final bool groupedConversations;
  final ValueChanged<bool>? onGroupingChanged;

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Appearance'),
    scrollable: true,
    content: AppearanceContent(
      preferences: preferences,
      onChanged: onChanged,
      groupedConversations: groupedConversations,
      onGroupingChanged: onGroupingChanged,
    ),
    actions: [
      BloatButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}

/// Shared appearance controls without dialog or scrolling ownership.
class AppearanceContent extends StatefulWidget {
  const AppearanceContent({
    super.key,
    required this.preferences,
    required this.onChanged,
    this.groupedConversations = true,
    this.onGroupingChanged,
  });
  final AppearancePreferences preferences;
  final ValueChanged<AppearancePreferences> onChanged;
  final bool groupedConversations;
  final ValueChanged<bool>? onGroupingChanged;

  @override
  State<AppearanceContent> createState() => _AppearanceContentState();
}

class _AppearanceContentState extends State<AppearanceContent> {
  late var _preferences = widget.preferences;
  late var _grouped = widget.groupedConversations;

  @override
  void didUpdateWidget(AppearanceContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.preferences != oldWidget.preferences) {
      _preferences = widget.preferences;
    }
    if (widget.groupedConversations != oldWidget.groupedConversations) {
      _grouped = widget.groupedConversations;
    }
  }

  bool get _solidPalette =>
      bloatGlassTheme(_preferences).palette.opaqueSurfaces;
  void _change(AppearancePreferences next) {
    setState(() => _preferences = next);
    widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) => GlassTheme(
    platform: GlassTheme.platformOf(context),
    data: GlassTheme.of(context).copyWith(blur: 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.onGroupingChanged != null) ...[
          const Text('Conversation list'),
          const SizedBox(height: 12),
          GlassSegmentedControl<bool>(
            semanticLabel: 'Conversation list layout',
            segments: const {
              true: Text('Grouped by account'),
              false: Text('Combined list'),
            },
            selected: _grouped,
            onChanged: (value) {
              setState(() => _grouped = value);
              widget.onGroupingChanged!(value);
            },
          ),
          const SizedBox(height: 20),
        ],
        const Text('Theme'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final palette in BloatPalette.values)
              Semantics(
                selected: _preferences.palette == palette,
                child: GlassButton(
                  style: _preferences.palette == palette
                      ? GlassButtonStyle.tinted
                      : GlassButtonStyle.plain,
                  onPressed: () =>
                      _change(_preferences.copyWith(palette: palette)),
                  child: Text(palette.label),
                ),
              ),
          ],
        ),
        const SizedBox(height: 20),
        Text('Message text size: ${_preferences.messageTextSize.round()} pt'),
        GlassSlider(
          semanticLabel: 'Message text size',
          value: _preferences.messageTextSize,
          min: 11,
          max: 22,
          divisions: 11,
          onChanged: (value) =>
              _change(_preferences.copyWith(messageTextSize: value)),
        ),
        const SizedBox(height: 12),
        GlassSegmentedControl<MessageDensity>(
          segments: const {
            MessageDensity.compact: Text('Compact'),
            MessageDensity.comfortable: Text('Comfortable'),
          },
          selected: _preferences.density,
          onChanged: (value) => _change(_preferences.copyWith(density: value)),
        ),
        const SizedBox(height: 20),
        const Text('Message timestamps'),
        BloatSwitchTile(
          title: const Text('Show date on every message'),
          value: _preferences.showMessageDates,
          onChanged: (value) =>
              _change(_preferences.copyWith(showMessageDates: value)),
        ),
        BloatSwitchTile(
          title: const Text('Show seconds'),
          value: _preferences.showMessageSeconds,
          onChanged: (value) =>
              _change(_preferences.copyWith(showMessageSeconds: value)),
        ),
        const SizedBox(height: 8),
        GlassSegmentedControl<ClockFormat>(
          semanticLabel: 'Time format',
          segments: const {
            ClockFormat.twentyFourHour: Text('24-hour'),
            ClockFormat.twelveHour: Text('12-hour'),
            ClockFormat.system: Text('System'),
          },
          selected: _preferences.clockFormat,
          onChanged: (value) =>
              _change(_preferences.copyWith(clockFormat: value)),
        ),
        const SizedBox(height: 12),
        BloatTheme(
          data: BloatThemeData(
            glass: GlassTheme.of(context),
            preferences: _preferences,
          ),
          child: Builder(
            builder: (context) => Text(
              'Preview: ${bloatTimestamp(context, DateTime(2026, 1, 31, 13, 10, 45))}',
              key: const ValueKey('timestamp-preview'),
              style: BloatTheme.of(context).text.small,
            ),
          ),
        ),
        const SizedBox(height: 20),
        const Text('Send a message with'),
        const SizedBox(height: 12),
        GlassSegmentedControl<SendKey>(
          segments: {
            SendKey.enter: const Text('Enter'),
            SendKey.modifiedEnter: Text(desktopShortcutLabel('Enter')),
          },
          selected: _preferences.sendKey,
          onChanged: (value) => _change(_preferences.copyWith(sendKey: value)),
        ),
        const SizedBox(height: 16),
        BloatSwitchTile(
          title: const Text('Reduce transparency'),
          subtitle: Text(
            _solidPalette
                ? '${_preferences.palette.label} uses solid surfaces.'
                : 'Use solid surfaces instead of backdrop blur.',
          ),
          value: _solidPalette || _preferences.reduceTransparency,
          onChanged: _solidPalette
              ? null
              : (value) =>
                    _change(_preferences.copyWith(reduceTransparency: value)),
        ),
        BloatSwitchTile(
          title: const Text('Reduce motion'),
          value: _preferences.reduceMotion,
          onChanged: (value) =>
              _change(_preferences.copyWith(reduceMotion: value)),
        ),
      ],
    ),
  );
}
