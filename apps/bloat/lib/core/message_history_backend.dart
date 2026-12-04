/// One version of an edited message: the original, or an edit by its sender.
class MessageVersion {
  const MessageVersion({
    required this.body,
    this.formattedBody,
    required this.timestamp,
  });
  final String body;
  final String? formattedBody;
  final DateTime timestamp;
}

/// A backend that can list a message's earlier versions.
abstract interface class EditHistoryBackend {
  /// Every version of the message [eventId] in [roomId], oldest first: the
  /// original, then each edit by its sender.
  Future<List<MessageVersion>> editHistory(String roomId, String eventId);
}

/// A backend that can keep what removed messages said on this device.
abstract interface class DeletedMessagesBackend {
  /// Keeps, from now on, what each message said when it is removed, and shows
  /// it with the removed message. Turning it off erases everything kept.
  Future<void> setKeepDeletedMessages(bool keep);
}
