import 'package:flutter/foundation.dart';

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
/// How many accounts still hold deleted messages' text after Show deleted
/// messages was turned off, because erasing it failed. The app keeps it and
/// tries again; Settings shows it.
final unerasedDeletedMessages = ValueNotifier<int>(0);

abstract interface class DeletedMessagesBackend {
  /// Keeps, from now on, what each message said when it is removed, and shows
  /// it with the removed message. Turning it off erases everything kept.
  Future<void> setKeepDeletedMessages(bool keep);
}

/// An account that can tell its server whether it is online.
abstract interface class PresenceBackend {
  /// Whether syncs mark this account online, with a last-active time, for
  /// people who share a room with it. Off until turned on.
  Future<void> setSharePresence(bool share);
}
