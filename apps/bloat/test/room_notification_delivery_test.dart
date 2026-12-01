import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;

void main() {
  late NotificationTestBackend backend;
  late ChatController controller;
  late TestDesktop desktop;
  late NotificationCoordinator coordinator;
  final now = DateTime(2026, 11, 7, 12);
  void settings(RoomNotificationMode mode) {
    controller.rooms.value = [
      ChatRoom(
        id: firstRoom.id,
        name: firstRoom.name,
        unreadCount: 7,
        notificationCount: 3,
        mentionCount: 2,
        notificationMode: mode,
      ),
      ChatRoom(
        id: secondRoom.id,
        name: secondRoom.name,
        unreadCount: 4,
        notificationCount: 2,
        mentionCount: 1,
        notificationMode: RoomNotificationMode.allMessages,
      ),
    ];
  }

  void incoming(String event, {String? room, String? root}) {
    backend.incoming.add(
      IncomingMessageNotification(
        roomId: room ?? firstRoom.id,
        eventId: event,
        threadRootId: root,
        roomName: 'Fixture room',
        senderId: '@peer:test',
        senderName: 'Peer',
        timestamp: now,
        body: 'Fixture message',
      ),
    );
  }

  setUp(() {
    backend = NotificationTestBackend();
    controller = ChatController(backend);
    desktop = TestDesktop();
    coordinator = NotificationCoordinator(controller, desktop: desktop);
  });
  Future<void> start() async {
    controller.start();
    await coordinator.start();
    controller.reads.remind(firstRoom.id);
    settings(RoomNotificationMode.allMessages);
  }

  tearDown(() async {
    await coordinator.dispose();
    await controller.dispose();
    await backend.incoming.close();
    await desktop.eventStream.close();
  });

  testWidgets(
    'Dock combines distinct thread and room notifications and follows scoped receipts and policy',
    (tester) async {
      await start();
      const one = (root: r'$one', unread: 8, notifications: 4, mentions: 2);
      const two = (root: r'$two', unread: 3, notifications: 1, mentions: 0);
      Future<void> update(
        List<UnreadThread> threads, {
        bool muted = false,
      }) async {
        controller.rooms.value = [
          ChatRoom(
            id: firstRoom.id,
            name: firstRoom.name,
            notificationCount: 3,
            mentionCount: 1,
            unreadThreads: threads,
            notificationMode: muted
                ? RoomNotificationMode.muted
                : RoomNotificationMode.allMessages,
          ),
          const ChatRoom(
            id: '!other:test',
            name: 'Other',
            notificationCount: 2,
            mentionCount: 1,
          ),
        ];
        await tester.pump(const Duration(milliseconds: 60));
      }

      int count() =>
          desktop.calls.where((c) => c.$1 == 'badge').last.$2!['count'] as int;
      await update([one, two]);
      expect(count(), 10);
      await update([two]);
      expect(count(), 6);
      coordinator.updateEffectivePreferences(
        const NotificationPreferences(enabled: true, mentionsOnly: true),
      );
      await update([one, two]);
      expect(count(), 4);
      await update([one, two], muted: true);
      expect(count(), 1);
    },
  );

  testWidgets(
    'synced mute cancels all conversation buckets and clears cards without changing read data',
    (tester) async {
      await start();
      final read = controller.reads.forRoom(firstRoom.id)!.toJson();
      incoming(r'$main');
      incoming(r'$thread-one', root: r'$one');
      incoming(r'$thread-two', root: r'$two');
      incoming(r'$other', room: secondRoom.id);
      await tester.pump(const Duration(milliseconds: 100));
      settings(RoomNotificationMode.muted);
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((item) => item['event']), [r'$other']);
      // Startup also withdraws any verification card from an earlier run.
      Iterable<Map<String, dynamic>?> roomClears() => desktop.calls
          .where(
            (call) =>
                call.$1 == 'clearRoom' &&
                call.$2?['room'] != NotificationCoordinator.verificationTarget,
          )
          .map((call) => call.$2);
      expect(roomClears(), [
        {'room': firstRoom.id},
      ]);
      expect(desktop.calls.where((call) => call.$1 == 'badge').last.$2, {
        'count': 2,
      });
      expect(controller.rooms.value.first.unreadCount, 7);
      expect(controller.reads.forRoom(firstRoom.id)!.toJson(), read);
      // Repeated snapshots must not keep clearing the same room's OS cards.
      settings(RoomNotificationMode.muted);
      await tester.pump(const Duration(milliseconds: 50));
      expect(roomClears(), hasLength(1));
    },
  );

  testWidgets(
    'unmute never replays cancelled or muted events but admits new notifications',
    (tester) async {
      await start();
      incoming(r'$queued');
      settings(RoomNotificationMode.muted);
      incoming(r'$muted');
      incoming(r'$muted-thread', root: r'$thread');
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      settings(RoomNotificationMode.mentionsAndKeywords);
      incoming(r'$queued');
      incoming(r'$muted');
      incoming(r'$muted-thread', root: r'$thread');
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      incoming(r'$new');
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$new');
      expect(desktop.calls.where((call) => call.$1 == 'badge').last.$2, {
        'count': 5,
      });
    },
  );
}
