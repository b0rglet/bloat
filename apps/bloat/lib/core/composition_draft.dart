import 'dart:convert';

import 'message_actions_backend.dart';
import 'models.dart';
import 'persistence_bounds.dart';

/// A bounded preview and stable identity, never restored send permissions.
class CompositionDraft {
  const CompositionDraft({
    required this.kind,
    required this.targetId,
    required this.senderId,
    required this.senderName,
    required this.preview,
    required this.text,
    this.eventId,
    this.transactionId,
    this.isOwn = false,
  });
  final CompositionKind kind;
  final String targetId, senderId, senderName, preview, text;
  final String? eventId, transactionId;
  final bool isOwn;

  static bool acceptsTarget(ChatMessage target) =>
      compositionIdentityBounds.accepts(target.id) &&
      compositionIdentityBounds.acceptsOptional(
        target.eventId,
        allowEmpty: true,
      ) &&
      compositionIdentityBounds.acceptsOptional(
        target.transactionId,
        allowEmpty: true,
      ) &&
      compositionIdentityBounds.accepts(target.senderId, allowEmpty: true);

  bool get isPersistable =>
      compositionIdentityBounds.accepts(targetId) &&
      compositionIdentityBounds.acceptsOptional(eventId, allowEmpty: true) &&
      compositionIdentityBounds.acceptsOptional(
        transactionId,
        allowEmpty: true,
      ) &&
      compositionIdentityBounds.accepts(senderId, allowEmpty: true) &&
      utf8.encode(senderName).length <= 512 &&
      utf8.encode(preview).length <= 2048 &&
      utf8.encode(text).length <= 64 * 1024;

  factory CompositionDraft.capture(MessageComposition value, String text) {
    final captured = CompositionDraft(
      kind: value.kind,
      targetId: value.target.id,
      eventId: value.target.eventId,
      transactionId: value.target.transactionId,
      senderId: value.target.senderId,
      senderName: String.fromCharCodes(value.target.senderName.runes.take(128)),
      preview: String.fromCharCodes(value.target.previewBody.runes.take(512)),
      isOwn: value.target.isOwn,
      text: value.kind == CompositionKind.edit ? text : '',
    );
    if (!captured.isPersistable) {
      throw const FormatException('Invalid saved composition.');
    }
    return captured;
  }

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'target': targetId,
    'event': eventId,
    'transaction': transactionId,
    'sender': senderId,
    'name': senderName,
    'preview': preview,
    'text': text,
    'own': isOwn,
  };

  factory CompositionDraft.fromJson(Map<String, dynamic> value) {
    String field(String key, int max) {
      final text = value[key] as String;
      if (utf8.encode(text).length > max) {
        throw const FormatException('Composition is too large.');
      }
      return text;
    }

    String? optional(String key) =>
        value[key] == null ? null : field(key, 4096);
    final id = field('target', 4096);
    if (id.isEmpty) {
      throw const FormatException('Composition target is missing.');
    }
    final captured = CompositionDraft(
      kind: CompositionKind.values.byName(value['kind'] as String),
      targetId: id,
      eventId: optional('event'),
      transactionId: optional('transaction'),
      senderId: field('sender', 4096),
      senderName: field('name', 512),
      preview: field('preview', 2048),
      text: field('text', 64 * 1024),
      isOwn: value['own'] as bool,
    );
    if (!captured.isPersistable) {
      throw const FormatException('Invalid saved composition.');
    }
    return captured;
  }

  MessageComposition restore() => MessageComposition(
    kind,
    ChatMessage(
      id: targetId,
      eventId: eventId,
      transactionId: transactionId,
      senderId: senderId,
      senderName: senderName,
      body: preview,
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      isOwn: isOwn,
    ),
    targetLoaded: false,
  );
}
