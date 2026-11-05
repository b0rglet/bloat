import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';

class LinkedPaneBackend extends PaneBackend implements EventNavigationBackend {
  final focused = <String>[];
  @override
  Future<MessageLocation> resolveMessageLink(String link) async =>
      MessageLocation(roomId: firstRoom.id, eventId: r'$room-message');
  @override
  Stream<TimelineBatch> watchEvent(String room, int sub, String event) {
    focused.add(event);
    return watchTimeline(room, sub);
  }

  @override
  Future<bool> loadNewer(int subscriptionId) async => true;
}

void main() {
  test(
    'revealing the original in a narrow window keeps thread state available',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      // Some SDK projections identify an original with its own root ID. It
      // still belongs to the main conversation, unlike its replies.
      backend.timelines[main.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: main.timelineGeneration,
          sequence: 0,
          messages: [
            ChatMessage(
              id: r'$root',
              eventId: r'$root',
              threadRootId: r'$root',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Original message',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final original = main.timeline.value.messages.single;
      final key = conversationKey(firstRoom.id, r'$root');
      pane.saveDraft(key, 'Preserve this reply');
      main.inspectorCoversMain = true;
      await main.showMessageInConversation(firstRoom, r'$root');
      expect(main.threadSidebarOpen.value, isFalse);
      expect(main.timeline.value.focusEventId, r'$root');
      expect(main.timeline.value.threadRootId, isNull);
      backend.timelines[main.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: main.timelineGeneration,
          sequence: 0,
          messages: [original],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(main.threadSidebarOpen.value, isFalse);
      expect(main.timeline.value.messages.single.eventId, r'$root');
      expect(main.threadPanel.value, same(pane));
      expect(pane.draftFor(key), 'Preserve this reply');
      main.showThreads();
      await main.openThread(firstRoom, r'$root');
      expect(main.threadPanel.value, same(pane));
      expect(pane.draftFor(key), 'Preserve this reply');
      await main.dispose();
    },
  );

  test(
    'Back cancels a pending thread open without closing the overview',
    () async {
      final backend = PaneBackend()..createGate = Completer();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      final opening = main.openThread(firstRoom, r'$pending');
      await Future<void>.delayed(Duration.zero);
      main.showThreads();
      final abandoned = PaneBackend();
      backend.createGate!.complete(abandoned);
      await opening;
      expect(main.threadSidebarOpen.value, isTrue);
      expect(main.threadSidebarPage.value, ThreadSidebarPage.overview);
      expect(main.threadPanel.value, isNull);
      expect(abandoned.shutdowns, 1);
      await main.dispose();
    },
  );

  test(
    'Threads always opens the overview and repeated activation keeps it open',
    () async {
      final main = ChatController(PaneBackend())..start();
      await main.selectRoom(firstRoom);
      main.showThreads();
      main.showThreads();
      expect(main.threadSidebarOpen.value, isTrue);
      expect(main.threadSidebarPage.value, ThreadSidebarPage.overview);
      await main.dispose();
    },
  );

  test(
    'selecting an already open thread keeps its event context and draft',
    () async {
      final main = ChatController(PaneBackend())..start();
      await main.selectRoom(firstRoom);
      await main.openThread(firstRoom, r'$root', eventId: r'$older-reply');
      final pane = main.threadPanel.value!;
      final generation = pane.timelineGeneration;
      final key = conversationKey(firstRoom.id, r'$root');
      pane.saveDraft(key, 'Keep typing');
      main.showThreads();
      await main.openThread(firstRoom, r'$root');
      expect(pane.timelineGeneration, generation);
      expect(pane.timeline.value.focusEventId, r'$older-reply');
      expect(pane.draftFor(key), 'Keep typing');
      await main.dispose();
    },
  );

  test('a room message link from a thread navigates the main pane', () async {
    final backend = LinkedPaneBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    await main.openThread(firstRoom, r'$root');
    final pane = main.threadPanel.value!;
    main.inspectorCoversMain = true;
    await pane.openMessageLink('fixture-link');
    expect(backend.focused, [r'$room-message']);
    expect(main.timeline.value.focusEventId, r'$room-message');
    expect(pane.timeline.value.threadRootId, r'$root');
    expect(main.threadSidebarOpen.value, isFalse);
    expect(main.threadPanel.value, same(pane));
    await main.dispose();
  });
}
