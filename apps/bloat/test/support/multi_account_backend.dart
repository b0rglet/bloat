import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/models.dart';

import '../cached_search_widget_test.dart' show SearchFake;
import 'room_notification_backend.dart';

const sharedRoom = ChatRoom(
  id: '!shared:test',
  name: 'Shared conversation',
  notificationMode: RoomNotificationMode.allMessages,
);
const sharedSpace = ChatRoom(
  id: '!space:test',
  name: 'Shared Space',
  isSpace: true,
  spaceChildren: ['!shared:test'],
);

class MultiAccountBackend extends RoomNotificationTestBackend
    implements CachedSearchBackend, EventNavigationBackend {
  MultiAccountBackend(this.accountUser) {
    joined = [sharedRoom, sharedSpace];
    invites = [];
  }
  final String accountUser;
  final search = SearchFake();
  final focused = <(String, String)>[];
  @override
  String get userId => accountUser;
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => search.searchCachedMessages(
    query,
    roomId: roomId,
    oldestFirst: oldestFirst,
  );
  @override
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  ) {
    focused.add((roomId, eventId));
    return Stream.value(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: 0,
        messages: [
          ChatMessage(
            id: eventId,
            eventId: eventId,
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Search target',
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
  }

  @override
  Future<bool> loadNewer(int subscriptionId) async => false;
  @override
  Future<MessageLocation> resolveMessageLink(String link) async =>
      throw UnimplementedError();
}
