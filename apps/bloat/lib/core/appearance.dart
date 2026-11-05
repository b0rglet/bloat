import 'package:flutter/foundation.dart';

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

/// App preferences only; rendering and platform preferences stay outside storage.
@immutable
class AppearancePreferences {
  const AppearancePreferences({
    this.palette = BloatPalette.dark,
    this.reduceTransparency = false,
    this.reduceMotion = false,
    this.messageTextSize = 14,
    this.density = MessageDensity.compact,
    this.sendKey = SendKey.enter,
  }) : assert(messageTextSize >= 11 && messageTextSize <= 22);

  final BloatPalette palette;
  final bool reduceTransparency, reduceMotion;
  final double messageTextSize;
  final MessageDensity density;
  final SendKey sendKey;
  double get rowPadding => density == MessageDensity.compact ? 3 : 6;

  AppearancePreferences copyWith({
    BloatPalette? palette,
    bool? reduceTransparency,
    bool? reduceMotion,
    double? messageTextSize,
    MessageDensity? density,
    SendKey? sendKey,
  }) => AppearancePreferences(
    palette: palette ?? this.palette,
    reduceTransparency: reduceTransparency ?? this.reduceTransparency,
    reduceMotion: reduceMotion ?? this.reduceMotion,
    messageTextSize: messageTextSize ?? this.messageTextSize,
    density: density ?? this.density,
    sendKey: sendKey ?? this.sendKey,
  );

  Map<String, Object> toJson() => {
    'palette': palette.name,
    'reduceTransparency': reduceTransparency,
    'reduceMotion': reduceMotion,
    'messageTextSize': messageTextSize,
    'density': density.name,
    'sendKey': sendKey.name,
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
    );
  }
}
