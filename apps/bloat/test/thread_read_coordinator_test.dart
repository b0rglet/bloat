import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'support/generic_platform.dart';

class ThreadReadsFixture extends ReadTestBackend implements ThreadBackend {
  ThreadReadsFixture({super.initialWorkspace});
  bool offline = true;
  final threadCalls = <(String, String, String, bool)>[];
  @override
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String root, {
    String? eventId,
  }) => watchTimeline(roomId, subscriptionId);
  @override
  Future<void> sendThreadText(String roomId, String root, String body) async {}
  @override
  Future<void> markThreadRead(
    String roomId,
    String root,
    String event,
    bool public,
  ) async {
    threadCalls.add((roomId, root, event, public));
    if (offline) throw const ChatFailure('Offline', retryable: true);
  }
}

class ConcurrentReadFixture extends ThreadReadsFixture
    implements ConcurrentTimelineBackend {
  final view = ThreadReadsFixture()..offline = false;
  @override
  Future<ChatBackend> createTimelineView() async => view;
}

void main() {
  useGenericPlatform();
  test('an observed departure releases only the departed room’s pending thread reads', () async {
    final backend = ThreadReadsFixture();
    final chat = ChatController(backend)..start();
    try {
      final room = backend.current;
      backend.roomStream.add(
        RoomListUpdate(rooms: [room], status: ConnectionStatus.online),
      );
      await Future<void>.delayed(Duration.zero);
      chat.recordThreadRead(room.id, r'$root', r'$seen');
      expect(
        chat.threadReads.value.values.map((p) => p.roomId),
        contains(room.id),
      );
      backend.roomStream.add(
        const RoomListUpdate(rooms: [], status: ConnectionStatus.online),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        chat.threadReads.value.values.map((p) => p.roomId),
        isNot(contains(room.id)),
      );
    } finally {
      await chat.dispose();
      await backend.roomStream.close();
    }
  });
  test('cold restore retries a persisted thread receipt without opening or reading a room', () async {
    final key = conversationKey('!restored:test', r'$root');
    final backend = ThreadReadsFixture(
      initialWorkspace: WorkspaceSnapshot(
        threadReads: {
          key: const ThreadReadPosition('!restored:test', r'$root', r'$seen'),
          conversationKey('!left:test', r'$old'): const ThreadReadPosition(
            '!left:test',
            r'$old',
            r'$old-reply',
          ),
        },
      ),
    )..offline = false;
    final main = ChatController(backend)..start();
    final desktop = TestDesktop()
      ..current = const DesktopStatus(permission: 'denied', focused: false);
    final reads = ReadCoordinator(main, desktop: desktop);
    try {
      await reads.start();
      backend.roomStream.add(
        RoomListUpdate(
          rooms: [const ChatRoom(id: '!restored:test', name: 'Restored')],
          status: ConnectionStatus.online,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(backend.threadCalls, [
        ('!restored:test', r'$root', r'$seen', false),
      ]);
      expect(main.threadReads.value, isEmpty);
      expect(main.selection.value, isNull);
      expect(main.visibility.value.messages, isEmpty);
      expect(backend.calls, isEmpty);
      await main.flushLocalState();
      expect(backend.saved!.threadReads, isEmpty);
    } finally {
      await reads.dispose();
      await main.dispose();
      await backend.roomStream.close();
      await desktop.eventStream.close();
    }
  });
  test('side-pane exposure sends thread receipts through the parent without reading room gaps', () async {
    Future<void> waitForRead(bool Function() observed) async {
      final clock = Stopwatch()..start();
      while (!observed()) {
        if (clock.elapsed >= const Duration(seconds: 10)) {
          fail('Timed out waiting for read progress.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    final backend = ConcurrentReadFixture()..offline = false;
    backend.current = const ChatRoom(
      id: '!concurrent:test',
      name: 'Room',
      unreadCount: 2,
      readEventId: r'$base',
      fullyReadEventId: r'$base',
      latestEventId: r'$tail',
    );
    final main = ChatController(backend)..start();
    final desktop = TestDesktop()
      ..current = const DesktopStatus(permission: 'denied', focused: true);
    final reads = ReadCoordinator(main, desktop: desktop);
    ChatMessage message(String id) => ChatMessage(
      id: id,
      eventId: id,
      senderId: '@peer:test',
      senderName: 'Peer',
      body: id,
      timestamp: DateTime(2026),
    );
    try {
      backend.roomStream.add(
        RoomListUpdate(
          rooms: [backend.current],
          status: ConnectionStatus.online,
        ),
      );
      await main.selectRoom(backend.current);
      backend.timelines[main.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: main.timelineGeneration,
          sequence: 0,
          readStartKnown: true,
          readEventId: r'$base',
          fullyReadEventId: r'$base',
          messages: [
            message(r'$base'),
            message(r'$gap'),
            message(r'$origin'),
            message(r'$tail'),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await reads.start();
      await main.openThread(backend.current, r'$origin');
      final pane = main.threadPanel.value!;
      backend.view.timelines[pane.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: 0,
          messages: [message(r'$origin'), message(r'$thread')],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      // The separately rendered original participates in read exposure only
      // for the active pane, current generation, and observed body coverage.
      pane.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: pane.timelineGeneration,
      );
      pane.reportSupplementalVisibility(
        ConversationVisibility(
          roomId: backend.current.id,
          generation: pane.timelineGeneration - 1,
          messages: const [MessageVisibility(r'$origin', 0, 1, 1)],
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(backend.threadCalls, isEmpty);
      pane.reportSupplementalVisibility(
        ConversationVisibility(
          roomId: backend.current.id,
          generation: pane.timelineGeneration,
          messages: const [MessageVisibility(r'$origin', 0, .4, 1)],
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(main.reads.locallyViewed(backend.current.id, r'$origin'), isFalse);
      expect(backend.threadCalls, isEmpty);
      pane.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: pane.timelineGeneration,
        messages: const [MessageVisibility(r'$thread', 0, 1, 1)],
      );
      await waitForRead(() => backend.threadCalls.isNotEmpty);
      expect(backend.threadCalls, [
        (backend.current.id, r'$origin', r'$thread', false),
      ]);
      // The original becomes fully visible after a later reply was already
      // read. Record its coverage without moving the thread receipt backward.
      pane.reportSupplementalVisibility(
        ConversationVisibility(
          roomId: backend.current.id,
          generation: pane.timelineGeneration,
          messages: const [MessageVisibility(r'$origin', 0, 1, 1)],
        ),
      );
      await waitForRead(
        () => main.reads.locallyViewed(backend.current.id, r'$origin'),
      );
      expect(main.reads.locallyViewed(backend.current.id, r'$origin'), isTrue);
      // A misdirected room receipt would only be sent once the read timer
      // fires after the view; check again well past it.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(backend.threadCalls.length, 1);
      expect(backend.view.threadCalls, isEmpty);
      expect(backend.calls, isEmpty);
      expect(backend.view.calls, isEmpty);
      expect(main.reads.forRoom(backend.current.id)!.fullyRead, r'$base');
      expect(main.reads.locallyViewed(backend.current.id, r'$gap'), isFalse);
      expect(main.reads.locallyViewed(backend.current.id, r'$thread'), isTrue);
      expect(main.reads.forRoom(backend.current.id)!.pending, isFalse);
      final reveal = main.obscureConversation();
      pane.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: pane.timelineGeneration,
        messages: const [MessageVisibility(r'$base', 0, 1, 1)],
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(backend.threadCalls.length, 1);
      await main.closeThread();
      reveal();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(backend.threadCalls.length, 1);
    } finally {
      await reads.dispose();
      await main.dispose();
      await backend.roomStream.close();
      await backend.view.roomStream.close();
      await desktop.eventStream.close();
    }
  });

  test('viewed thread receipts persist before sending, retry offline and never issue room receipts', () async {
    final backend = ThreadReadsFixture();
    final controller = ChatController(backend)..start();
    final desktop = TestDesktop()
      ..current = const DesktopStatus(permission: 'denied', focused: true);
    final coordinator = ReadCoordinator(controller, desktop: desktop);
    try {
      await coordinator.start();
      backend.roomStream.add(
        RoomListUpdate(
          rooms: [backend.current],
          status: ConnectionStatus.online,
        ),
      );
      await controller.openThread(backend.current, r'$root');
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: [
            ChatMessage(
              id: 'row',
              eventId: r'$reply',
              threadRootId: r'$root',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Hello',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      controller.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: controller.timelineGeneration,
        messages: const [MessageVisibility(r'$reply', 0, 1, 1)],
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await Future<void>.delayed(Duration.zero);
      expect(backend.threadCalls, [
        (backend.current.id, r'$root', r'$reply', false),
      ]);
      expect(backend.calls, isEmpty);
      expect(
        WorkspaceSnapshot.fromJson(backend.saved!.toJson())
            .threadReads
            .values
            .single
            .eventId,
        r'$reply',
      );
      expect(
        controller.reads.forRoom(backend.current.id)!.fullyRead,
        backend.current.fullyReadEventId,
      );
      backend.offline = false;
      await Future<void>.delayed(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(backend.threadCalls.length, 2);
      expect(controller.threadReads.value, isEmpty);
      expect(backend.calls, isEmpty);
      await controller.flushLocalState();
      expect(backend.saved!.threadReads, isEmpty);
    } finally {
      await coordinator.dispose();
      await controller.dispose();
      await backend.roomStream.close();
      await desktop.eventStream.close();
    }
  });

  // Reply in thread on a message without replies shows only that message.
  // Synapse refuses a thread receipt on a root without replies, which left
  // the thread unread and the read-progress banner up.
  test('viewing only a thread root sends no thread receipt', () async {
    final backend = ThreadReadsFixture()..offline = false;
    final controller = ChatController(backend)..start();
    final desktop = TestDesktop()
      ..current = const DesktopStatus(permission: 'denied', focused: true);
    final coordinator = ReadCoordinator(controller, desktop: desktop);
    try {
      await coordinator.start();
      backend.roomStream.add(
        RoomListUpdate(
          rooms: [backend.current],
          status: ConnectionStatus.online,
        ),
      );
      await controller.openThread(backend.current, r'$root');
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: [
            ChatMessage(
              id: 'root',
              eventId: r'$root',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Anyone around?',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      controller.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: controller.timelineGeneration,
        messages: const [MessageVisibility(r'$root', 0, 1, 1)],
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(backend.threadCalls, isEmpty);
      expect(controller.threadReads.value, isEmpty);
      expect(controller.readWarning.value, isNull);
    } finally {
      await coordinator.dispose();
      await controller.dispose();
      await backend.roomStream.close();
      await desktop.eventStream.close();
    }
  });

  test('a saved thread position on its root is dropped when restored', () {
    final restored = WorkspaceSnapshot.fromJson(
      WorkspaceSnapshot(
        threadReads: {
          conversationKey('!a:test', r'$lonely'): const ThreadReadPosition(
            '!a:test',
            r'$lonely',
            r'$lonely',
          ),
          conversationKey('!a:test', r'$root'): const ThreadReadPosition(
            '!a:test',
            r'$root',
            r'$reply',
          ),
        },
      ).toJson(),
    );
    expect(restored.threadReads.values.map((p) => p.eventId), [r'$reply']);
  });
}
