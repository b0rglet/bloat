import 'dart:async';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_management_backend.dart';

import '../chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;

const incomingInvite = RoomInvitation(
  id: '!invite:test',
  name: 'Invited conversation',
  inviterId: '@peer:test',
  inviterName: 'Peer',
  encrypted: true,
  isDirect: true,
);
const directRoom = ChatRoom(
  id: '!direct:test',
  name: 'Encrypted DM',
  encrypted: true,
);

class RoomTestBackend extends ControlledBackend
    implements RoomManagementBackend {
  final updates = StreamController<RoomListUpdate>.broadcast(sync: true);
  List<ChatRoom> joined = [firstRoom, secondRoom];
  List<RoomInvitation> invites = [incomingInvite];
  int revision = 0;
  final actions = <String>[];
  Completer<void>? actionGate;
  String? failure;
  @override
  bool get isPreview => false;
  void publish({
    int? asRevision,
    List<ChatRoom>? rooms,
    List<RoomInvitation>? invitations,
  }) => updates.add(
    RoomListUpdate(
      rooms: rooms ?? joined,
      invitations: invitations ?? invites,
      status: ConnectionStatus.online,
      actionRevision: asRevision ?? revision,
    ),
  );
  @override
  Stream<RoomListUpdate> watchRooms() {
    scheduleMicrotask(publish);
    return updates.stream;
  }

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    openedRooms.add(roomId);
    return Stream.value(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: 0,
        messages: [
          ChatMessage(
            id: '$roomId-row',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'A local fixture message',
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
  }

  Future<void> _begin(String action) async {
    actions.add(action);
    await actionGate?.future;
    if (failure != null) throw ChatFailure(failure!);
  }

  RoomChange _joined(ChatRoom room) {
    joined = [...joined.where((value) => value.id != room.id), room];
    invites = invites.where((value) => value.id != room.id).toList();
    revision++;
    publish(); // Exercise snapshots arriving before the action's reply.
    return RoomChange(revision: revision, room: room);
  }

  @override
  Future<RoomChange> startDirectMessage(String user) async {
    await _begin('dm:$user');
    return _joined(directRoom);
  }

  @override
  Future<RoomChange> joinRoom(String target) async {
    await _begin('join:$target');
    return _joined(directRoom);
  }

  @override
  Future<RoomChange> acceptInvitation(String roomId) async {
    await _begin('accept:$roomId');
    return _joined(
      ChatRoom(id: roomId, name: incomingInvite.name, encrypted: true),
    );
  }

  @override
  Future<RoomChange> declineInvitation(String roomId) async {
    await _begin('decline:$roomId');
    invites = invites.where((value) => value.id != roomId).toList();
    revision++;
    publish();
    return RoomChange(revision: revision);
  }

  @override
  Future<RoomChange> leaveRoom(String roomId) async {
    await _begin('leave:$roomId');
    joined = joined.where((value) => value.id != roomId).toList();
    revision++;
    publish();
    return RoomChange(revision: revision);
  }

  @override
  Future<void> shutdown() async {
    unawaited(updates.close());
    await super.shutdown();
  }
}
