import 'package:bloat/app/glass_widgets.dart';

import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/rooms/message_link_dialog.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';

import 'chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;
import 'support/generic_platform.dart';

class NavigationBackend extends ControlledBackend
    implements EventNavigationBackend {
  final focused = <(String, int, String)>[];
  Completer<MessageLocation>? link;
  final history = List.generate(
    620,
    (i) => ChatMessage(
      id: 'row-$i',
      eventId: '\$event-$i',
      senderId: '@peer:test',
      senderName: 'Peer',
      body: i == 70 ? List.filled(100, 'Tall target').join('\n') : 'Message $i',
      timestamp: DateTime(2026),
    ),
  );
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    final stream = super.watchTimeline(roomId, subscriptionId);
    scheduleMicrotask(
      () => timelines[subscriptionId]!.add(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: history.skip(120).toList(),
        ),
      ),
    );
    return stream;
  }

  @override
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  ) {
    focused.add((roomId, subscriptionId, eventId));
    final stream = super.watchTimeline(roomId, subscriptionId);
    final index = history.indexWhere((m) => m.eventId == eventId);
    scheduleMicrotask(
      () => timelines[subscriptionId]!.add(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: index < 0
              ? []
              : history.sublist(
                  (index - 30).clamp(0, 620),
                  (index + 31).clamp(0, 620),
                ),
        ),
      ),
    );
    return stream;
  }

  @override
  Future<bool> loadNewer(int subscriptionId) async => true;
  @override
  Future<MessageLocation> resolveMessageLink(String value) => link!.future;
}

class ThreadNavigationBackend extends NavigationBackend
    implements ThreadBackend {
  @override
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String rootEventId, {
    String? eventId,
  }) => watchTimeline(roomId, subscriptionId);
  @override
  Future<void> sendThreadText(
    String roomId,
    String rootEventId,
    String body,
  ) async {}
  @override
  Future<void> markThreadRead(
    String roomId,
    String rootEventId,
    String eventId,
    bool public,
  ) async {}
}

class NavigationRoomUpdates extends NavigationBackend {
  final roomUpdates = StreamController<RoomListUpdate>();
  @override
  Stream<RoomListUpdate> watchRooms() => roomUpdates.stream;
}

class _NotificationNavigationBackend extends NavigationBackend
    implements ConcurrentTimelineBackend {
  final historyView = NavigationBackend();
  @override
  Future<NavigationBackend> createTimelineView() async => historyView;
}

class LateKeysNavigationBackend extends NavigationBackend {
  @override
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  ) {
    final channel = StreamController<TimelineBatch>();
    timelines[subscriptionId] = channel;
    scheduleMicrotask(
      () => channel.add(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: history
              .take(61)
              .map(
                (m) => m.copyWith(
                  body: 'Waiting for encryption keys',
                  kind: MessageKind.missingKeys,
                ),
              )
              .toList(),
        ),
      ),
    );
    return channel.stream;
  }
}

class SavedNavigationRoomUpdates extends NavigationRoomUpdates
    implements WorkspaceBackend {
  @override
  WorkspaceSnapshot get initialWorkspace =>
      const WorkspaceSnapshot(selectedRoomId: '!second:test');
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {}
}

class _IsolatedEventBackend extends NavigationBackend {
  final pages = <String>[];
  late int index;
  @override
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  ) {
    index = history.indexWhere((m) => m.eventId == eventId);
    final updates = StreamController<TimelineBatch>();
    timelines[subscriptionId] = updates;
    updates.add(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: 0,
        messages: [history[index]],
      ),
    );
    return updates.stream;
  }

  @override
  Future<bool> loadEarlier(int id) async {
    pages.add('earlier');
    timelines[id]!.add(
      TimelineBatch(
        subscriptionId: id,
        sequence: 1,
        messages: history.sublist(index - 1, index + 1),
      ),
    );
    return true;
  }

  @override
  Future<bool> loadNewer(int id) async {
    pages.add('newer');
    timelines[id]!.add(
      TimelineBatch(
        subscriptionId: id,
        sequence: 2,
        messages: history.sublist(index - 1, index + 2),
      ),
    );
    return true;
  }
}

void main() {
  useGenericPlatform();
  test(
    'an online focused result with no cached neighbours fills both sides once',
    () async {
      final backend = _IsolatedEventBackend(),
          chat = ChatController(backend)..start();
      addTearDown(chat.dispose);
      await Future<void>.delayed(Duration.zero);
      await chat.navigateToCachedEvent(firstRoom, r'$event-60');
      for (var turn = 0; turn < 10; turn++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(backend.pages, ['earlier', 'newer']);
      expect(chat.timeline.value.messages.map((m) => m.eventId), [
        r'$event-59',
        r'$event-60',
        r'$event-61',
      ]);
      expect(chat.timeline.value.focusEventId, r'$event-60');
    },
  );

  genericTestWidgets(
    'a notification centers the latest row and the next message appears below it',
    (tester) async {
      final backend = NavigationBackend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final chat = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      await chat.showNotificationMessage(firstRoom, r'$event-619');
      await tester.pumpAndSettle();
      final viewport = tester.getRect(
        find.byKey(const ValueKey('timeline-viewport')),
      );
      final target = find.text('Message 619');
      expect(tester.getCenter(target).dy, closeTo(viewport.center.dy, 20));
      final generation = chat.timelineGeneration;
      await chat.showNotificationMessage(firstRoom, r'$event-619');
      await tester.pumpAndSettle();
      expect(chat.timelineGeneration, generation);
      final incoming = ChatMessage(
        id: 'incoming',
        eventId: r'$incoming',
        senderId: '@peer:test',
        senderName: 'Peer',
        body: 'Arrived after the click',
        timestamp: DateTime(2026),
      );
      backend.timelines[generation]!.add(
        TimelineBatch(
          subscriptionId: generation,
          sequence: 1,
          messages: [...chat.timeline.value.messages.skip(1), incoming],
        ),
      );
      await tester.pumpAndSettle();
      expect(chat.timelineGeneration, generation);
      expect(backend.focused, isEmpty);
      expect(find.text('Message history'), findsNothing);
      final next = tester.getCenter(find.text(incoming.body)).dy;
      expect(next, greaterThan(tester.getCenter(target).dy));
      expect(next, lessThan(viewport.bottom));
      // Automatic prefetch near the older edge of a full window can open
      // a historical timeline. A notification click must keep this one live.
      await chat.showNotificationMessage(firstRoom, r'$event-125');
      await tester.pumpAndSettle();
      expect(find.text('Message 125'), findsOneWidget);
      expect(backend.focused, isEmpty);
      expect(chat.timelineGeneration, generation);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.desktop(),
  );

  genericTestWidgets(
    'an older notification leaves the room live until its history is explicitly opened',
    (tester) async {
      final backend = _NotificationNavigationBackend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final chat = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      await chat.showNotificationMessage(firstRoom, r'$event-60');
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(backend.focused, isEmpty);
      expect(backend.historyView.focused.single.$3, r'$event-60');
      expect(
        (chat.messageReveal.value as NotificationRevealRequest?)?.preview,
        'Peer · Message 60',
      );
      expect(find.text('Peer · Message 60'), findsOneWidget);
      final generation = chat.timelineGeneration;
      final incoming = ChatMessage(
        id: 'live',
        eventId: r'$live',
        senderId: '@peer:test',
        senderName: 'Peer',
        body: 'New live message',
        timestamp: DateTime(2026),
      );
      backend.timelines[generation]!.add(
        TimelineBatch(
          subscriptionId: generation,
          sequence: 1,
          messages: [...chat.timeline.value.messages.skip(1), incoming],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(incoming.body), findsOneWidget);
      await tester.tap(find.text('View in history'));
      await tester.pumpAndSettle();
      expect(chat.timeline.value.focusEventId, r'$event-60');
      expect(find.text('Message 60'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
  test('opening older history and returning to live keeps the sidebar badge cleared', () async {
    final backend = NavigationRoomUpdates();
    final controller = ChatController(backend)..start();
    const room = ChatRoom(
      id: '!history:test',
      name: 'History',
      readEventId: 'hidden',
      fullyReadEventId: 'hidden',
      latestEventId: r'$event-619',
    );
    try {
      backend.roomUpdates.add(
        const RoomListUpdate(rooms: [room], status: ConnectionStatus.online),
      );
      await Future<void>.delayed(Duration.zero);
      await controller.selectRoom(room);
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.messages.length, 500);
      expect(controller.rooms.value.single.unreadCount, 0);
      await controller.loadEarlier();
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.isHistorical, isTrue);
      expect(controller.rooms.value.single.unreadCount, 0);
      await controller.returnToLive();
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.isHistorical, isFalse);
      expect(controller.rooms.value.single.unreadCount, 0);
    } finally {
      await controller.dispose();
      await backend.roomUpdates.close();
    }
  });

  test('a full main-room window continues into older SDK history', () async {
    final backend = NavigationBackend();
    final controller = ChatController(backend)..start();
    try {
      await controller.selectRoom(firstRoom);
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.messages.length, 500);
      expect(controller.timeline.value.canLoadEarlier, isTrue);
      await controller.loadEarlier();
      await Future<void>.delayed(Duration.zero);
      expect(backend.focused.single.$3, r'$event-120');
      expect(controller.timeline.value.messages.first.eventId, r'$event-90');
      expect(controller.timeline.value.preservePosition, isTrue);
      expect(controller.timeline.value.canLoadEarlier, isTrue);
      expect(controller.timeline.value.canLoadNewer, isTrue);
    } finally {
      await controller.dispose();
    }
  });

  test('room window rollover accounts for filtered thread replies', () async {
    final backend = NavigationBackend();
    backend.history[121] = ChatMessage(
      id: 'row-121',
      eventId: r'$event-121',
      threadRootId: r'$root',
      senderId: '@peer:test',
      senderName: 'Peer',
      body: 'Thread reply',
      timestamp: DateTime(2026),
    );
    final controller = ChatController(backend)..start();
    try {
      await controller.selectRoom(firstRoom);
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.messages.length, 499);
      await controller.loadEarlier();
      await Future<void>.delayed(Duration.zero);
      expect(backend.focused.single.$3, r'$event-120');
      expect(controller.timeline.value.messages.first.eventId, r'$event-90');
    } finally {
      await controller.dispose();
    }
  });

  for (final scrollAway in [false, true]) {
    genericTestWidgets(
      'late decryption reveals the target unless the reader scrolled ($scrollAway)',
      (tester) async {
        tester.view.physicalSize = const Size(1000, 760);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final backend = LateKeysNavigationBackend();
        final main = ChatController(backend)..start();
        final layout = TimelineLayout();
        await main.navigateToCachedEvent(firstRoom, r'$event-30');
        await tester.pumpWidget(
          BloatApplication(
            home: ValueListenableBuilder(
              valueListenable: main.timeline,
              builder: (context, state, _) => ConversationView(
                controller: main,
                state: state,
                layout: layout,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (scrollAway) {
          await tester.sendEventToBinding(
            PointerScrollEvent(
              position: tester.getCenter(
                find.byKey(const ValueKey('timeline-viewport')),
              ),
              scrollDelta: const Offset(0, -1000),
            ),
          );
          await tester.pumpAndSettle();
        }
        backend.timelines[main.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: main.timelineGeneration,
            sequence: 1,
            messages: backend.history
                .take(61)
                .map(
                  (m) => m.id == 'row-28'
                      ? m.copyWith(
                          body: List.filled(
                            100,
                            'A tall message decrypts above the target',
                          ).join('\n'),
                        )
                      : m,
                )
                .toList(),
          ),
        );
        await tester.pumpAndSettle();
        final viewport = tester.getRect(
          find.byKey(const ValueKey('timeline-viewport')),
        );
        final target = find.byKey(const ValueKey(r'target-message-$event-30'));
        if (scrollAway) {
          if (target.evaluate().isNotEmpty) {
            expect(tester.getRect(target).overlaps(viewport), isFalse);
          }
        } else {
          final row = tester.getRect(target);
          expect(row.center.dy, closeTo(viewport.center.dy, 2));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(main.dispose);
        layout.dispose();
      },
    );
  }
  test(
    'cached search leaves an active thread before opening a room event',
    () async {
      final backend = ThreadNavigationBackend();
      final controller = ChatController(backend)..start();
      await controller.openThread(firstRoom, r'$thread-root');
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.threadRootId, r'$thread-root');
      await controller.navigateToCachedEvent(firstRoom, r'$event-60');
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.threadRootId, isNull);
      expect(controller.timeline.value.focusEventId, r'$event-60');
      expect(backend.focused.single.$3, r'$event-60');
      expect(controller.viewAtLiveEnd.value, isFalse);
      await controller.dispose();
    },
  );

  test('a known thread reply opens at its event from a room pin', () async {
    final backend = ThreadNavigationBackend();
    backend.history[121] = ChatMessage(
      id: 'row-121',
      eventId: r'$reply',
      threadRootId: r'$thread-root',
      senderId: '@peer:test',
      senderName: 'Peer',
      body: 'Pinned reply',
      timestamp: DateTime(2026),
    );
    final controller = ChatController(backend)..start();
    addTearDown(controller.dispose);
    await controller.selectRoom(firstRoom);
    await Future<void>.delayed(Duration.zero);
    await controller.navigateToCachedEvent(firstRoom, r'$reply');
    expect(controller.timeline.value.threadRootId, r'$thread-root');
    expect(controller.timeline.value.focusEventId, r'$reply');
  });

  genericTestWidgets(
    'the production shell preserves the composer during a same-room event jump',
    (tester) async {
      final backend = NavigationBackend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      await tester.tap(find.text(firstRoom.name));
      await tester.pumpAndSettle();
      final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
      final composer = tester.state(find.byType(MessageComposer));
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep this draft');
      final field = tester.widget<BloatTextField>(input);
      field.controller!.selection = const TextSelection.collapsed(offset: 3);
      await shell.controller.navigateToEvent(firstRoom, r'$event-60');
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(MessageComposer)), same(composer));
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep this draft',
      );
      expect(
        tester.widget<BloatTextField>(input).controller!.selection.baseOffset,
        3,
      );
      expect(
        tester.widget<BloatTextField>(input).focusNode,
        same(field.focusNode),
      );
      await shell.controller.returnToLive();
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(MessageComposer)), same(composer));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'same-room jumps open context, discard old batches and return to live',
    () async {
      final backend = NavigationBackend();
      final controller = ChatController(backend)..start();
      await controller.selectRoom(firstRoom);
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.messages.length, 500);
      await controller.navigateToEvent(firstRoom, '\$event-60');
      await Future<void>.delayed(Duration.zero);
      expect(backend.focused.single.$3, '\$event-60');
      expect(controller.timeline.value.focusEventId, '\$event-60');
      expect(
        controller.timeline.value.messages.any(
          (m) => m.eventId == '\$event-60',
        ),
        isTrue,
      );
      expect(controller.viewAtLiveEnd.value, isFalse);
      backend.timelines[1]!.add(
        const TimelineBatch(subscriptionId: 1, sequence: 999, messages: []),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.messages, isNotEmpty);
      await controller.returnToLive();
      await Future<void>.delayed(Duration.zero);
      expect(controller.timeline.value.isHistorical, isFalse);
      expect(controller.timeline.value.messages.last.eventId, '\$event-619');
      await controller.dispose();
    },
  );

  test('room-summary updates preserve a history loading error', () async {
    final backend = NavigationRoomUpdates();
    final controller = ChatController(backend)..start();
    backend.roomUpdates.add(
      const RoomListUpdate(rooms: [firstRoom], status: ConnectionStatus.online),
    );
    await Future<void>.delayed(Duration.zero);
    await controller.navigateToEvent(firstRoom, r'$event-60');
    await Future<void>.delayed(Duration.zero);
    backend.timelines[controller.timelineGeneration]!.addError(
      const ChatFailure('History is unavailable.'),
    );
    await Future<void>.delayed(Duration.zero);
    backend.roomUpdates.add(
      const RoomListUpdate(
        sequence: 1,
        rooms: [ChatRoom(id: '!first:test', name: 'Renamed')],
        status: ConnectionStatus.online,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(controller.timeline.value.room?.name, 'Renamed');
    expect(controller.timeline.value.error, 'History is unavailable.');
    expect(controller.timeline.value.isHistorical, isTrue);
    await controller.dispose();
    await backend.roomUpdates.close();
  });

  for (final navigateAgain in [false, true]) {
    test(
      'a queued send reveals live messages without overriding a newer navigation ($navigateAgain)',
      () async {
        final backend = NavigationBackend()..sendGate = Completer<void>();
        final controller = ChatController(backend)..start();
        await controller.navigateToEvent(firstRoom, r'$event-60');
        await Future<void>.delayed(Duration.zero);
        final sending = controller.sendText(
          firstRoom.id,
          'Queued from history',
        );
        if (navigateAgain) {
          await controller.navigateToEvent(firstRoom, r'$event-80');
        }
        backend.sendGate!.complete();
        await sending;
        expect(controller.timeline.value.isHistorical, navigateAgain);
        if (navigateAgain) {
          expect(controller.timeline.value.focusEventId, r'$event-80');
        }
        await controller.dispose();
      },
    );
  }

  test(
    'cached selection restoration cannot override an explicit startup link',
    () async {
      final backend = SavedNavigationRoomUpdates()
        ..link = Completer<MessageLocation>();
      final controller = ChatController(backend)..start();
      final opening = controller.openMessageLink('https://matrix.to/#/message');
      backend.roomUpdates.add(
        const RoomListUpdate(
          rooms: [firstRoom, secondRoom],
          status: ConnectionStatus.online,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      backend.link!.complete(
        const MessageLocation(roomId: '!first:test', eventId: r'$event-60'),
      );
      await opening;
      expect(controller.selection.value?.id, firstRoom.id);
      expect(controller.timeline.value.focusEventId, r'$event-60');
      await controller.dispose();
      await backend.roomUpdates.close();
    },
  );

  test('a slow permalink cannot replace a newer room selection', () async {
    final backend = NavigationBackend()..link = Completer<MessageLocation>();
    final controller = ChatController(backend)..start();
    await Future<void>.delayed(Duration.zero);
    final pending = controller.openMessageLink('https://matrix.to/#/old');
    await controller.selectRoom(secondRoom);
    backend.link!.complete(
      const MessageLocation(roomId: '!first:test', eventId: '\$event-60'),
    );
    await pending;
    expect(controller.selection.value?.id, secondRoom.id);
    expect(backend.focused, isEmpty);
    await controller.dispose();
  });

  test(
    'dismissing a message-link dialog cancels its delayed navigation',
    () async {
      final backend = NavigationBackend()..link = Completer<MessageLocation>();
      final controller = ChatController(backend)..start();
      await Future<void>.delayed(Duration.zero);
      var current = true;
      final opening = controller.openMessageLink(
        'https://matrix.to/#/message',
        isCurrent: () => current,
      );
      current = false;
      backend.link!.complete(
        const MessageLocation(roomId: '!first:test', eventId: r'$event-60'),
      );
      await opening;
      expect(controller.selection.value, isNull);
      expect(backend.focused, isEmpty);
      await controller.dispose();
    },
  );

  test('historical exposure preserves unread gaps and the newer receipt', () {
    final backend = NavigationBackend();
    final tracker = ReadTracker({
      firstRoom.id: const RoomReadProgress(
        seen: '\$event-610',
        fullyRead: '\$event-600',
        viewed: ['\$event-610'],
        olderUnread: 3,
      ),
    });
    tracker.roomUpdate(firstRoom);
    tracker.timelineUpdate(
      TimelineState(
        room: firstRoom,
        messages: backend.history.skip(120).toList(),
      ),
    );
    final before = tracker.forRoom(firstRoom.id)!;
    tracker.timelineUpdate(
      TimelineState(
        room: firstRoom,
        focusEventId: '\$event-60',
        messages: backend.history.sublist(30, 91),
      ),
    );
    expect(
      tracker.recordVisible(
        firstRoom.id,
        const MessageVisibility('\$event-60', 0, 1, 7),
      ),
      isTrue,
    );
    final after = tracker.forRoom(firstRoom.id)!;
    expect(after.seen, before.seen);
    expect(after.fullyRead, before.fullyRead);
    expect(after.olderUnread, before.olderUnread);
    expect(after.pending, before.pending);
    expect(tracker.locallyViewed(firstRoom.id, '\$event-60'), isTrue);
    expect(tracker.locallyViewed(firstRoom.id, '\$event-605'), isFalse);
    tracker.dispose();
  });

  test('first historical exposure acknowledges only the viewed event', () {
    final backend = NavigationBackend();
    final tracker = ReadTracker({});
    tracker.roomUpdate(firstRoom);
    tracker.timelineUpdate(
      TimelineState(
        room: firstRoom,
        focusEventId: r'$event-60',
        fullyReadEventId: r'$creation',
        messages: backend.history.sublist(30, 91),
      ),
    );
    expect(
      tracker.recordVisible(
        firstRoom.id,
        const MessageVisibility(r'$event-60', 0, 1, 9),
      ),
      isTrue,
    );
    final progress = tracker.forRoom(firstRoom.id)!;
    expect(progress.seen, r'$event-60');
    expect(progress.fullyRead, r'$creation');
    expect(progress.pending, isTrue);
    expect(tracker.locallyViewed(firstRoom.id, r'$event-59'), isFalse);
    tracker.dispose();
  });

  genericTestWidgets('Escape cancels a link while its dialog is dismissing', (
    tester,
  ) async {
    final backend = NavigationBackend()..link = Completer<MessageLocation>();
    final controller = ChatController(backend)..start();
    await tester.pumpWidget(
      BloatApplication(
        home: Builder(
          builder: (context) => CupertinoPageScaffold(
            child: BloatTextButton(
              onPressed: () =>
                  unawaited(showMessageLinkDialog(context, controller)),
              child: const Text('Show link dialog'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Show link dialog'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(BloatTextField),
      'https://matrix.to/#/message',
    );
    await tester.tap(find.text('Open link'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 16));
    backend.link!.complete(
      const MessageLocation(roomId: '!first:test', eventId: r'$event-60'),
    );
    await tester.pumpAndSettle();
    expect(controller.selection.value, isNull);
    expect(backend.focused, isEmpty);
    expect(find.text('Show link dialog'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.dispose);
  });

  for (final target in [0, 60, 70, 619]) {
    genericTestWidgets(
      'jump centers target $target and never exposes settling rows',
      (tester) async {
        tester.view.physicalSize = const Size(1000, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final backend = NavigationBackend();
        final controller = ChatController(backend)..start();
        final layout = TimelineLayout();
        await controller.selectRoom(firstRoom);
        await tester.pumpWidget(
          BloatApplication(
            theme: bloatTheme(Brightness.light),
            home: CupertinoPageScaffold(
              child: ValueListenableBuilder(
                valueListenable: controller.timeline,
                builder: (_, state, _) => ConversationView(
                  key: ValueKey(state.room?.id),
                  controller: controller,
                  state: state,
                  layout: layout,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final saved = controller.workspace.scrollAnchors[firstRoom.id];
        final composer = tester.state(find.byType(MessageComposer));
        await controller.navigateToEvent(firstRoom, '\$event-$target');
        expect(controller.visibility.value.messages, isEmpty);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.state(find.byType(MessageComposer)),
          same(composer),
          reason: 'Same-room navigation must retain staged attachments and composer focus.',
        );
        final viewport = tester.getRect(
          find.byKey(const ValueKey('timeline-viewport')),
        );
        final row = tester.getRect(
          find.byKey(ValueKey('target-message-\$event-$target')),
        );
        if (target != 70) {
          expect(row.center.dy, closeTo(viewport.center.dy, 2));
        } else {
          expect(row.top, closeTo(viewport.top, 2));
          expect(
            controller.visibility.value.messages
                .singleWhere((m) => m.eventId == '\$event-$target')
                .to,
            lessThan(.95),
          );
        }
        expect(controller.viewAtLiveEnd.value, isFalse);
        expect(controller.workspace.scrollAnchors[firstRoom.id], same(saved));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(controller.dispose);
        layout.dispose();
      },
    );
  }
}
