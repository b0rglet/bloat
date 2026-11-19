import 'dart:typed_data';

enum RoomMemberAction { kick, ban, unban, role }

class RoomMemberActions {
  const RoomMemberActions({
    required this.own,
    required this.ignored,
    required this.membership,
    required this.powerLevel,
    required this.ownPowerLevel,
    required this.canKick,
    required this.canBan,
    required this.canUnban,
    required this.canSetPower,
  });
  final bool own, ignored, canKick, canBan, canUnban, canSetPower;
  final String membership, powerLevel, ownPowerLevel;

  bool canGrant(int level) =>
      canSetPower &&
      (ownPowerLevel == 'creator' ||
          level <= (int.tryParse(ownPowerLevel) ?? -1));
}

abstract interface class RoomAdministrationBackend {
  Future<RoomMemberActions> memberActions(String roomId, String userId);
  Future<void> moderateMember(
    String roomId,
    String userId,
    RoomMemberAction action, {
    String reason = '',
    int powerLevel = 0,
  });
  Future<void> setUserIgnored(String userId, bool ignored);
  Future<List<String>> ignoredUsers();
  Future<void> reportMessage(String roomId, String eventId, String reason);
  Future<void> setRoomFavourite(String roomId, bool favourite);
}

class DiscoveredRoom {
  const DiscoveredRoom({
    required this.id,
    required this.name,
    required this.alias,
    required this.topic,
    required this.members,
    required this.joined,
    required this.isSpace,
    required this.joinRule,
    required this.joinTarget,
  });
  final String id, name, alias, topic, joinRule, joinTarget;
  final int members;
  final bool joined, isSpace;
}

class RoomDiscoveryPage {
  const RoomDiscoveryPage({required this.rooms, this.nextBatch});
  final List<DiscoveredRoom> rooms;
  final String? nextBatch;
}

abstract interface class RoomDiscoveryBackend {
  Future<RoomDiscoveryPage> publicRooms(
    String query, {
    String? server,
    String? from,
  });
  Future<RoomDiscoveryPage> spaceHierarchy(String spaceId, {String? from});
}

typedef RoomHighlight = ({
  String eventId,
  String sender,
  int timestampMs,
  String? threadRoot,
});
typedef RoomHighlightPage = ({List<RoomHighlight> events, String? next});

abstract interface class RoomHighlightsBackend {
  Future<RoomHighlightPage> roomHighlights(
    String room, {
    required bool cached,
    String? from,
  });
}

abstract interface class SpaceAvatarBackend {
  Future<Uint8List?> spaceThumbnail(String room, String avatar);
}
