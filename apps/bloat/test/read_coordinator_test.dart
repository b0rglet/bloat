import 'dart:async';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:bloat/platform/desktop_services.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_state_test.dart' show room, message, ids;
import 'support/generic_platform.dart';

class ReadTestBackend extends ControlledBackend
    implements ReadStateBackend, WorkspaceBackend {
  ReadTestBackend({this.initialWorkspace = const WorkspaceSnapshot()});
  final roomStream = StreamController<RoomListUpdate>.broadcast(sync: true);
  final calls = <(String, String?, String?, bool)>[];
  @override
  final WorkspaceSnapshot initialWorkspace;
  WorkspaceSnapshot? saved;
  ChatRoom current = room();
  bool fail = false;
  Completer<void>? gate;
  int revision = 0;
  @override
  Stream<RoomListUpdate> watchRooms() => roomStream.stream;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    saved = value;
  }

  @override
  Future<RoomChange> advanceReadState(
    String roomId,
    String seenEventId,
    String? fullyReadEventId,
    bool sharePublic,
  ) async {
    calls.add((roomId, seenEventId, fullyReadEventId, sharePublic));
    await gate?.future;
    if (fail) throw const ChatFailure('Offline fixture', retryable: true);
    return RoomChange(revision: ++revision, room: current);
  }

  @override
  Future<RoomChange> setRoomUnread(String roomId, bool unread) async {
    calls.add((roomId, null, null, unread));
    if (fail) throw const ChatFailure('Offline fixture', retryable: true);
    return RoomChange(revision: ++revision, room: current);
  }
}

void main() {
  useGenericPlatform();
  late ReadTestBackend backend;
  late ChatController controller;
  late TestDesktop desktop;
  late ReadCoordinator reads;
  setUp(() {
    backend = ReadTestBackend();
    controller = ChatController(backend)..start();
    desktop = TestDesktop()
      ..current = const DesktopStatus(permission: 'denied', focused: true);
    reads = ReadCoordinator(controller, desktop: desktop);
  });
  tearDown(() async {
    await reads.dispose();
    await controller.dispose();
    await backend.roomStream.close();
    await desktop.eventStream.close();
  });
  Future<void> prepare(
    WidgetTester tester, {
    List<ChatMessage>? messages,
  }) async {
    backend.roomStream.add(
      RoomListUpdate(rooms: [backend.current], status: ConnectionStatus.online),
    );
    await controller.selectRoom(backend.current);
    backend.timelines[controller.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: controller.timelineGeneration,
        sequence: 0,
        messages: messages ?? ids.map(message).toList(),
        readEventId: r'$z',
        fullyReadEventId: r'$z',
        readStartKnown: true,
      ),
    );
    await tester.pump();
    await reads.start();
  }

  void report(List<String> visible) =>
      controller.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: controller.timelineGeneration,
        messages: visible.map((id) => MessageVisibility(id, 0, 1, 1)).toList(),
      );

  genericTestWidgets(
    'a server-acknowledged unread reminder holds a queued receipt until an explicit read',
    (tester) async {
      final marked = room(reminder: true);
      final replay = ReadTestBackend(
        initialWorkspace: WorkspaceSnapshot(
          readProgress: {
            marked.id: const RoomReadProgress(
              seen: r'$y',
              pending: true,
              reminder: true,
            ),
          },
        ),
      );
      final restored = ChatController(replay);
      restored.reads.roomUpdate(marked);
      expect(restored.reads.forRoom(marked.id)!.reminder, isNull);
      restored.connection.value = ConnectionStatus.online;
      final sender = ReadCoordinator(restored, desktop: desktop);
      try {
        await sender.start();
        await tester.pump(const Duration(milliseconds: 250));
        expect(replay.calls, isEmpty);
        restored.reads.markRead(marked);
        for (var tick = 0; tick < 5; tick++) {
          await tester.pump(const Duration(milliseconds: 250));
        }
        expect(replay.calls.map((call) => call.$2), [
          null,
          marked.latestEventId,
        ]);
      } finally {
        await tester.runAsync(sender.dispose);
        await tester.runAsync(restored.dispose);
        await replay.roomStream.close();
      }
    },
  );
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    genericTestWidgets(
      '${platform.name} read exposure follows foreground activity without a desktop window',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        try {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          await prepare(tester);
          report([r'$y']);
          await tester.pump(const Duration(seconds: 1));
          expect(backend.calls, isEmpty);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump(const Duration(milliseconds: 300));
          expect(
            controller.reads.locallyViewed(backend.current.id, r'$y'),
            isTrue,
          );
        } finally {
          await reads.dispose();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    genericTestWidgets(
      'only a queued send dismisses the divider and preserves unread gaps',
      (tester) async {
        await prepare(tester);
        final roomId = backend.current.id;
        expect(controller.unreadDivider.value, r'$y');
        backend.failSend = true;
        await expectLater(
          controller.submitMessage(roomId, 'Reply'),
          throwsA(isA<ChatFailure>()),
        );
        expect(controller.unreadDivider.value, r'$y');

        backend.failSend = false;
        await controller.submitMessage(roomId, 'Reply');
        expect(controller.unreadDivider.value, isNull);
        expect(controller.reads.firstUnread(roomId), r'$y');
        expect(controller.rooms.value.single.unreadCount, 3);
        backend.timelines[controller.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: controller.timelineGeneration,
            sequence: 1,
            messages: ids.map(message).toList(),
            readStartKnown: true,
          ),
        );
        await tester.pump();
        expect(controller.unreadDivider.value, isNull);
        desktop.eventStream.add(const DesktopFocusChanged(false));
        await tester.pump();
        expect(controller.unreadDivider.value, r'$y');
      },
    );
  }

  genericTestWidgets(
    'a late send in a previous room preserves the new room divider',
    (tester) async {
      await prepare(tester);
      final oldRoom = backend.current;
      backend.sendGate = Completer<void>();
      final pending = controller.sendText(oldRoom.id, 'Queued slowly');
      final other = ChatRoom(
        id: '!other:test',
        name: 'Other',
        unreadCount: 3,
        latestEventId: ids.last,
        readEventId: ids.first,
        fullyReadEventId: ids.first,
      );
      backend.roomStream.add(
        RoomListUpdate(
          rooms: [oldRoom, other],
          status: ConnectionStatus.online,
        ),
      );
      await controller.selectRoom(other);
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: ids.map(message).toList(),
          readStartKnown: true,
        ),
      );
      await tester.pump();
      expect(controller.unreadDivider.value, r'$y');
      backend.sendGate!.complete();
      await pending;
      expect(controller.unreadDivider.value, r'$y');
    },
  );

  genericTestWidgets(
    'an active arrival stays unmarked and a hidden arrival survives a late enqueue',
    (tester) async {
      backend.current = room(latest: ids.first, unread: 0);
      await prepare(tester, messages: [message(ids.first)]);
      Future<void> arrive(int index) async {
        backend.current = room(latest: ids[index], unread: 1);
        backend.roomStream.add(
          RoomListUpdate(
            rooms: [backend.current],
            status: ConnectionStatus.online,
            actionRevision: backend.revision,
          ),
        );
        backend.timelines[controller.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: controller.timelineGeneration,
            sequence: index,
            messages: ids.take(index + 1).map(message).toList(),
            readEventId: ids.first,
            fullyReadEventId: ids.first,
            readStartKnown: true,
          ),
        );
        await tester.pump();
      }

      await arrive(1);
      expect(controller.reads.firstUnread(backend.current.id), ids[1]);
      expect(controller.unreadDivider.value, isNull);
      report([ids[1]]);
      await tester.pump(const Duration(milliseconds: 300));
      backend.sendGate = Completer<void>();
      final pending = controller.submitMessage(backend.current.id, 'Reply');
      final uncover = controller.obscureConversation();
      await arrive(2);
      expect(controller.unreadDivider.value, ids[2]);
      backend.sendGate!.complete();
      await pending;
      uncover();
      await tester.pump(const Duration(seconds: 1));
      expect(controller.unreadDivider.value, ids[2]);
    },
  );

  genericTestWidgets(
    'focus and actual visibility drive reads even with notifications disabled',
    (tester) async {
      await prepare(tester);
      report([r'$y']);
      await tester.pump(const Duration(milliseconds: 249));
      expect(controller.rooms.value.single.unreadCount, 3);
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.rooms.value.single.unreadCount, 2);
      expect(backend.calls, isEmpty); // The server is not the UI's read clock.
      await tester.pump(const Duration(milliseconds: 220));
      expect(backend.calls.single.$2, r'$y');
      expect(backend.calls.single.$3, r'$y');
      expect(backend.calls.single.$4, isFalse);
      expect(controller.reads.forRoom(backend.current.id)!.pending, isFalse);
    },
  );

  genericTestWidgets(
    'unfocused/obscured time and stale room generations cannot mark content read',
    (tester) async {
      await prepare(tester);
      desktop.eventStream.add(const DesktopFocusChanged(false));
      report([r'$y']);
      await tester.pump(const Duration(seconds: 1));
      expect(backend.calls, isEmpty);
      desktop.eventStream.add(const DesktopFocusChanged(true));
      await tester.pump(const Duration(milliseconds: 150));
      final uncover = controller.obscureConversation();
      await tester.pump(const Duration(seconds: 1));
      expect(backend.calls, isEmpty);
      uncover();
      await tester.pump(const Duration(milliseconds: 249));
      expect(controller.rooms.value.single.unreadCount, 3);
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.rooms.value.single.unreadCount, 2);
      controller.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: controller.timelineGeneration - 1,
        messages: const [MessageVisibility(r'$b', 0, 1, 1)],
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        controller.reads.locallyViewed(backend.current.id, r'$b'),
        isFalse,
      );
    },
  );

  genericTestWidgets(
    'offline progress is persisted, retried and never restored as unread by stale counts',
    (tester) async {
      backend.fail = true;
      await prepare(tester);
      report([r'$y', r'$b', r'$a']);
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.rooms.value.single.unreadCount, 0);
      expect(backend.saved!.readProgress[backend.current.id]!.pending, isTrue);
      expect(controller.readWarning.value, isNotNull);
      backend.fail = false;
      await tester.pump(const Duration(seconds: 2));
      expect(backend.calls.length, greaterThanOrEqualTo(2));
      expect(controller.reads.forRoom(backend.current.id)!.pending, isFalse);
      expect(controller.rooms.value.single.unreadCount, 0);
      expect(controller.readWarning.value, isNull);
    },
  );

  genericTestWidgets(
    'newer visibility remains queued while an older request is in flight',
    (tester) async {
      backend.gate = Completer<void>();
      await prepare(tester);
      report([r'$y']);
      await tester.pump(const Duration(milliseconds: 500));
      expect(backend.calls.length, 1);
      report([r'$b']);
      await tester.pump(const Duration(milliseconds: 300));
      controller.setPublicReadReceipts(true);
      backend.gate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(backend.calls.last.$2, r'$b');
      expect(backend.calls.last.$4, isTrue);
      expect(controller.reads.forRoom(backend.current.id)!.pending, isFalse);
      expect(controller.rooms.value.single.unreadCount, 1);
    },
  );

  genericTestWidgets(
    'continuous arrivals do not debounce a visible message forever',
    (tester) async {
      await prepare(tester);
      report([r'$y']);
      for (var i = 1; i <= 8; i++) {
        final fresh = '\$new-$i';
        backend.current = room(latest: fresh, unread: 3 + i);
        backend.roomStream.add(
          RoomListUpdate(
            rooms: [backend.current],
            status: ConnectionStatus.online,
            actionRevision: backend.revision,
          ),
        );
        backend.timelines[1]!.add(
          TimelineBatch(
            subscriptionId: 1,
            sequence: i,
            messages: [
              ...ids.map(message),
              for (var j = 1; j <= i; j++) message('\$new-$j'),
            ],
            readEventId: r'$z',
            fullyReadEventId: r'$z',
            readStartKnown: true,
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        report([r'$y']);
      }
      expect(backend.calls, isNotEmpty);
      expect(controller.reads.locallyViewed(backend.current.id, r'$y'), isTrue);
      expect(controller.rooms.value.single.unreadCount, greaterThan(0));
    },
  );

  genericTestWidgets(
    'a decrypted replacement must be laid out and viewed before its placeholder counts as read',
    (tester) async {
      await prepare(
        tester,
        messages: [
          message(r'$z'),
          message(r'$y', kind: MessageKind.missingKeys),
        ],
      );
      final placeholder = controller.timeline.value.messages.last;
      controller.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: 1,
        messages: [
          MessageVisibility(
            r'$y',
            0,
            1,
            1,
            content: Object.hash(placeholder.body, placeholder.kind),
          ),
        ],
      );
      backend.timelines[1]!.add(
        TimelineBatch(
          subscriptionId: 1,
          sequence: 1,
          messages: [message(r'$z'), message(r'$y')],
          readEventId: r'$z',
          fullyReadEventId: r'$z',
          readStartKnown: true,
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(backend.calls, isEmpty);
      report([r'$y']);
      await tester.pump(const Duration(milliseconds: 500));
      expect(backend.calls.single.$2, r'$y');
    },
  );

  genericTestWidgets(
    'a tall message is read only after its actual rendered portions have been viewed',
    (tester) async {
      tester.view.resetPhysicalSize();
      await tester.binding.setSurfaceSize(const Size(1000, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final tall = ChatMessage(
        id: r'$y',
        eventId: r'$y',
        senderId: '@other:test',
        senderName: 'Other',
        body: List.generate(
          45,
          (i) => 'Line $i of the tall message',
        ).join('\n'),
        timestamp: DateTime(2026),
      );
      await prepare(tester, messages: [message(r'$z'), tall]);
      final layout = TimelineLayout();
      addTearDown(layout.dispose);
      await tester.pumpWidget(
        BloatApplication(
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
      expect(
        controller.reads.locallyViewed(backend.current.id, r'$y'),
        isFalse,
      );
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      final max = scrollable.position.maxScrollExtent;
      for (var offset = 120.0; offset < max + 120; offset += 120) {
        scrollable.position.jumpTo(offset.clamp(0, max));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(controller.reads.locallyViewed(backend.current.id, r'$y'), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.flushLocalState();
    },
  );
}
