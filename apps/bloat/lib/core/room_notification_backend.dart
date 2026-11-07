import 'room_management_backend.dart';

/// Account notification rules are owned and synchronized by the Matrix SDK.
abstract interface class RoomNotificationBackend {
  Future<RoomChange> setRoomMuted(String roomId, bool muted);
}
