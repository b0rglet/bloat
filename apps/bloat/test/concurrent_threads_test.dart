import 'dart:async';

import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';

class PaneBackend extends ControlledBackend
    implements
        ThreadBackend,
        ConcurrentTimelineBackend,
        ThreadOverviewBackend,
        WorkspaceBackend {
  final views = <PaneBackend>[];
  int syncOwners = 0, shutdowns = 0;
  bool failView = false;
  Completer<ChatBackend>? createGate;
  WorkspaceSnapshot? saved;
  final sends = <(String, String, String)>[];
  ThreadOverviewPage overviewPage = const ThreadOverviewPage([]);
  final overviewCalls = <(String, String?)>[];
  Future<ThreadOverviewPage> Function(String, String?)? overviewLoader;
  @override
  Future<ThreadOverviewPage> listThreads(String roomId, {String? from}) async {
    overviewCalls.add((roomId, from));
    return overviewLoader == null
        ? overviewPage
        : overviewLoader!(roomId, from);
  }

  @override
  final initialWorkspace = const WorkspaceSnapshot();
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async => saved = value;
  @override
  Stream<RoomListUpdate> watchRooms() {
    syncOwners++;
    return super.watchRooms();
  }

  @override
  Stream<TimelineBatch> watchTimeline(String room, int sub) {
    openedRooms.add(room);
    final updates = StreamController<TimelineBatch>.broadcast(sync: true);
    timelines[sub] = updates;
    return updates.stream;
  }

  @override
  Future<ChatBackend> createTimelineView() async {
    if (failView) throw const ChatFailure('Side timeline unavailable');
    if (createGate != null) return createGate!.future;
    final view = PaneBackend();
    views.add(view);
    return view;
  }

  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int sub,
    String root, {
    String? eventId,
  }) => watchTimeline(room, sub);
  @override
  Future<void> sendThreadText(String room, String root, String body) async {
    await sendGate?.future;
    sends.add((room, root, body));
  }

  @override
  Future<void> markThreadRead(
    String room,
    String root,
    String event,
    bool public,
  ) async {}
  @override
  Future<void> shutdown() async {
    shutdowns++;
    await super.shutdown();
  }

  void publish(ChatController controller, String body, {int sequence = 0}) {
    final id = controller.timelineGeneration;
    timelines[id]!.add(
      TimelineBatch(
        subscriptionId: id,
        sequence: sequence,
        messages: [
          ChatMessage(
            id: body,
            eventId: '\$$body',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: body,
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
  }
}

void main() {
  test(
    'sending from thread history returns that pane to live replies',
    () async {
      final main = ChatController(PaneBackend())..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      final mainGeneration = main.timelineGeneration;
      await main.openThread(firstRoom, r'$root', eventId: r'$reply');
      final pane = main.threadPanel.value!;
      final backend = pane.backend as PaneBackend;
      backend.publish(pane, 'reply');
      await pane.submitMessage(
        firstRoom.id,
        'new reply',
        draftKey: pane.timeline.value.draftKey,
        threadRootId: r'$root',
      );
      expect(backend.sends.single, (firstRoom.id, r'$root', 'new reply'));
      expect(pane.timeline.value.isHistorical, isFalse);
      expect(pane.timeline.value.threadRootId, r'$root');
      expect(main.timelineGeneration, mainGeneration);
    },
  );

  test('a link to a known reply opens the side context and preserves the live room', () async {
    final backend = PaneBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    final generation = main.timelineGeneration;
    backend.timelines[generation]!.add(
      TimelineBatch(
        subscriptionId: generation,
        sequence: 0,
        messages: [
          ChatMessage(
            id: 'reply-row',
            eventId: r'$reply',
            threadRootId: r'$root',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Thread reply',
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await main.navigateToEvent(firstRoom, r'$reply');
    expect(main.threadPanel.value!.timeline.value.threadRootId, r'$root');
    expect(main.threadPanel.value!.timeline.value.focusEventId, r'$reply');
    expect(main.timelineGeneration, generation);
    expect(main.timeline.value.isThread, isFalse);
    await main.dispose();
  });

  test('an initially unknown thread link is redirected without treating it as room coverage', () async {
    final backend = PaneBackend();
    final main = ChatController(backend)..start();
    await main.navigateToEvent(firstRoom, r'$reply');
    final generation = main.timelineGeneration;
    backend.timelines[generation]!.add(
      TimelineBatch(
        subscriptionId: generation,
        sequence: 0,
        messages: [
          ChatMessage(
            id: 'reply-row',
            eventId: r'$reply',
            threadRootId: r'$root',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Thread reply',
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
    for (var i = 0; i < 20 && main.threadPanel.value == null; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(main.threadPanel.value!.timeline.value.focusEventId, r'$reply');
    expect(main.timeline.value.isReadContext, isFalse);
    expect(main.reads.locallyViewed(firstRoom.id, r'$reply'), isFalse);
    await main.dispose();
  });

  test(
    'a failed side view can be retried without replacing the room',
    () async {
      final backend = PaneBackend()..failView = true;
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      final generation = main.timelineGeneration;
      await main.openThread(firstRoom, r'$root');
      expect(main.threadPanel.value, isNull);
      expect(main.threadWarning.value, 'Side timeline unavailable');
      backend.failView = false;
      await main.openThread(firstRoom, r'$root');
      expect(main.threadPanel.value, isNotNull);
      expect(main.threadWarning.value, isNull);
      expect(main.timelineGeneration, generation);
      await main.dispose();
    },
  );

  test(
    'main and thread stay live with one sync owner and independent drafts',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      backend.publish(main, 'main');
      await Future<void>.delayed(Duration.zero);
      final generation = main.timelineGeneration;
      main.saveDraft(firstRoom.id, 'main draft');
      await main.openThread(firstRoom, r'$root');
      final thread = main.threadPanel.value!;
      final view = backend.views.single;
      expect(main.timelineGeneration, generation);
      expect(main.timeline.value.isThread, isFalse);
      expect(thread.timeline.value.threadRootId, r'$root');
      expect(backend.syncOwners, 1);
      expect(view.syncOwners, 0);
      backend.publish(main, 'live main', sequence: 1);
      view.publish(thread, 'live reply');
      await Future<void>.delayed(Duration.zero);
      expect(main.timeline.value.messages.single.body, 'live main');
      expect(thread.timeline.value.messages.single.body, 'live reply');
      final key = conversationKey(firstRoom.id, r'$root');
      thread.saveDraft(key, 'thread draft');
      main.saveDraft(firstRoom.id, 'new main draft');
      view.sendGate = Completer<void>();
      final send = thread.submitMessage(
        firstRoom.id,
        'thread draft',
        draftKey: key,
        threadRootId: r'$root',
      );
      thread.saveDraft(key, 'new thread draft');
      view.sendGate!.complete();
      await send;
      await main.flushLocalState();
      expect(backend.saved!.drafts, {
        firstRoom.id: 'new main draft',
        key: 'new thread draft',
      });
      expect(backend.saved!.selectedRoomId, firstRoom.id);
      expect(view.saved, isNull);
      expect(view.sends, [(firstRoom.id, r'$root', 'thread draft')]);
      final revealMain = main.obscureConversation();
      final revealThread = thread.obscureConversation();
      revealMain();
      expect(main.conversationObscured.value, isTrue);
      expect(thread.conversationObscured.value, isTrue);
      revealThread();
      expect(main.conversationObscured.value, isFalse);
      await main.closeThread();
      expect(view.shutdowns, 1);
      expect(backend.shutdowns, 0);
      expect(main.timelineGeneration, generation);
      await main.openThread(firstRoom, r'$root');
      expect(main.threadPanel.value!.draftFor(key), 'new thread draft');
      await main.selectRoom(secondRoom);
      expect(main.threadPanel.value, isNull);
      await main.closeThread();
      expect(backend.views.last.shutdowns, 1);
      await main.dispose();
    },
  );

  test('closing during a slow view creation disposes the late owner', () async {
    final backend = PaneBackend()..createGate = Completer<ChatBackend>();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    final pending = main.openThread(firstRoom, r'$root');
    await Future<void>.delayed(Duration.zero);
    await main.closeThread();
    final late = PaneBackend();
    backend.createGate!.complete(late);
    await pending;
    expect(main.threadPanel.value, isNull);
    expect(late.shutdowns, 1);
    expect(main.timeline.value.room!.id, firstRoom.id);
    await main.dispose();
  });
}
