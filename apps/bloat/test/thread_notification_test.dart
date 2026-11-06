import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;

void main() {
  late NotificationTestBackend backend;
  late ChatController controller;
  late TestDesktop desktop;
  late NotificationCoordinator notifications;
  final now = DateTime(2026, 11, 5, 12);
  IncomingMessageNotification incoming(
    String id, {
    String? root,
    String? body = 'Message',
  }) => IncomingMessageNotification(
    roomId: firstRoom.id,
    eventId: id,
    threadRootId: root,
    roomName: firstRoom.name,
    senderId: '@peer:test',
    senderName: 'Peer',
    timestamp: now,
    body: body,
    noisy: true,
    highlighted: true,
  );
  ChatMessage row(String id, {String? root}) => ChatMessage(
    id: 'row-$id',
    eventId: id,
    threadRootId: root,
    senderId: '@peer:test',
    senderName: 'Peer',
    body: 'Message',
    timestamp: now,
    highlighted: true,
    notifiable: true,
  );
  Future<void> focus(bool focused) async {
    desktop.current = DesktopStatus(
      permission: 'authorized',
      focused: focused,
      preferences: const NotificationPreferences(enabled: true),
    );
    await notifications.refresh();
  }

  Future<void> start() async {
    controller.start();
    await notifications.start();
    await controller.selectRoom(firstRoom);
  }

  setUp(() {
    backend = NotificationTestBackend();
    controller = ChatController(backend);
    desktop = TestDesktop();
    notifications = NotificationCoordinator(
      controller,
      desktop: desktop,
      now: () => now,
    );
  });
  tearDown(() async {
    await notifications.dispose();
    await controller.dispose();
    await backend.incoming.close();
    await desktop.eventStream.close();
  });

  testWidgets(
    'main live end suppresses main messages but preserves hidden thread mentions',
    (tester) async {
      await start();
      await focus(true);
      final generation = controller.timelineGeneration;
      backend.timelines[generation]!.add(
        TimelineBatch(
          subscriptionId: generation,
          sequence: 0,
          messages: [
            row(r'$main'),
            row(r'$reply', root: r'$old-root'),
          ],
        ),
      );
      await tester.pump();
      expect(controller.timeline.value.messages.map((m) => m.eventId), [
        r'$main',
      ]);
      expect(controller.threadPanel.value, isNull);
      controller.viewAtLiveEnd.value = true;
      backend.incoming.add(incoming(r'$reply', root: r'$old-root'));
      backend.incoming.add(incoming(r'$main-new'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$reply');
      expect(desktop.delivered.single['room'], firstRoom.id);
      expect(
        desktop.delivered.single['visibilityTarget'],
        conversationKey(firstRoom.id, r'$old-root'),
      );
      expect(controller.reads.locallyViewed(firstRoom.id, r'$reply'), isFalse);
      expect(desktop.calls.where((c) => c.$1 == 'view').last.$2, {
        'targets': [firstRoom.id],
      });
    },
  );

  for (final threadFirst in [true, false]) {
    testWidgets(
      'unfocused main and thread bursts both reach native when main arrives ${threadFirst ? 'after' : 'before'} the reply',
      (tester) async {
        await start();
        controller.viewAtLiveEnd.value = true;
        final events = [
          incoming(r'$reply', root: r'$root'),
          incoming(r'$main'),
        ];
        for (final event in threadFirst ? events : events.reversed) {
          backend.incoming.add(event);
        }
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          desktop.delivered.map((v) => v['event']),
          unorderedEquals([r'$reply', r'$main']),
        );
        expect(
          desktop.delivered.map((v) => v['visibilityTarget']),
          unorderedEquals([
            conversationKey(firstRoom.id, r'$root'),
            firstRoom.id,
          ]),
        );
      },
    );

    testWidgets(
      'focus change preserves a hidden thread bucket when main message arrives ${threadFirst ? 'after' : 'before'} it',
      (tester) async {
        await start();
        controller.viewAtLiveEnd.value = true;
        final events = [
          incoming(r'$reply', root: r'$root'),
          incoming(r'$main'),
        ];
        for (final event in threadFirst ? events : events.reversed) {
          backend.incoming.add(event);
        }
        await focus(true);
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered.map((v) => v['event']), [r'$reply']);
      },
    );
  }

  testWidgets(
    'encrypted main messages are suppressed while the main conversation is visible',
    (tester) async {
      await start();
      await focus(true);
      controller.viewAtLiveEnd.value = true;
      backend.incoming.add(incoming(r'$encrypted', body: null));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      expect(
        controller.reads.locallyViewed(firstRoom.id, r'$encrypted'),
        isFalse,
      );
    },
  );

  for (final threadFirst in [true, false]) {
    testWidgets(
      'an encrypted main message preserves the hidden thread bucket when it arrives ${threadFirst ? 'after' : 'before'} the reply',
      (tester) async {
        await start();
        controller.viewAtLiveEnd.value = true;
        final events = [
          incoming(r'$encrypted-reply', root: r'$root', body: null),
          incoming(r'$encrypted-main', body: null),
        ];
        for (final event in threadFirst ? events : events.reversed) {
          backend.incoming.add(event);
        }
        await focus(true);
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered.single['event'], r'$encrypted-reply');
        expect(
          desktop.delivered.single['visibilityTarget'],
          conversationKey(firstRoom.id, r'$root'),
        );
        for (final event in events) {
          expect(
            controller.reads.locallyViewed(firstRoom.id, event.eventId),
            isFalse,
          );
        }
      },
    );
  }

  testWidgets(
    'independent unseen threads retain one latest card per conversation',
    (tester) async {
      await start();
      await focus(true);
      controller.viewAtLiveEnd.value = true;
      backend.incoming.add(incoming(r'$one', root: r'$first-root'));
      backend.incoming.add(incoming(r'$two', root: r'$second-root'));
      backend.incoming.add(incoming(r'$three', root: r'$first-root'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((v) => v['event']), [r'$two', r'$three']);
      expect(desktop.delivered.map((v) => v['visibilityTarget']), [
        conversationKey(firstRoom.id, r'$second-root'),
        conversationKey(firstRoom.id, r'$first-root'),
      ]);
    },
  );

  testWidgets(
    'thread read coverage clears only that marker and preserves another unseen thread',
    (tester) async {
      await start();
      await focus(true);
      controller.viewAtLiveEnd.value = true;
      backend.incoming.add(incoming(r'$viewed', root: r'$one'));
      backend.incoming.add(incoming(r'$unseen', root: r'$two'));
      controller.reads.roomUpdate(firstRoom);
      controller.reads.recordThreadViewed(
        firstRoom.id,
        row(r'$viewed', root: r'$one'),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((v) => v['event']), [r'$unseen']);
      final cleared = desktop.calls
          .where((c) => c.$1 == 'clearEvents')
          .expand((c) => c.$2!['events'] as List);
      expect(cleared, contains(r'$viewed'));
      expect(cleared, isNot(contains(r'$unseen')));
    },
  );

  testWidgets('leaving a room cancels every pending thread bucket', (
    tester,
  ) async {
    await start();
    backend.incoming.add(incoming(r'$one', root: r'$one-root'));
    backend.incoming.add(incoming(r'$two', root: r'$two-root'));
    controller.rooms.value = controller.rooms.value
        .where((room) => room.id != firstRoom.id)
        .toList();
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.delivered, isEmpty);
    expect(desktop.calls.where((c) => c.$1 == 'clearRoom').last.$2, {
      'room': firstRoom.id,
    });
  });
}
