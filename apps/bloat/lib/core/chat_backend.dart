import 'models.dart';

abstract interface class ChatBackend {
  String get userId;
  bool get isPreview;

  Stream<RoomListUpdate> watchRooms();
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId);
  Future<void> closeTimeline(int subscriptionId);
  Future<void> sendText(String roomId, String body);
  Future<void> retryMessage(String roomId, String transactionId);

  /// Returns true when the beginning of history has been reached.
  Future<bool> loadEarlier(int subscriptionId);

  /// Failures after server revocation use LogoutCleanupFailure, so the app can
  /// detach the revoked owner and retry local cleanup without restoring chat.
  Future<void> logout();
  Future<void> shutdown();
}
