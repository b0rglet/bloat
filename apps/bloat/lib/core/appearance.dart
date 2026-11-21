import 'package:flutter/foundation.dart';

import 'conversation_cache.dart';

enum BloatPalette {
  light('Light'),
  dark('Dark'),
  oneDarkVivid('One Dark Vivid'),
  green('Green'),
  orange('Orange');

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

enum MessageDensity { compact, comfortable }

enum SendKey { enter, modifiedEnter }

enum ClockFormat { twentyFourHour, twelveHour, system }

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
    this.showMessageDates = true,
    this.showMessageSeconds = true,
    this.clockFormat = ClockFormat.twentyFourHour,
  }) : assert(messageTextSize >= 11 && messageTextSize <= 22);

  final BloatPalette palette;
  final bool reduceTransparency, reduceMotion;
  final double messageTextSize;
  final MessageDensity density;
  final ConversationCacheLimit conversationCacheLimit;
  final SendKey sendKey;
  final bool showInlineImages, showMessageDates, showMessageSeconds;
  final ClockFormat clockFormat;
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
    bool? showMessageDates,
    bool? showMessageSeconds,
    ClockFormat? clockFormat,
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
    showMessageDates: showMessageDates ?? this.showMessageDates,
    showMessageSeconds: showMessageSeconds ?? this.showMessageSeconds,
    clockFormat: clockFormat ?? this.clockFormat,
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
    'showMessageDates': showMessageDates,
    'showMessageSeconds': showMessageSeconds,
    'clockFormat': clockFormat.name,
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
      showMessageDates: value['showMessageDates'] as bool? ?? true,
      showMessageSeconds: value['showMessageSeconds'] as bool? ?? true,
      clockFormat:
          ClockFormat.values
              .where((format) => format.name == value['clockFormat'])
              .firstOrNull ??
          ClockFormat.twentyFourHour,
    );
  }
}
