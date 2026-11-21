import 'models.dart';

class MessageLocation {
  const MessageLocation({required this.roomId, this.eventId});
  final String roomId;
  final String? eventId;
}

/// SDK event-context operations. Opening a context never joins a room.
abstract interface class EventNavigationBackend {
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  );
  Future<bool> loadNewer(int subscriptionId);
  Future<MessageLocation> resolveMessageLink(String link);
}
