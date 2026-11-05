import 'package:flutter/foundation.dart';

import 'persistence_bounds.dart';

/// A message's top relative to the viewport. No message content is persisted.
/// Event IDs survive native timeline reconstruction; row IDs also cover local
/// echoes and the account-free preview.
@immutable
class ScrollAnchor {
  const ScrollAnchor({
    required this.messageId,
    this.eventId,
    required this.top,
    required this.pixels,
  });
  final String messageId;
  final String? eventId;
  final double top, pixels;

  bool get isPersistable =>
      timelineIdentityBounds.accepts(messageId) &&
      timelineIdentityBounds.acceptsOptional(eventId) &&
      top.isFinite &&
      top.abs() <= 1000000 &&
      pixels.isFinite &&
      pixels >= 0 &&
      pixels <= 10000000;

  Map<String, Object?> toJson() => {
    'message': messageId,
    'event': eventId,
    'top': top,
    'pixels': pixels,
  };

  factory ScrollAnchor.fromJson(Map<String, dynamic> json) {
    final value = ScrollAnchor(
      messageId: json['message'] as String,
      eventId: json['event'] as String?,
      top: (json['top'] as num).toDouble(),
      pixels: (json['pixels'] as num).toDouble(),
    );
    if (!value.isPersistable) {
      throw const FormatException('Invalid saved scroll position.');
    }
    return value;
  }

  @override
  bool operator ==(Object other) =>
      other is ScrollAnchor &&
      messageId == other.messageId &&
      eventId == other.eventId &&
      top == other.top &&
      pixels == other.pixels;
  @override
  int get hashCode => Object.hash(messageId, eventId, top, pixels);
}
