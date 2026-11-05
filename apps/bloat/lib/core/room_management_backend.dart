import 'models.dart';

class RoomChange {
  const RoomChange({required this.revision, this.room});
  final int revision;
  final ChatRoom? room;
}

abstract interface class RoomManagementBackend {
  Future<RoomChange> startDirectMessage(String user);
  Future<RoomChange> joinRoom(String target);
  Future<RoomChange> acceptInvitation(String roomId);
  Future<RoomChange> declineInvitation(String roomId);
  Future<RoomChange> leaveRoom(String roomId);
}

class RoomActionState {
  const RoomActionState({this.operation, this.error});
  final String? operation, error;
  bool get busy => operation != null;
}
