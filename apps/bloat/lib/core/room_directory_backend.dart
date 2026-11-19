import 'room_management_backend.dart';

class RoomPerson {
  const RoomPerson({
    required this.id,
    required this.name,
    required this.membership,
  });
  final String id, name, membership;
}

class RoomDirectory {
  const RoomDirectory({
    required this.name,
    required this.topic,
    required this.encrypted,
    required this.canInvite,
    required this.canSetName,
    required this.canSetTopic,
    required this.total,
    required this.matched,
    required this.members,
    this.nextCursor,
  });
  final String name, topic;
  final bool encrypted, canInvite, canSetName, canSetTopic;
  final int total, matched;
  final List<RoomPerson> members;
  final String? nextCursor;
}

abstract interface class PagedRoomDirectoryBackend {
  Future<RoomDirectory> roomDirectoryPage(
    String roomId, {
    String query = '',
    String? from,
  });
}

abstract interface class RoomDirectoryBackend {
  Future<RoomDirectory> roomDirectory(String roomId, {String query = ''});
  Future<RoomChange> createPrivateRoom(String name, String topic);
  Future<void> inviteRoomMember(String roomId, String user);
  Future<void> setRoomName(String roomId, String name);
  Future<void> setRoomTopic(String roomId, String topic);
}
