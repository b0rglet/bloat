import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import 'conversation_cache.dart';

enum BloatPalette {
  light('Light'),
  dark('Dark'),
  oneDarkVivid('One Dark Vivid'),
  green('Green'),
  orange('Orange'),
  alpenglow('Alpenglow');

  const BloatPalette(this.label);
  final String label;

  /// Old encrypted workspaces retain their theme choice under the new names.
  static BloatPalette fromStoredName(Object? name) => switch (name) {
    'matrix' => oneDarkVivid,
    'hacker' => green,
    'ember' => orange,
    _ => values.where((palette) => palette.name == name).firstOrNull ?? dark,
  };
}

/// A theme the user made from a few colors and saved on this device. The
/// colors are 32-bit ARGB values; the rest of the palette is derived from them.
@immutable
class CustomTheme {
  const CustomTheme({
    required this.id,
    required this.name,
    required this.background,
    required this.panel,
    required this.text,
    required this.accent,
    this.glow,
  });

  static const maxCount = 24;
  static const maxNameLength = 40;

  final String id, name;
  final int background, panel, text, accent;

  /// The color the window background warms to toward the bottom right, or
  /// null for a plain background.
  final int? glow;

  CustomTheme copyWith({
    String? name,
    int? background,
    int? panel,
    int? text,
    int? accent,
    int? Function()? glow,
  }) => CustomTheme(
    id: id,
    name: name ?? this.name,
    background: background ?? this.background,
    panel: panel ?? this.panel,
    text: text ?? this.text,
    accent: accent ?? this.accent,
    glow: glow == null ? this.glow : glow(),
  );

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'background': background,
    'panel': panel,
    'text': text,
    'accent': accent,
    'glow': ?glow,
  };

  /// Null when [value] is not a valid theme. Colors are always opaque.
  static CustomTheme? tryParse(Object? value) {
    if (value is! Map) return null;
    int? color(Object? value) =>
        value is int && value >= 0 && value <= 0xffffffff
        ? value | 0xff000000
        : null;
    final id = value['id'], name = value['name'];
    final background = color(value['background']),
        panel = color(value['panel']),
        text = color(value['text']),
        accent = color(value['accent']);
    if (id is! String ||
        id.isEmpty ||
        id.length > 64 ||
        name is! String ||
        name.trim().isEmpty ||
        name.characters.length > maxNameLength ||
        background == null ||
        panel == null ||
        text == null ||
        accent == null) {
      return null;
    }
    return CustomTheme(
      id: id,
      name: name,
      background: background,
      panel: panel,
      text: text,
      accent: accent,
      glow: color(value['glow']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CustomTheme &&
      other.id == id &&
      other.name == name &&
      other.background == background &&
      other.panel == panel &&
      other.text == text &&
      other.accent == accent &&
      other.glow == glow;

  @override
  int get hashCode =>
      Object.hash(id, name, background, panel, text, accent, glow);
}

enum MessageDensity { compact, comfortable }

enum SendKey { enter, modifiedEnter }

enum ClockFormat { twentyFourHour, twelveHour, system }

/// Message actions that can also appear as icon buttons beside the actions
/// button of the message under the pointer. Every action stays in the menu;
/// the enum order is the order of the buttons.
enum MessageHoverAction {
  reply('Reply'),
  thread('Reply in thread'),
  react('React'),
  edit('Edit message'),
  copy('Copy text'),
  forward('Forward');

  const MessageHoverAction(this.label);
  final String label;

  /// A pointer feature of the desktop builds.
  static bool supportedOn(TargetPlatform platform) => switch (platform) {
    TargetPlatform.macOS ||
    TargetPlatform.windows ||
    TargetPlatform.linux => true,
    _ => false,
  };
}

/// App preferences only; rendering and platform preferences stay outside storage.
@immutable
class AppearancePreferences {
  const AppearancePreferences({
    this.palette = BloatPalette.dark,
    this.reduceTransparency = false,
    this.reduceMotion = false,
    this.messageTextSize = 14,
    this.density = MessageDensity.compact,
    this.conversationCacheLimit = ConversationCacheLimit.gib1,
    this.sendKey = SendKey.enter,
    this.showInlineImages = true,
    this.showJoinsAndLeaves = false,
    this.showMessageDates = true,
    this.showMessageSeconds = true,
    this.clockFormat = ClockFormat.twentyFourHour,
    this.hoverActions = const {},
    this.showDeletedMessages = false,
    this.showLocalTimes = true,
    this.shareTimeZone = false,
    this.compressImages = false,
    this.askToCompressImages = true,
    this.customThemes = const [],
    this.customThemeId,
  }) : assert(messageTextSize >= 11 && messageTextSize <= 22);

  final BloatPalette palette;
  final bool reduceTransparency, reduceMotion;
  final double messageTextSize;
  final MessageDensity density;
  final ConversationCacheLimit conversationCacheLimit;
  final SendKey sendKey;
  final bool showInlineImages, showMessageDates, showMessageSeconds;
  final bool showJoinsAndLeaves;
  final ClockFormat clockFormat;
  final Set<MessageHoverAction> hoverActions;

  /// Keep what messages said when they are removed, on this device, and show
  /// it with them. Off, as Matrix expects clients to discard removed content.
  final bool showDeletedMessages;

  /// After a time a message states with a zone, such as `16:00 UTC`, show it
  /// in this device's zone.
  final bool showLocalTimes;

  /// Put this device's time zone on each account's profile and show the
  /// local time of people who share theirs. Off, as it tells others roughly
  /// where the user is.
  final bool shareTimeZone;

  /// Scale photos down and re-encode them before sending. Off, so files are
  /// sent as they are unless the user chooses otherwise.
  final bool compressImages;

  /// Ask whether to compress when sending images, until the user says not to.
  final bool askToCompressImages;

  /// Themes the user saved on this device.
  final List<CustomTheme> customThemes;

  /// The saved theme in use instead of [palette], or null.
  final String? customThemeId;

  /// The custom theme in use, or null when a built-in palette is.
  CustomTheme? get customTheme => customThemeId == null
      ? null
      : customThemes.where((theme) => theme.id == customThemeId).firstOrNull;

  /// The name of the theme in use.
  String get themeLabel => customTheme?.name ?? palette.label;

  double get rowPadding => density == MessageDensity.compact ? 3 : 6;

  AppearancePreferences copyWith({
    BloatPalette? palette,
    bool? reduceTransparency,
    bool? reduceMotion,
    double? messageTextSize,
    MessageDensity? density,
    ConversationCacheLimit? conversationCacheLimit,
    SendKey? sendKey,
    bool? showInlineImages,
    bool? showJoinsAndLeaves,
    bool? showMessageDates,
    bool? showMessageSeconds,
    ClockFormat? clockFormat,
    Set<MessageHoverAction>? hoverActions,
    bool? showDeletedMessages,
    bool? showLocalTimes,
    bool? shareTimeZone,
    bool? compressImages,
    bool? askToCompressImages,
    List<CustomTheme>? customThemes,
    String? Function()? customThemeId,
  }) => AppearancePreferences(
    palette: palette ?? this.palette,
    reduceTransparency: reduceTransparency ?? this.reduceTransparency,
    reduceMotion: reduceMotion ?? this.reduceMotion,
    messageTextSize: messageTextSize ?? this.messageTextSize,
    density: density ?? this.density,
    conversationCacheLimit:
        conversationCacheLimit ?? this.conversationCacheLimit,
    sendKey: sendKey ?? this.sendKey,
    showInlineImages: showInlineImages ?? this.showInlineImages,
    showJoinsAndLeaves: showJoinsAndLeaves ?? this.showJoinsAndLeaves,
    showMessageDates: showMessageDates ?? this.showMessageDates,
    showMessageSeconds: showMessageSeconds ?? this.showMessageSeconds,
    clockFormat: clockFormat ?? this.clockFormat,
    hoverActions: hoverActions ?? this.hoverActions,
    showDeletedMessages: showDeletedMessages ?? this.showDeletedMessages,
    showLocalTimes: showLocalTimes ?? this.showLocalTimes,
    shareTimeZone: shareTimeZone ?? this.shareTimeZone,
    compressImages: compressImages ?? this.compressImages,
    askToCompressImages: askToCompressImages ?? this.askToCompressImages,
    customThemes: customThemes ?? this.customThemes,
    customThemeId: customThemeId == null ? this.customThemeId : customThemeId(),
  );

  Map<String, Object> toJson() => {
    'palette': palette.name,
    'reduceTransparency': reduceTransparency,
    'reduceMotion': reduceMotion,
    'messageTextSize': messageTextSize,
    'density': density.name,
    'conversationCacheMiB': conversationCacheLimit.mebibytes,
    'sendKey': sendKey.name,
    'showInlineImages': showInlineImages,
    'showJoinsAndLeaves': showJoinsAndLeaves,
    'showMessageDates': showMessageDates,
    'showMessageSeconds': showMessageSeconds,
    'clockFormat': clockFormat.name,
    'hoverActions': [
      for (final action in MessageHoverAction.values)
        if (hoverActions.contains(action)) action.name,
    ],
    'showDeletedMessages': showDeletedMessages,
    'showLocalTimes': showLocalTimes,
    'shareTimeZone': shareTimeZone,
    'compressImages': compressImages,
    'askToCompressImages': askToCompressImages,
    'customThemes': [for (final theme in customThemes) theme.toJson()],
    'customThemeId': ?customThemeId,
  };

  factory AppearancePreferences.fromJson(Map<String, dynamic> value) {
    final size = value['messageTextSize'] ?? 14;
    if (size is! num || !size.isFinite || size < 11 || size > 22) {
      throw const FormatException('Invalid message text size.');
    }
    return AppearancePreferences(
      palette: BloatPalette.fromStoredName(value['palette']),
      reduceTransparency: value['reduceTransparency'] as bool? ?? false,
      reduceMotion: value['reduceMotion'] as bool? ?? false,
      messageTextSize: size.toDouble(),
      conversationCacheLimit:
          ConversationCacheLimit.values
              .where(
                (limit) => limit.mebibytes == value['conversationCacheMiB'],
              )
              .firstOrNull ??
          ConversationCacheLimit.gib1,
      density:
          MessageDensity.values
              .where((d) => d.name == value['density'])
              .firstOrNull ??
          MessageDensity.compact,
      sendKey:
          SendKey.values
              .where((key) => key.name == value['sendKey'])
              .firstOrNull ??
          SendKey.enter,
      showInlineImages: value['showInlineImages'] as bool? ?? true,
      showJoinsAndLeaves: value['showJoinsAndLeaves'] as bool? ?? false,
      showMessageDates: value['showMessageDates'] as bool? ?? true,
      showMessageSeconds: value['showMessageSeconds'] as bool? ?? true,
      clockFormat:
          ClockFormat.values
              .where((format) => format.name == value['clockFormat'])
              .firstOrNull ??
          ClockFormat.twentyFourHour,
      // Names this build does not know are ignored rather than refused.
      hoverActions: Set.unmodifiable({
        for (final action in MessageHoverAction.values)
          if (value['hoverActions'] case final List<Object?> names
              when names.contains(action.name))
            action,
      }),
      showDeletedMessages: value['showDeletedMessages'] as bool? ?? false,
      showLocalTimes: value['showLocalTimes'] as bool? ?? true,
      shareTimeZone: value['shareTimeZone'] as bool? ?? false,
      compressImages: value['compressImages'] as bool? ?? false,
      askToCompressImages: value['askToCompressImages'] as bool? ?? true,
      // Themes this build cannot read are dropped rather than refused.
      customThemes: List.unmodifiable([
        if (value['customThemes'] case final List<Object?> themes)
          ...themes
              .map(CustomTheme.tryParse)
              .nonNulls
              .take(CustomTheme.maxCount),
      ]),
      customThemeId: switch (value['customThemeId']) {
        final String id => id,
        _ => null,
      },
    );
  }
}
