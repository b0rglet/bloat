import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/room_notification_backend.dart';

import 'room_backend.dart';

ChatRoom withNotificationMode(ChatRoom room, RoomNotificationMode? mode) =>
    ChatRoom(
      id: room.id,
      name: room.name,
      encrypted: room.encrypted,
      unreadCount: room.unreadCount,
      notificationCount: room.notificationCount,
      mentionCount: room.mentionCount,
      markedUnread: room.markedUnread,
      latestEventId: room.latestEventId,
      readEventId: room.readEventId,
      fullyReadEventId: room.fullyReadEventId,
      notificationMode: mode,
    );

class RoomNotificationTestBackend extends RoomTestBackend
    implements RoomNotificationBackend {
  RoomNotificationTestBackend() {
    joined = [
      for (final room in joined)
        withNotificationMode(room, RoomNotificationMode.mentionsAndKeywords),
    ];
  }

  final sent = <String>[];
  @override
  Future<void> sendText(String roomId, String body) async {
    await super.sendText(roomId, body);
    sent.add('$roomId:$body');
  }

  @override
  Future<RoomChange> setRoomMuted(String roomId, bool muted) async {
    actions.add('mute:$roomId:$muted');
    await actionGate?.future;
    if (failure != null) throw ChatFailure(failure!);
    final room = withNotificationMode(
      joined.firstWhere((room) => room.id == roomId),
      muted
          ? RoomNotificationMode.muted
          : RoomNotificationMode.mentionsAndKeywords,
    );
    joined = [
      for (final current in joined) current.id == roomId ? room : current,
    ];
    revision++;
    if (!updates.isClosed) publish();
    return RoomChange(revision: revision, room: room);
  }
}
