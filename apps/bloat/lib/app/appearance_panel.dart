import '../core/conversation_cache.dart';
import 'native_widgets.dart';

import 'package:glass/glass.dart';

import '../core/appearance.dart';
import 'glass_widgets.dart';
import 'settings_form.dart';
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
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        BloatSettingsGroup(
          title: 'Theme',
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 12,
              children: [
                for (final palette in BloatPalette.values)
                  _ThemeChoice(
                    palette: palette,
                    selected: _preferences.palette == palette,
                    onSelected: () =>
                        _change(_preferences.copyWith(palette: palette)),
                  ),
              ],
            ),
          ],
        ),
        if (widget.onGroupingChanged != null)
          BloatSettingsGroup(
            title: 'Conversations',
            children: [
              BloatSettingsRow(
                label: 'Conversation list',
                control: GlassSegmentedControl<bool>(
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
              ),
            ],
          ),
        BloatSettingsGroup(
          title: 'Messages',
          children: [
            BloatSwitchTile(
              dense: true,
              title: const Text('Show inline images'),
              value: _preferences.showInlineImages,
              onChanged: (value) =>
                  _change(_preferences.copyWith(showInlineImages: value)),
            ),
            BloatSettingsRow(
              label: 'Message text size',
              control: SizedBox(
                width: 250,
                child: Row(
                  children: [
                    Expanded(
                      child: GlassSlider(
                        semanticLabel: 'Message text size',
                        value: _preferences.messageTextSize,
                        min: 11,
                        max: 22,
                        divisions: 11,
                        onChanged: (value) => _change(
                          _preferences.copyWith(messageTextSize: value),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${_preferences.messageTextSize.round()} pt',
                      style: BloatTheme.of(context).text.small,
                    ),
                  ],
                ),
              ),
            ),
            BloatSettingsRow(
              label: 'Message spacing',
              control: GlassSegmentedControl<MessageDensity>(
                semanticLabel: 'Message spacing',
                segments: const {
                  MessageDensity.compact: Text('Compact'),
                  MessageDensity.comfortable: Text('Comfortable'),
                },
                selected: _preferences.density,
                onChanged: (value) =>
                    _change(_preferences.copyWith(density: value)),
              ),
            ),
            BloatSettingsRow(
              label: 'Send a message with',
              control: GlassSegmentedControl<SendKey>(
                semanticLabel: 'Send a message with',
                segments: {
                  SendKey.enter: const Text('Enter'),
                  SendKey.modifiedEnter: Text(desktopShortcutLabel('Enter')),
                },
                selected: _preferences.sendKey,
                onChanged: (value) =>
                    _change(_preferences.copyWith(sendKey: value)),
              ),
            ),
          ],
        ),
        BloatSettingsGroup(
          title: 'Message timestamps',
          footer: BloatTheme(
            data: BloatThemeData(
              glass: GlassTheme.of(context),
              preferences: _preferences,
            ),
            child: Builder(
              builder: (context) => Text(
                'Preview: ${bloatTimestamp(context, DateTime(2026, 1, 31, 13, 10, 45))}',
                key: const ValueKey('timestamp-preview'),
              ),
            ),
          ),
          children: [
            BloatSwitchTile(
              dense: true,
              title: const Text('Show date on every message'),
              value: _preferences.showMessageDates,
              onChanged: (value) =>
                  _change(_preferences.copyWith(showMessageDates: value)),
            ),
            BloatSwitchTile(
              dense: true,
              title: const Text('Show seconds'),
              value: _preferences.showMessageSeconds,
              onChanged: (value) =>
                  _change(_preferences.copyWith(showMessageSeconds: value)),
            ),
            BloatSettingsRow(
              label: 'Time format',
              control: GlassSegmentedControl<ClockFormat>(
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
            ),
          ],
        ),
        BloatSettingsGroup(
          title: 'Accessibility',
          children: [
            BloatSwitchTile(
              dense: true,
              title: const Text('Reduce transparency'),
              subtitle: Text(
                _solidPalette
                    ? '${_preferences.palette.label} uses solid surfaces.'
                    : 'Use solid surfaces instead of backdrop blur.',
              ),
              value: _solidPalette || _preferences.reduceTransparency,
              onChanged: _solidPalette
                  ? null
                  : (value) => _change(
                      _preferences.copyWith(reduceTransparency: value),
                    ),
            ),
            BloatSwitchTile(
              dense: true,
              title: const Text('Reduce motion'),
              value: _preferences.reduceMotion,
              onChanged: (value) =>
                  _change(_preferences.copyWith(reduceMotion: value)),
            ),
          ],
        ),
        BloatSettingsGroup(
          title: 'Memory',
          footer: const Text(
            'Recently viewed chats and threads share this memory across accounts. Older windows are released as the cache fills.',
          ),
          children: [
            BloatSettingsRow(
              label: 'Conversation cache limit',
              control: BloatMenuButton<ConversationCacheLimit>(
                tooltip: 'Conversation cache limit',
                onSelected: (limit) => _change(
                  _preferences.copyWith(conversationCacheLimit: limit),
                ),
                itemBuilder: (_) => [
                  for (final limit in ConversationCacheLimit.values)
                    BloatMenuItem(value: limit, child: Text(limit.label)),
                ],
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_preferences.conversationCacheLimit.label),
                    const SizedBox(width: 8),
                    const Icon(CupertinoIcons.chevron_down, size: 12),
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    ),
  );
}

class _ThemeChoice extends StatelessWidget {
  const _ThemeChoice({
    required this.palette,
    required this.selected,
    required this.onSelected,
  });
  final BloatPalette palette;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = bloatGlassTheme(AppearancePreferences(palette: palette))
        .palette;
    final current = BloatTheme.of(context).colors;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: GlassButton(
        style: GlassButtonStyle.plain,
        padding: const EdgeInsets.all(3),
        borderRadius: BorderRadius.circular(7),
        onPressed: onSelected,
        child: SizedBox(
          width: 96,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(
                child: Container(
                  height: 58,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: colors.background,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: selected ? current.accent : current.border,
                      width: selected ? 2 : 1,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Row(
                      children: [
                        Container(
                          width: 22,
                          decoration: BoxDecoration(
                            color: colors.material,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                width: 23,
                                height: 4,
                                color: colors.accent,
                              ),
                              const SizedBox(height: 5),
                              Container(
                                height: 3,
                                color: colors.foreground.withValues(alpha: .6),
                              ),
                              const SizedBox(height: 5),
                              Container(
                                width: 32,
                                height: 3,
                                color: colors.secondaryForeground.withValues(
                                  alpha: .5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 7),
              Text(
                palette.label,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w400,
                  color: current.text,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
