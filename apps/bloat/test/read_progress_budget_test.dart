import 'dart:convert';
import 'dart:io';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/workspace_store.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'support/generic_platform.dart';

class DiskReadsBackend extends WorkspaceTestBackend {
  DiskReadsBackend(this.store);
  final WorkspaceStore store;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) => store.write(value);
}

ChatMessage readMessage(String event) => ChatMessage(
  id: event,
  eventId: event,
  senderId: '@peer:test',
  senderName: 'Peer',
  body: 'Message',
  timestamp: DateTime(2026),
);

int readBytes(ReadTracker tracker) => utf8
    .encode(
      jsonEncode(
        tracker.progress.map((key, value) => MapEntry(key, value.toJson())),
      ),
    )
    .length;

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'visible coverage resumes after pending sync frees a cache slot',
    (tester) async {
      final initial = {
        for (var i = 0; i < maxReadProgressRooms; i++)
          '!pending$i:test': RoomReadProgress(seen: '\$saved$i', pending: true),
      };
      final backend =
          ReadTestBackend(
              initialWorkspace: WorkspaceSnapshot(readProgress: initial),
            )
            ..current = const ChatRoom(
              id: '!fresh:test',
              name: 'Fresh',
              latestEventId: r'$visible',
              unreadCount: 1,
            );
      final controller = ChatController(backend)..start();
      final desktop = TestDesktop()
        ..current = const DesktopStatus(permission: 'denied', focused: true);
      // Acknowledge one request explicitly below, without draining all 2,000
      // fixture requests; exposure and recovery run through the real coordinator.
      final coordinator = ReadCoordinator(
        controller,
        desktop: desktop,
        sendUpdates: false,
      );
      try {
        backend.roomStream.add(
          RoomListUpdate(
            rooms: [
              for (var i = 0; i < maxReadProgressRooms; i++)
                ChatRoom(id: '!pending$i:test', name: 'Pending $i'),
              backend.current,
            ],
            status: ConnectionStatus.online,
          ),
        );
        await controller.selectRoom(backend.current);
        backend.timelines[controller.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: controller.timelineGeneration,
            sequence: 0,
            messages: [readMessage(r'$visible')],
            readStartKnown: true,
          ),
        );
        await tester.pump();
        await coordinator.start();
        controller.visibility.value = ConversationVisibility(
          roomId: backend.current.id,
          generation: controller.timelineGeneration,
          messages: const [MessageVisibility(r'$visible', 0, 1, 1)],
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(controller.reads.forRoom(backend.current.id), isNull);
        expect(controller.readWarning.value, isNotNull);
        controller.reads.acknowledge(
          '!pending0:test',
          initial['!pending0:test']!,
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(controller.reads.forRoom(backend.current.id)!.seen, r'$visible');
        expect(controller.reads.forRoom(backend.current.id)!.pending, isTrue);
        expect(controller.reads.progress.length, maxReadProgressRooms);
        expect(controller.readWarning.value, isNull);
      } finally {
        await tester.runAsync(() async {
          await coordinator.dispose();
          await controller.dispose();
          await backend.roomStream.close();
          await desktop.eventStream.close();
        });
      }
    },
  );

  test('automatic growth beyond 2000 joined rooms cannot block encrypted draft saving', () async {
    final directory = await Directory.systemTemp.createTemp(
      'bloat-read-budget-',
    );
    final store = WorkspaceStore(
      file: File('${directory.path}/workspace.enc'),
      accountId: 'synthetic',
      storeSecret: 'ab' * 32,
    );
    final controller = ChatController(DiskReadsBackend(store));
    try {
      expect(controller.saveDraft('!draft:test', 'Before reading'), isTrue);
      await controller.flushLocalStateChecked();
      for (var i = 0; i <= maxReadProgressRooms; i++) {
        controller.reads.timelineUpdate(
          TimelineState(
            room: ChatRoom(id: '!room$i:test', name: 'Room $i'),
          ),
        );
      }
      expect(controller.reads.progress.length, maxReadProgressRooms);
      expect(controller.reads.progress.containsKey('!room0:test'), isFalse);
      expect(controller.reads.progress.containsKey('!room2000:test'), isTrue);
      expect(controller.saveDraft('!draft:test', 'After reading'), isTrue);
      await controller.flushLocalStateChecked();
      final restored = await store.read();
      expect(restored.drafts['!draft:test'], 'After reading');
      expect(restored.readProgress.length, maxReadProgressRooms);
      expect(controller.workspaceWarning.value, isNull);
    } finally {
      await controller.dispose();
      await directory.delete(recursive: true);
    }
  });

  test('a full cache preserves pending receipts and reminders, then resumes after acknowledgement', () {
    const pending = RoomReadProgress(seen: r'$saved', pending: true);
    const reminder = RoomReadProgress(reminder: true, reminderPending: true);
    final tracker = ReadTracker({
      '!receipt:test': pending,
      '!reminder:test': reminder,
    }, maxRooms: 2);
    addTearDown(tracker.dispose);
    const fresh = ChatRoom(
      id: '!fresh:test',
      name: 'Fresh',
      latestEventId: r'$new',
      unreadCount: 1,
    );
    tracker.timelineUpdate(
      TimelineState(
        room: fresh,
        messages: [readMessage(r'$new')],
        readStartKnown: true,
      ),
    );
    expect(tracker.capacityWarning, isNotNull);
    expect(tracker.progress.keys, ['!receipt:test', '!reminder:test']);
    expect(
      tracker.recordVisible(
        fresh.id,
        const MessageVisibility(r'$new', 0, 1, 1),
      ),
      isFalse,
    );
    expect(tracker.progress['!receipt:test'], same(pending));
    expect(tracker.progress['!reminder:test'], same(reminder));
    expect(() => tracker.remind(fresh.id), throwsA(isA<ChatFailure>()));
    // A server-confirmed acknowledgement makes this old cache entry evictable.
    tracker.acknowledge('!receipt:test', pending);
    expect(
      tracker.recordVisible(
        fresh.id,
        const MessageVisibility(r'$new', 0, 1, 1),
      ),
      isTrue,
    );
    expect(tracker.progress.length, 2);
    expect(tracker.progress['!reminder:test'], same(reminder));
    expect(tracker.progress[fresh.id]!.seen, r'$new');
    expect(tracker.progress[fresh.id]!.pending, isTrue);
    expect(tracker.capacityWarning, isNull);
    WorkspaceSnapshot.fromJson(
      WorkspaceSnapshot(readProgress: tracker.progress).toJson(),
    );
  });

  test('the UTF-8 byte budget evicts old cached state before pending work', () {
    const pending = RoomReadProgress(seen: r'$saved', pending: true);
    final largeEvent = '\$${'🍀' * 100}';
    final cached = RoomReadProgress(viewed: [largeEvent]);
    final initial = {'!pending:test': pending, '!old:test': cached};
    final budget = utf8
        .encode(
          jsonEncode(
            initial.map((key, value) => MapEntry(key, value.toJson())),
          ),
        )
        .length;
    final tracker = ReadTracker(initial, maxBytes: budget);
    addTearDown(tracker.dispose);
    const room = ChatRoom(id: '!new:test', name: 'New');
    tracker.roomUpdate(room);
    tracker.recordThreadViewed(room.id, readMessage(largeEvent));
    expect(tracker.progress.keys, ['!pending:test', '!new:test']);
    expect(tracker.progress['!pending:test'], same(pending));
    expect(readBytes(tracker), lessThanOrEqualTo(budget));
    expect(tracker.capacityWarning, isNull);
  });

  test('acknowledgement at the byte boundary cannot leave a forever-pending receipt', () {
    const pending = RoomReadProgress(seen: r'$saved', pending: true);
    final initial = {'!pending:test': pending};
    final budget = utf8
        .encode(
          jsonEncode(
            initial.map((key, value) => MapEntry(key, value.toJson())),
          ),
        )
        .length;
    final tracker = ReadTracker(initial, maxBytes: budget);
    addTearDown(tracker.dispose);
    tracker.acknowledge('!pending:test', pending);
    // false occupies one more JSON byte than true. Release the acknowledged
    // cache entry instead of retaining an unsendable pending flag at the limit.
    expect(tracker.progress, isEmpty);
    expect(tracker.capacityWarning, isNull);
    expect(readBytes(tracker), lessThanOrEqualTo(budget));
  });

  test(
    'unpersistable automatic event IDs never poison an unrelated workspace',
    () {
      final tracker = ReadTracker({});
      addTearDown(tracker.dispose);
      final event = '\$${'x' * 512}';
      const room = ChatRoom(id: '!room:test', name: 'Room', unreadCount: 1);
      tracker.timelineUpdate(
        TimelineState(room: room, messages: [readMessage(event)]),
      );
      expect(
        tracker.recordVisible(room.id, MessageVisibility(event, 0, 1, 1)),
        isFalse,
      );
      expect(tracker.forRoom(room.id)!.pending, isFalse);
      final saved = WorkspaceSnapshot.fromJson(
        WorkspaceSnapshot(
          drafts: const {'!draft:test': 'Still saved'},
          readProgress: tracker.progress,
        ).toJson(),
      );
      expect(saved.drafts['!draft:test'], 'Still saved');
    },
  );
}
