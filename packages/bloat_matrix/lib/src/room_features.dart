/// App-independent projections for room management and discovery.
class MemberActions {
  const MemberActions({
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

class RoomPolicy {
  const RoomPolicy(
    this.join,
    this.history,
    this.editJoin,
    this.editHistory,
    this.editLevels,
    this.notifyRoom,
    this.manageChildren,
    this.pin,
    this.levels,
    this.allowedRooms,
  );
  final String join, history;
  final bool editJoin, editHistory, editLevels, notifyRoom, manageChildren, pin;
  final List<String> levels, allowedRooms;
}

class LinkPreview {
  const LinkPreview(this.title, this.description);
  final String title, description;
}

typedef RoomHighlightPage = ({
  List<({String eventId, String sender, int timestampMs, String? threadRoot})>
  events,
  String? next,
});
