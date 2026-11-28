import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/scroll_anchor.dart';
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

class _NotificationPanes extends LinkedPaneBackend {
  @override
  Future<LinkedPaneBackend> createTimelineView() async {
    final view = LinkedPaneBackend();
    views.add(view);
    return view;
  }
}

void main() {
  test('a cold thread notification resolves into a live thread while the room keeps its subscription', () async {
    final backend = _NotificationPanes();
    final main = ChatController(backend)..start();
    addTearDown(main.dispose);
    await main.selectRoom(firstRoom);
    backend.publish(main, 'room');
    final generation = main.timelineGeneration;
    await main.showNotificationMessage(firstRoom, r'$reply');
    await Future<void>.delayed(Duration.zero);
    final lookup = backend.views.single as LinkedPaneBackend;
    expect(lookup.focused, [r'$reply']);
    final reply = ChatMessage(
      id: 'historical-row',
      eventId: r'$reply',
      threadRootId: r'$root',
      senderName: 'Peer',
      senderId: '@peer:test',
      body: 'Thread notification',
      timestamp: DateTime(2026),
    );
    lookup.timelines.values.single.add(
      TimelineBatch(subscriptionId: 1, sequence: 0, messages: [reply]),
    );
    await Future<void>.delayed(Duration.zero);
    expect(lookup.shutdowns, 1);
    final pane = main.threadPanel.value!;
    expect(main.timelineGeneration, generation);
    expect(pane.timeline.value.threadRootId, r'$root');
    expect(pane.timeline.value.isHistorical, isFalse);
    expect(pane.messageReveal.value?.eventId, r'$reply');
    final view = backend.views.last;
    view.publish(pane, 'reply');
    view.publish(pane, 'next-reply', sequence: 1);
    expect(pane.timeline.value.messages.last.eventId, r'$next-reply');
    backend.publish(main, 'next-room', sequence: 1);
    expect(main.timeline.value.messages.last.eventId, r'$next-room');
  });

  test('opening another thread cancels a pending notification lookup and releases its view slot', () async {
    final backend = _NotificationPanes();
    final main = ChatController(backend)..start();
    addTearDown(main.dispose);
    await main.selectRoom(firstRoom);
    backend.publish(main, 'room');
    await main.showNotificationMessage(firstRoom, r'$slow');
    await Future<void>.delayed(Duration.zero);
    final lookup = backend.views.single;
    await main
        .openThread(firstRoom, r'$chosen')
        .timeout(const Duration(seconds: 2));
    expect(lookup.shutdowns, 1);
    expect(lookup.timelines.values.single.hasListener, isFalse);
    expect(main.threadPanel.value!.timeline.value.threadRootId, r'$chosen');
  });

  test('switching rooms restores their thread, overview, or closed inspector independently', () async {
    final backend = PaneBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    await main.openThread(firstRoom, r'$one', eventId: r'$history');
    final key = conversationKey(firstRoom.id, r'$one');
    final old = main.threadPanel.value!;
    old.saveDraft(key, 'Unsent reply');
    old.saveScrollAnchor(
      key,
      const ScrollAnchor(
        messageId: 'row',
        eventId: r'$at',
        top: 16,
        pixels: 280,
      ),
    );
    old.viewAtLiveEnd.value = true;
    old.visibility.value = ConversationVisibility(roomId: firstRoom.id);
    await main.selectRoom(secondRoom);
    expect(main.threadPanel.value, isNull);
    expect(main.threadSidebarOpen.value, isFalse);
    expect(old.viewAtLiveEnd.value, isFalse);
    expect(old.visibility.value.roomId, isNull);
    main.showThreads();
    await main.selectRoom(firstRoom);
    final restored = main.threadPanel.value!;
    expect(main.threadTargetRoot.value, r'$one');
    expect(restored.timeline.value.focusEventId, r'$at');
    expect(restored.timeline.value.preservePosition, isTrue);
    expect(restored.draftFor(key), 'Unsent reply');
    expect(backend.views.first.shutdowns, 1);
    await main.selectRoom(secondRoom);
    expect(main.threadSidebarOpen.value, isTrue);
    expect(main.threadSidebarPage.value, ThreadSidebarPage.overview);
    expect(main.threadPanel.value, isNull);
    await main.closeThread();
    // A direct thread destination overrides the saved thread on that room.
    await main.openThread(firstRoom, r'$different');
    expect(main.threadTargetRoot.value, r'$different');
    expect(backend.views, hasLength(3));
    await main.selectRoom(secondRoom);
    expect(main.threadSidebarOpen.value, isFalse);
    await main.selectRoom(firstRoom);
    expect(main.threadTargetRoot.value, r'$different');
    await main.dispose();
  });
  test(
    'room details keeps its return destination scoped to the room',
    () async {
      final main = ChatController(PaneBackend())..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      main.showThreads();
      main.showInspector(ConversationInspectorPage.details);
      expect(main.roomInfoOrigin, ThreadSidebarPage.overview);

      await main.selectRoom(secondRoom);
      expect(main.inspectorPage.value, ConversationInspectorPage.details);
      expect(main.roomInfoOrigin, isNull);
      await main.backFromRoomInfo();
      expect(main.threadSidebarOpen.value, isFalse);

      await main.selectRoom(firstRoom);
      expect(main.inspectorPage.value, ConversationInspectorPage.threads);
      expect(main.threadSidebarPage.value, ThreadSidebarPage.overview);
      expect(main.threadSidebarOpen.value, isTrue);
    },
  );
  test(
    'a late thread restore cannot reclaim the pane after another room switch',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      await main.openThread(firstRoom, r'$one');
      await main.selectRoom(secondRoom);
      final gate = backend.createGate = Completer();
      final restoring = main.selectRoom(firstRoom);
      await Future<void>.delayed(Duration.zero);
      await main.selectRoom(secondRoom);
      final lateView = PaneBackend();
      gate.complete(lateView);
      await restoring;
      expect(main.selection.value?.id, secondRoom.id);
      expect(main.threadPanel.value, isNull);
      expect(lateView.shutdowns, 1);
      await main.dispose();
    },
  );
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
