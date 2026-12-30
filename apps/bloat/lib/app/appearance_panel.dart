import 'package:flutter/foundation.dart' show ValueListenable;

import '../core/conversation_cache.dart';
import 'native_widgets.dart';

import 'package:glass/glass.dart';

import '../core/appearance.dart';
import '../core/message_history_backend.dart';
import '../features/composer/image_compression.dart';
import '../features/timeline/message_action_icons.dart';
import 'custom_theme_editor.dart';
import 'glass_widgets.dart';
import 'mobile_sheet.dart';
import 'settings_form.dart';
import '../platform/desktop_shortcuts.dart';
import '../platform/mobile_platform.dart';
import '../platform/time_zones.dart';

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

  Widget _choice<T extends Object>({
    Key? key,
    required String label,
    required T selected,
    required Map<T, String> options,
    required ValueChanged<T> onChanged,
  }) {
    if (!isMobilePlatform(GlassTheme.platformOf(context))) {
      return BloatSettingsRow(
        label: label,
        control: GlassSegmentedControl<T>(
          semanticLabel: label,
          segments: options.map((value, text) => MapEntry(value, Text(text))),
          selected: selected,
          onChanged: onChanged,
        ),
      );
    }
    final theme = BloatTheme.of(context);
    return CupertinoButton(
      key: key,
      padding: EdgeInsets.zero,
      minimumSize: const Size(0, 44),
      onPressed: () async {
        final choice = await showBloatActionSheet<T>(
          context: context,
          builder: (sheet) => MobileChoiceSheet(
            title: label,
            actions: [
              for (final entry in options.entries)
                MobileSheetAction(
                  entry.value,
                  selected: entry.key == selected,
                  onPressed: () => Navigator.pop(sheet, entry.key),
                ),
            ],
          ),
        );
        if (mounted && choice != null) onChanged(choice);
      },
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(label, style: theme.text.body.copyWith(fontSize: 16)),
          ),
          Flexible(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      options[selected]!,
                      textAlign: TextAlign.end,
                      style: theme.text.body.copyWith(
                        fontSize: 16,
                        color: theme.colors.secondaryText,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const CupertinoListTileChevron(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _newCustomTheme() async {
    final taken = {for (final theme in _preferences.customThemes) theme.name};
    var number = _preferences.customThemes.length + 1;
    while (taken.contains('Custom $number')) {
      number++;
    }
    await _editCustomTheme(
      customThemeFrom(_preferences, name: 'Custom $number'),
    );
  }

  Future<void> _editCustomTheme(CustomTheme theme) async {
    final edited = await showBloatDialog<CustomTheme>(
      context: context,
      builder: (_) => CustomThemeEditor(theme: theme),
    );
    if (!mounted || edited == null) return;
    final themes = _preferences.customThemes;
    final exists = themes.any((saved) => saved.id == edited.id);
    _change(
      _preferences.copyWith(
        customThemes: List.unmodifiable(
          exists
              ? [
                  for (final saved in themes)
                    saved.id == edited.id ? edited : saved,
                ]
              : [...themes, edited],
        ),
        customThemeId: () => edited.id,
      ),
    );
  }

  Future<void> _deleteCustomTheme(CustomTheme theme) async {
    final confirmed = await showBloatDialog<bool>(
      context: context,
      builder: (dialog) => BloatDialog(
        title: Text('Delete “${theme.name}”?'),
        content: const Text(
          'The theme is removed from this device. Bloat switches to Dark.',
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          BloatButton(
            key: const ValueKey('custom-theme-delete-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final deletingCurrent = _preferences.customThemeId == theme.id;
    _change(
      _preferences.copyWith(
        customThemes: List.unmodifiable([
          for (final saved in _preferences.customThemes)
            if (saved.id != theme.id) saved,
        ]),
        palette: deletingCurrent ? BloatPalette.dark : null,
        customThemeId: deletingCurrent ? () => null : null,
      ),
    );
  }

  Widget _customThemeActions() {
    final custom = _preferences.customTheme;
    final full = _preferences.customThemes.length >= CustomTheme.maxCount;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          BloatButton(
            key: const ValueKey('custom-theme-new'),
            onPressed: full ? null : _newCustomTheme,
            child: const Text('New custom theme…'),
          ),
          if (custom != null) ...[
            BloatButton(
              key: const ValueKey('custom-theme-edit'),
              onPressed: () => _editCustomTheme(custom),
              child: Text('Edit “${custom.name}”…'),
            ),
            BloatTextButton(
              key: const ValueKey('custom-theme-delete'),
              onPressed: () => _deleteCustomTheme(custom),
              child: const Text('Delete'),
            ),
          ],
        ],
      ),
    );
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
            if (isMobilePlatform(GlassTheme.platformOf(context)))
              _choice<Object>(
                key: const ValueKey('mobile-theme-picker'),
                label: 'Color scheme',
                selected: _preferences.customTheme?.id ?? _preferences.palette,
                options: {
                  for (final p in BloatPalette.values) p: p.label,
                  for (final theme in _preferences.customThemes)
                    theme.id: theme.name,
                },
                onChanged: (choice) => _change(switch (choice) {
                  final BloatPalette palette => _preferences.copyWith(
                    palette: palette,
                    customThemeId: () => null,
                  ),
                  _ => _preferences.copyWith(
                    customThemeId: () => choice as String,
                  ),
                }),
              )
            else
              LayoutBuilder(
                builder: (context, bounds) {
                  const spacing = 8.0;
                  final count = BloatPalette.values.length;
                  final width =
                      ((bounds.maxWidth - spacing * (count - 1)) / count).clamp(
                        76.0,
                        108.0,
                      );
                  final custom = _preferences.customTheme;
                  return Wrap(
                    spacing: spacing,
                    runSpacing: 12,
                    children: [
                      for (final palette in BloatPalette.values)
                        SizedBox(
                          width: width,
                          child: _ThemeChoice(
                            key: ValueKey('theme-${palette.name}'),
                            label: palette.label,
                            colors: bloatGlassTheme(
                              AppearancePreferences(palette: palette),
                            ).palette,
                            gradient: bloatBackgroundGradient(
                              AppearancePreferences(palette: palette),
                            ),
                            selected:
                                custom == null &&
                                _preferences.palette == palette,
                            onSelected: () => _change(
                              _preferences.copyWith(
                                palette: palette,
                                customThemeId: () => null,
                              ),
                            ),
                          ),
                        ),
                      for (final theme in _preferences.customThemes)
                        SizedBox(
                          width: width,
                          child: _ThemeChoice(
                            key: ValueKey('theme-custom-${theme.id}'),
                            label: theme.name,
                            colors: customThemePalette(theme),
                            gradient: theme.glow == null
                                ? null
                                : customThemeGradient(theme),
                            selected: custom?.id == theme.id,
                            onSelected: () => _change(
                              _preferences.copyWith(
                                customThemeId: () => theme.id,
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            _customThemeActions(),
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
          title: 'Time zones',
          children: [
            BloatSwitchTile(
              key: const ValueKey('show-local-times'),
              dense: true,
              title: const Text('Show times in your time zone'),
              subtitle: const Text(
                'After a time written with UTC, GMT or a UTC offset, such as '
                '16:00 UTC, show it in your time zone. Point at it for UTC.',
              ),
              value: _preferences.showLocalTimes,
              onChanged: (value) =>
                  _change(_preferences.copyWith(showLocalTimes: value)),
            ),
            BloatSwitchTile(
              key: const ValueKey('share-time-zone'),
              dense: true,
              title: const Text('Share my time zone'),
              subtitle: _WithNotice(
                description: timeZoneRules.supported
                    ? "Put this device's time zone on each signed-in "
                          "account's profile, where anyone who can see your "
                          'profile can read it, and show the local time of '
                          'people who share theirs when you point at their '
                          'name. Turning this off removes it.'
                    : 'Not available on this platform yet.',
                count: timeZoneRemovals,
                shown: !_preferences.shareTimeZone,
                noticeKey: const ValueKey('time-zone-removals'),
                notice: (accounts) =>
                    'Your time zone is still on the profile of $accounts. '
                    'Bloat removes it when that account is open and can '
                    'reach its server.',
              ),
              value: _preferences.shareTimeZone && timeZoneRules.supported,
              onChanged: timeZoneRules.supported
                  ? (value) =>
                        _change(_preferences.copyWith(shareTimeZone: value))
                  : null,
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
            BloatSwitchTile(
              key: const ValueKey('show-joins-and-leaves'),
              dense: true,
              title: const Text('Show joins and leaves'),
              value: _preferences.showJoinsAndLeaves,
              onChanged: (value) =>
                  _change(_preferences.copyWith(showJoinsAndLeaves: value)),
            ),
            BloatSwitchTile(
              key: const ValueKey('show-deleted-messages'),
              dense: true,
              title: const Text('Show deleted messages'),
              subtitle: _WithNotice(
                description:
                    'Keep what a message said when it is deleted, on this '
                    'device only, and show it marked as deleted. Only '
                    'messages Bloat received before they were deleted. '
                    'Others still see them as deleted. Turning this off '
                    'erases what was kept.',
                count: unerasedDeletedMessages,
                shown: !_preferences.showDeletedMessages,
                noticeKey: const ValueKey('unerased-deleted-messages'),
                notice: (accounts) =>
                    'What was kept could not be erased from $accounts yet. '
                    'Bloat tries again.',
              ),
              value: _preferences.showDeletedMessages,
              onChanged: (value) =>
                  _change(_preferences.copyWith(showDeletedMessages: value)),
            ),
            BloatSwitchTile(
              key: const ValueKey('compress-images'),
              dense: true,
              title: const Text('Compress images before sending'),
              subtitle: const Text(
                'Scale photos to at most $compressedImageMaxEdge pixels on '
                'the longest side and send them as JPEG, or PNG if they have '
                'transparency. This also removes metadata such as location. '
                'If compression fails or won’t save space, Bloat asks before '
                'sending the original. GIF, SVG and files over 64 MiB are '
                'sent unchanged.',
              ),
              value: _preferences.compressImages,
              onChanged: (value) =>
                  _change(_preferences.copyWith(compressImages: value)),
            ),
            BloatSwitchTile(
              key: const ValueKey('ask-to-compress-images'),
              dense: true,
              title: const Text('Ask before sending images'),
              value: _preferences.askToCompressImages,
              onChanged: (value) =>
                  _change(_preferences.copyWith(askToCompressImages: value)),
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
            _choice<MessageDensity>(
              label: 'Message spacing',
              options: const {
                MessageDensity.compact: 'Compact',
                MessageDensity.comfortable: 'Comfortable',
              },
              selected: _preferences.density,
              onChanged: (value) =>
                  _change(_preferences.copyWith(density: value)),
            ),
            _choice<SendKey>(
              label: isMobilePlatform(GlassTheme.platformOf(context))
                  ? 'Keyboard send shortcut'
                  : 'Send a message with',
              options: {
                SendKey.enter: 'Enter',
                SendKey.modifiedEnter: desktopShortcutLabel('Enter'),
              },
              selected: _preferences.sendKey,
              onChanged: (value) =>
                  _change(_preferences.copyWith(sendKey: value)),
            ),
          ],
        ),
        if (MessageHoverAction.supportedOn(GlassTheme.platformOf(context)))
          BloatSettingsGroup(
            title: 'Hover actions',
            footer: const Text(
              'Show these as buttons beside a message\'s actions button while the pointer is over it. Every action stays in the menu.',
            ),
            children: [
              for (final action in MessageHoverAction.values)
                BloatSwitchTile(
                  key: ValueKey('hover-action-${action.name}'),
                  dense: true,
                  title: Row(
                    children: [
                      Icon(messageActionIcon(action.name), size: 15),
                      const SizedBox(width: 8),
                      Flexible(child: Text(action.label)),
                    ],
                  ),
                  value: _preferences.hoverActions.contains(action),
                  onChanged: (value) => _change(
                    _preferences.copyWith(
                      hoverActions: Set.unmodifiable(
                        value
                            ? {..._preferences.hoverActions, action}
                            : _preferences.hoverActions.difference({action}),
                      ),
                    ),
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
            _choice<ClockFormat>(
              label: 'Time format',
              options: const {
                ClockFormat.twentyFourHour: '24-hour',
                ClockFormat.twelveHour: '12-hour',
                ClockFormat.system: 'System',
              },
              selected: _preferences.clockFormat,
              onChanged: (value) =>
                  _change(_preferences.copyWith(clockFormat: value)),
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
                    ? '${_preferences.themeLabel} uses solid surfaces.'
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
          footer: Text(
            isMobilePlatform(GlassTheme.platformOf(context))
                ? '${_cacheSummary(_preferences.conversationCacheLimit)} '
                      '$conversationCacheHelp'
                : 'Recently viewed chats and threads share this memory across accounts. Older windows are released as the cache fills.',
          ),
          children: [
            if (isMobilePlatform(GlassTheme.platformOf(context)))
              _choice<ConversationCacheLimit>(
                label: 'Conversation cache limit',
                selected: _preferences.conversationCacheLimit,
                options: {
                  for (final limit in ConversationCacheLimit.values)
                    limit: limit.label,
                },
                onChanged: (limit) => _change(
                  _preferences.copyWith(conversationCacheLimit: limit),
                ),
              )
            else
              BloatSettingsRow(
                label: 'Conversation cache limit',
                subtitle: Text(
                  _cacheSummary(_preferences.conversationCacheLimit),
                ),
                control: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GlassTooltip(
                      key: const ValueKey('conversation-cache-help'),
                      message: conversationCacheHelp,
                      child: Icon(
                        CupertinoIcons.info_circle,
                        size: 15,
                        color: BloatTheme.of(context).colors.secondaryText,
                      ),
                    ),
                    const SizedBox(width: 8),
                    BloatMenuButton<ConversationCacheLimit>(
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
                  ],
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
    super.key,
    required this.label,
    required this.colors,
    required this.gradient,
    required this.selected,
    required this.onSelected,
  });
  final String label;
  final GlassPalette colors;
  final Gradient? gradient;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final current = BloatTheme.of(context).colors;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: GlassButton(
        style: GlassButtonStyle.plain,
        padding: const EdgeInsets.all(3),
        borderRadius: BorderRadius.circular(7),
        onPressed: onSelected,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Container(
                height: 58,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: colors.background,
                  gradient: gradient,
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
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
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
    );
  }
}

/// What the conversation cache limit keeps and what its amount means.
const conversationCacheHelp =
    'Recently viewed conversations stay in memory, so they show at once when '
    'you return. The most recent rooms keep their full live history, about '
    'one room for every 100 MiB and at least 3 per account; a room with 500 '
    'messages takes a few MiB. The rest of the limit holds copies of other '
    'recent chats and threads, shown while their history reloads. Images and '
    'files are cached on disk instead.\n\n'
    'The amount is a ceiling, not memory set aside: it is used only as you '
    'open conversations, and the least recently viewed are released first. '
    'Off keeps no copies, and 3 rooms per account stay loaded.';

String _cacheSummary(ConversationCacheLimit limit) =>
    'Your ${limit.warmRooms} most recent rooms stay fully loaded'
    '${limit == ConversationCacheLimit.off ? '; no copies of others are kept.' : '.'}';

/// A setting's description, followed while [count] is above zero and [shown]
/// by a notice naming that many accounts. It is part of the setting's row, so
/// without a notice nothing is added to the group.
class _WithNotice extends StatelessWidget {
  const _WithNotice({
    required this.description,
    required this.count,
    required this.shown,
    required this.noticeKey,
    required this.notice,
  });

  final String description;
  final ValueListenable<int> count;
  final bool shown;
  final Key noticeKey;
  final String Function(String accounts) notice;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: count,
    builder: (context, count, _) {
      if (count == 0 || !shown) return Text(description);
      final theme = BloatTheme.of(context);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(description),
          const SizedBox(height: 4),
          Text(
            notice(count == 1 ? 'one account' : '$count accounts'),
            key: noticeKey,
            style: theme.text.small.copyWith(color: theme.colors.error),
          ),
        ],
      );
    },
  );
}
