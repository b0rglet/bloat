import 'models.dart';

abstract interface class MessageActionsBackend {
  /// Uses an opaque row handle, or the selected thread's stable root ID when
  /// that root is borrowed from the main pane and outside the side window.
  Future<void> replyMessage(String roomId, String messageId, String body);
  Future<void> editMessage(String roomId, String messageId, String body);
  Future<void> toggleReaction(String roomId, String messageId, String key);
  Future<void> redactMessage(String roomId, String messageId);
  Future<void> cancelMessage(String roomId, String transactionId);
  Future<void> fetchReplyDetails(String roomId, String messageId);
}

abstract interface class LatestEditBackend {
  Future<({String? eventId, String? next})> latestEditPage(
    String room, {
    String? threadRoot,
    String? from,
  });
}

enum CompositionKind { reply, edit }

class MessageComposition {
  MessageComposition(
    this.kind,
    this.target, {
    Object? intent,
    this.targetLoaded = true,
  }) : intent = intent ?? Object();
  final CompositionKind kind;
  final ChatMessage target;
  final Object intent;
  final bool targetLoaded;
}
