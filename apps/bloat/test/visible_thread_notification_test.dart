import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;
import 'thread_panes_test.dart' show settleController;

class _NotificationPaneBackend extends PaneBackend
    implements NotificationBackend, ReadStateBackend {
  final incoming = StreamController<IncomingMessageNotification>.broadcast(
    sync: true,
  );
  int _revision = 0;
  @override
  String get notificationAccountId => 'visible-thread-account';
  @override
  Stream<IncomingMessageNotification> watchNotifications() => incoming.stream;
  @override
  Future<void> markRoomRead(String roomId, String eventId) async {}
  @override
  Future<ChatBackend> createTimelineView() async {
    final view = _NotificationPaneBackend();
    views.add(view);
    return view;
  }

  @override
  Future<RoomChange> advanceReadState(
    String roomId,
    String seenEventId,
    String? fullyReadEventId,
    bool sharePublic,
  ) async => RoomChange(revision: ++_revision, room: firstRoom);
  @override
  Future<RoomChange> setRoomUnread(String roomId, bool unread) async =>
      RoomChange(revision: ++_revision, room: firstRoom);

  @override
  Future<void> shutdown() async {
    await super.shutdown();
    await incoming.close();
  }
}

class _SingleThreadBackend extends NotificationTestBackend
    implements ThreadBackend {
  @override
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String rootEventId, {
    String? eventId,
  }) => watchTimeline(roomId, subscriptionId);
  @override
  Future<void> sendThreadText(String room, String root, String body) async {}
  @override
  Future<void> markThreadRead(
    String room,
    String root,
    String event,
    bool public,
  ) async {}
}

void main() {
  late _NotificationPaneBackend backend;
  late ChatController controller;
  late TestDesktop desktop;
  late NotificationCoordinator notifications;
  final now = DateTime(2026, 11, 6, 12);
  const root = r'$visible-root';
  final threadTarget = conversationKey(firstRoom.id, root);

  ChatMessage row(String event, {String? thread}) => ChatMessage(
    id: 'row-$event',
    eventId: event,
    threadRootId: thread,
    senderId: '@peer:test',
    senderName: 'Peer',
    body: event,
    timestamp: now,
    highlighted: true,
    notifiable: true,
  );
  IncomingMessageNotification incoming(
    String event, {
    String? thread = root,
    String? body = 'Thread reply',
  }) => IncomingMessageNotification(
    roomId: firstRoom.id,
    eventId: event,
    threadRootId: thread,
    roomName: firstRoom.name,
    senderId: '@peer:test',
    senderName: 'Peer',
    body: body,
    timestamp: now,
    noisy: true,
    highlighted: true,
  );
  void publish(
    PaneBackend source,
    ChatController owner,
    List<ChatMessage> rows, {
    int sequence = 0,
  }) {
    final generation = owner.timelineGeneration;
    source.timelines[generation]!.add(
      TimelineBatch(
        subscriptionId: generation,
        sequence: sequence,
        messages: rows,
      ),
    );
  }

  void reportLive(ChatController owner, {int? generation}) {
    owner.visibility.value = ConversationVisibility(
      roomId: owner.selection.value!.id,
      generation: generation ?? owner.timelineGeneration,
    );
    owner.viewAtLiveEnd.value = true;
  }

  List<String> nativeTargets() =>
      (desktop.calls.where((call) => call.$1 == 'view').last.$2!['targets']
              as List)
          .cast<String>();

  Future<void> focus(bool focused) async {
    desktop.current = DesktopStatus(
      permission: 'authorized',
      focused: focused,
      preferences: const NotificationPreferences(enabled: true),
    );
    await notifications.refresh();
    desktop.eventStream.add({'type': 'focus', 'focused': focused});
  }

  Future<ChatController> open(
    WidgetTester tester, {
    String thread = root,
  }) async {
    await controller.openThread(firstRoom, thread);
    final pane = controller.threadPanel.value!;
    publish(backend.views.last, pane, [row(thread)]);
    await tester.pump();
    return pane;
  }

  void notificationTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      // Construct the controller in this test's clock. Its queued open/close
      // futures must share the same async zone as the interactions below.
      backend = _NotificationPaneBackend();
      controller = ChatController(backend)..start();
      desktop = TestDesktop();
      notifications = NotificationCoordinator(
        controller,
        desktop: desktop,
        now: () => now,
      );
      try {
        await notifications.start();
        await controller.selectRoom(firstRoom);
        publish(backend, controller, [row(root)]);
        await focus(true);
        await body(tester);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await settleController(tester, notifications.dispose());
        await settleController(tester, controller.dispose());
        await desktop.eventStream.close();
      }
    }, timeout: const Timeout(Duration(seconds: 30)));
  }

  notificationTest(
    'an empty displayed thread suppresses its first reply before timeline delivery',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: controller,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      final pane = await open(tester);
      await tester.pumpAndSettle();
      expect(pane.timeline.value.messages.map((message) => message.eventId), [
        root,
      ]);
      backend.incoming.add(incoming(r'$first-reply'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      expect(pane.viewAtLiveEnd.value, isTrue);
      expect(nativeTargets(), contains(threadTarget));
      expect(
        controller.reads.locallyViewed(firstRoom.id, r'$first-reply'),
        isFalse,
      );
    },
  );

  notificationTest(
    'rendered live thread suppresses a delayed reply before its read dwell',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final reads = ReadCoordinator(controller, desktop: desktop);
      await reads.start();
      try {
        await tester.pumpWidget(
          BloatApplication(
            home: DesktopShell(
              controller: controller,
              onLogout: () async {},
              onToggleTheme: () {},
            ),
          ),
        );
        final pane = await open(tester);
        publish(backend.views.single, pane, [
          row(root),
          row(r'$existing-reply', thread: root),
        ], sequence: 1);
        await tester.pumpAndSettle();
        expect(pane.viewAtLiveEnd.value, isTrue);
        expect(nativeTargets(), unorderedEquals([firstRoom.id, threadTarget]));

        backend.incoming.add(incoming(r'$late-rendered-reply'));
        await tester.pump(const Duration(milliseconds: 150));
        publish(backend.views.single, pane, [
          row(root),
          row(r'$existing-reply', thread: root),
          row(r'$late-rendered-reply', thread: root),
        ], sequence: 2);
        await tester.pump();
        expect(find.text(r'$late-rendered-reply'), findsOneWidget);
        expect(
          controller.reads.locallyViewed(firstRoom.id, r'$late-rendered-reply'),
          isFalse,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(desktop.delivered, isEmpty);
        expect(
          controller.reads.locallyViewed(firstRoom.id, r'$late-rendered-reply'),
          isFalse,
          reason: 'Suppressing an alert must not manufacture read coverage.',
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          controller.reads.locallyViewed(firstRoom.id, r'$late-rendered-reply'),
          isTrue,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await settleController(tester, reads.dispose());
      }
    },
  );

  notificationTest(
    'a visible thread suppresses its alert without read coverage',
    (tester) async {
      final pane = await open(tester);
      reportLive(pane);
      backend.incoming.add(incoming(r'$not-read-yet'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      expect(
        controller.reads.locallyViewed(firstRoom.id, r'$not-read-yet'),
        isFalse,
      );
    },
  );

  notificationTest(
    'both live panes suppress independently, preserving another thread',
    (tester) async {
      final pane = await open(tester);
      reportLive(controller);
      reportLive(pane);
      expect(nativeTargets(), unorderedEquals([firstRoom.id, threadTarget]));
      backend.incoming.add(incoming(r'$visible-main', thread: null));
      backend.incoming.add(incoming(r'$visible-thread'));
      backend.incoming.add(
        incoming(r'$hidden-thread', thread: r'$another-root'),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((value) => value['event']), [
        r'$hidden-thread',
      ]);
      expect(
        controller.reads.locallyViewed(firstRoom.id, r'$visible-thread'),
        isFalse,
      );

      controller.viewAtLiveEnd.value = false;
      expect(nativeTargets(), [threadTarget]);
      backend.incoming.add(incoming(r'$scrolled-main', thread: null));
      backend.incoming.add(incoming(r'$still-visible-thread'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.last['event'], r'$scrolled-main');
      expect(desktop.delivered.length, 2);
    },
  );

  for (final hidden in ['overview', 'media', 'closed sidebar', 'stale frame']) {
    notificationTest(
      'a retained thread does not suppress alerts with $hidden',
      (tester) async {
        final pane = await open(tester);
        reportLive(controller);
        reportLive(pane);
        switch (hidden) {
          case 'overview':
            controller.showThreads();
          case 'media':
            controller.showInspector(ConversationInspectorPage.media);
          case 'closed sidebar':
            controller.threadSidebarOpen.value = false;
          case 'stale frame':
            reportLive(pane, generation: pane.timelineGeneration - 1);
        }
        expect(controller.threadPanel.value, same(pane));
        expect(nativeTargets(), [firstRoom.id]);
        backend.incoming.add(incoming(r'$hidden-reply'));
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered.single['event'], r'$hidden-reply');
      },
    );
  }

  for (final reason in ['scrolled away', 'obscured', 'unfocused']) {
    notificationTest('thread alerts remain eligible when $reason', (
      tester,
    ) async {
      final pane = await open(tester);
      reportLive(controller);
      reportLive(pane);
      VoidCallback? uncover;
      switch (reason) {
        case 'scrolled away':
          pane.viewAtLiveEnd.value = false;
        case 'obscured':
          uncover = controller.obscureConversation();
        case 'unfocused':
          await focus(false);
      }
      backend.incoming.add(incoming(r'$eligible-reply'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$eligible-reply');
      uncover?.call();
    });
  }

  notificationTest(
    'a pending alert suppressed by a brief view is never replayed',
    (tester) async {
      final pane = await open(tester);
      backend.incoming.add(incoming(r'$briefly-viewed'));
      await tester.pump(const Duration(milliseconds: 100));
      reportLive(pane);
      await tester.pump(const Duration(milliseconds: 20));
      controller.threadSidebarOpen.value = false;
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      backend.incoming.add(incoming(r'$briefly-viewed'));
      backend.incoming.add(incoming(r'$new-hidden-reply'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$new-hidden-reply');
      expect(
        controller.reads.locallyViewed(firstRoom.id, r'$briefly-viewed'),
        isFalse,
      );
    },
  );

  notificationTest(
    'closing and replacing a pane removes its native visibility',
    (tester) async {
      final first = await open(tester);
      reportLive(first);
      expect(nativeTargets(), [threadTarget]);
      await settleController(tester, controller.closeThread());
      expect(nativeTargets(), isEmpty);
      final second = await open(tester, thread: r'$replacement-root');
      expect(second, isNot(same(first)));
      reportLive(second);
      expect(nativeTargets(), [
        conversationKey(firstRoom.id, r'$replacement-root'),
      ]);
      backend.incoming.add(incoming(r'$old-thread-reply'));
      backend.incoming.add(
        incoming(r'$new-thread-reply', thread: r'$replacement-root'),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$old-thread-reply');
      await settleController(tester, controller.selectRoom(secondRoom));
      expect(nativeTargets(), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  notificationTest(
    'encrypted messages use their conversation metadata with both panes visible',
    (tester) async {
      final pane = await open(tester);
      reportLive(controller);
      reportLive(pane);
      backend.incoming.add(
        incoming(r'$encrypted-main', thread: null, body: null),
      );
      backend.incoming.add(incoming(r'$encrypted-visible-thread', body: null));
      backend.incoming.add(
        incoming(
          r'$encrypted-hidden-thread',
          thread: r'$hidden-root',
          body: null,
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$encrypted-hidden-thread');
      expect(
        desktop.delivered.single['visibilityTarget'],
        conversationKey(firstRoom.id, r'$hidden-root'),
      );
      for (final event in [
        r'$encrypted-main',
        r'$encrypted-visible-thread',
        r'$encrypted-hidden-thread',
      ]) {
        expect(controller.reads.locallyViewed(firstRoom.id, event), isFalse);
      }
    },
  );

  notificationTest(
    'an encrypted main message still notifies when only a thread is visible',
    (tester) async {
      final pane = await open(tester);
      reportLive(pane);
      expect(nativeTargets(), [threadTarget]);
      backend.incoming.add(incoming(r'$encrypted-visible-thread', body: null));
      backend.incoming.add(
        incoming(r'$encrypted-main', thread: null, body: null),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], r'$encrypted-main');
      expect(desktop.delivered.single['visibilityTarget'], firstRoom.id);
      expect(
        controller.reads.locallyViewed(firstRoom.id, r'$encrypted-main'),
        isFalse,
      );
      expect(
        controller.reads.locallyViewed(
          firstRoom.id,
          r'$encrypted-visible-thread',
        ),
        isFalse,
      );
    },
  );

  notificationTest(
    'single-pane thread mode suppresses only its own conversation',
    (tester) async {
      final singleBackend = _SingleThreadBackend();
      final single = ChatController(singleBackend)..start();
      final singleDesktop = TestDesktop()..current = desktop.current;
      final singleNotifications = NotificationCoordinator(
        single,
        desktop: singleDesktop,
        now: () => now,
      );
      try {
        await singleNotifications.start();
        await single.openThread(firstRoom, root);
        singleBackend.timelines[single.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: single.timelineGeneration,
            sequence: 0,
            messages: [
              row(root),
              row(r'$reply', thread: root),
            ],
          ),
        );
        await tester.pump();
        reportLive(single);
        singleBackend.incoming.add(incoming(r'$visible-single-thread'));
        singleBackend.incoming.add(incoming(r'$hidden-main', thread: null));
        await tester.pump(const Duration(milliseconds: 400));
        expect(singleDesktop.delivered.single['event'], r'$hidden-main');
        expect(single.threadPanel.value, isNull);
      } finally {
        await settleController(tester, singleNotifications.dispose());
        await settleController(tester, single.dispose());
        await settleController(tester, singleBackend.incoming.close());
        await settleController(tester, singleDesktop.eventStream.close());
      }
    },
  );
}
