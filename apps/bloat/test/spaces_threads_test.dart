import 'dart:async';

import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:bloat/app/native_widgets.dart';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/core/read_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';

class ThreadFixture extends ControlledBackend
    implements ThreadBackend, WorkspaceBackend {
  @override
  final initialWorkspace = const WorkspaceSnapshot();
  WorkspaceSnapshot? saved;
  final updates = StreamController<RoomListUpdate>();
  final sent = <(String, String, String)>[];
  @override
  Stream<RoomListUpdate> watchRooms() => updates.stream;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    saved = value;
  }

  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int subscription,
    String root, {
    String? eventId,
  }) => watchTimeline(room, subscription);
  @override
  Future<void> sendThreadText(String room, String root, String body) async {
    await sendGate?.future;
    sent.add((room, root, body));
  }

  @override
  Future<void> markThreadRead(
    String room,
    String root,
    String event,
    bool public,
  ) async {}
}

void main() {
  test(
    'Space filtering keeps joined children beyond the former 2000-room cutoff',
    () async {
      final backend = ThreadFixture();
      final controller = ChatController(backend)..start();
      final children = [
        for (var i = 0; i < 2005; i++)
          ChatRoom(id: '!child-$i:test', name: 'Child $i'),
      ];
      backend.updates.add(
        RoomListUpdate(
          status: ConnectionStatus.online,
          rooms: [
            ChatRoom(
              id: '!space:test',
              name: 'Space',
              isSpace: true,
              spaceChildren: children.map((room) => room.id).toList(),
            ),
            ...children,
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      controller.selectSpace('!space:test');
      expect(
        controller.visibleRooms.map((room) => room.id),
        children.map((room) => room.id),
      );
      await controller.dispose();
      await backend.updates.close();
    },
  );
  testWidgets(
    'a visible thread tail reports its own live end and event exposure',
    (tester) async {
      final backend = ThreadFixture();
      final controller = ChatController(backend)..start();
      await controller.openThread(firstRoom, r'$root');
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: [
            ChatMessage(
              id: 'reply-row',
              eventId: r'$reply',
              threadRootId: r'$root',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Thread text',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
      await tester.pump();
      final layout = TimelineLayout();
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: CupertinoPageScaffold(
            child: ConversationView(
              controller: controller,
              state: controller.timeline.value,
              layout: layout,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('message-body-reply-row')),
        findsOneWidget,
      );
      expect(controller.viewAtLiveEnd.value, isTrue);
      expect(controller.timeline.value.threadRootId, r'$root');
      expect(
        controller.visibility.value.messages.map((s) => s.eventId),
        contains(r'$reply'),
      );
      await tester.pumpWidget(const SizedBox());
      layout.dispose();
      await tester.runAsync(() async {
        await controller.dispose();
        await backend.updates.close();
      });
    },
  );

  test('viewing a thread preserves the main-room unread gap and ordering', () {
    final tracker = ReadTracker({});
    const room = ChatRoom(
      id: '!room:test',
      name: 'Room',
      unreadCount: 3,
      latestEventId: r'$last',
      fullyReadEventId: r'$base',
      readEventId: r'$base',
    );
    ChatMessage message(String id) => ChatMessage(
      id: id,
      eventId: id,
      senderId: '@other:test',
      senderName: 'Other',
      body: id,
      timestamp: DateTime(2026),
    );
    tracker.roomUpdate(room);
    tracker.timelineUpdate(
      TimelineState(
        room: room,
        readStartKnown: true,
        fullyReadEventId: r'$base',
        readEventId: r'$base',
        messages: [
          for (final id in [r'$base', r'$unseen', r'$thread', r'$last'])
            message(id),
        ],
      ),
    );
    tracker.timelineUpdate(
      TimelineState(
        room: room,
        threadRootId: r'$base',
        readStartKnown: true,
        fullyReadEventId: r'$thread',
        messages: [message(r'$base'), message(r'$thread')],
      ),
    );
    tracker.recordVisible(
      room.id,
      const MessageVisibility(r'$thread', 0, 1, 1),
    );
    expect(tracker.forRoom(room.id)!.fullyRead, r'$base');
    expect(tracker.forRoom(room.id)!.pending, isFalse);
    expect(tracker.forRoom(room.id)!.seen, isNull);
    expect(tracker.locallyViewed(room.id, r'$unseen'), isFalse);
    expect(tracker.project(room).unreadCount, 2);
    tracker.dispose();
  });
  test('pending thread receipts survive restart separately and stale acknowledgements preserve newer reads', () async {
    final backend = ThreadFixture();
    final controller = ChatController(backend)..start();
    controller.recordThreadRead(firstRoom.id, r'$root', r'$first');
    final key = conversationKey(firstRoom.id, r'$root');
    final previous = controller.threadReads.value[key]!;
    controller.recordThreadRead(firstRoom.id, r'$root', r'$second');
    controller.acknowledgeThreadRead(key, previous);
    await controller.flushLocalState();
    final restored = WorkspaceSnapshot.fromJson(backend.saved!.toJson());
    expect(restored.threadReads[key]!.eventId, r'$second');
    expect(restored.readProgress, isEmpty);
    await controller.dispose();
    await backend.updates.close();
  });

  test('nested and cyclic spaces filter joined rooms without navigation or read mutation', () async {
    final backend = ThreadFixture();
    final controller = ChatController(backend)..start();
    backend.updates.add(
      const RoomListUpdate(
        status: ConnectionStatus.online,
        rooms: [
          firstRoom,
          secondRoom,
          ChatRoom(
            id: '!space:test',
            name: 'Space',
            isSpace: true,
            spaceChildren: ['!nested:test', '!missing:test'],
          ),
          ChatRoom(
            id: '!nested:test',
            name: 'Nested',
            isSpace: true,
            spaceChildren: ['!space:test', '!first:test'],
          ),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await controller.selectRoom(secondRoom);
    controller.saveDraft(secondRoom.id, 'main draft');
    final generation = controller.timelineGeneration;
    controller.selectSpace('!space:test');
    expect(controller.visibleRooms.map((r) => r.id), [firstRoom.id]);
    expect(controller.selection.value?.id, secondRoom.id);
    expect(controller.timelineGeneration, generation);
    expect(controller.draftFor(secondRoom.id), 'main draft');
    await controller.flushLocalState();
    expect(
      WorkspaceSnapshot.fromJson(backend.saved!.toJson()).selectedSpaceId,
      '!space:test',
    );
    await controller.dispose();
    await backend.updates.close();
  });
  test('thread navigation preserves distinct main and thread drafts and concurrent edits', () async {
    final backend = ThreadFixture();
    final controller = ChatController(backend)..start();
    controller.saveDraft(firstRoom.id, 'main');
    await controller.openThread(firstRoom, r'$root');
    final key = controller.timeline.value.draftKey;
    expect(key, conversationKey(firstRoom.id, r'$root'));
    expect(controller.timeline.value.isReadContext, isTrue);
    controller.saveDraft(key, 'thread');
    backend.sendGate = Completer<void>();
    final send = controller.submitMessage(
      firstRoom.id,
      'thread',
      draftKey: key,
      threadRootId: r'$root',
    );
    controller.saveDraft(key, 'new thread text');
    await controller.selectRoom(secondRoom);
    backend.sendGate!.complete();
    await send;
    expect(controller.draftFor(key), 'new thread text');
    expect(controller.draftFor(firstRoom.id), 'main');
    expect(backend.sent, [(firstRoom.id, r'$root', 'thread')]);
    await controller.openThread(firstRoom, r'$root');
    expect(
      controller.composerTextFor(controller.timeline.value.draftKey),
      'new thread text',
    );
    await controller.dispose();
    await backend.updates.close();
  });
}
