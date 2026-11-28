import 'package:bloat/core/chat_account_state.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'thread_read_coordinator_test.dart' show ThreadReadsFixture;
import 'support/generic_platform.dart';

const _pendingRoom = ChatRoom(id: '!pending:test', name: 'Pending receipts');

Map<String, ThreadReadPosition> pendingReads() => {
  for (var i = 0; i < maxThreadReads; i++)
    conversationKey(_pendingRoom.id, '\$root$i'): ThreadReadPosition(
      _pendingRoom.id,
      '\$root$i',
      '\$seen$i',
    ),
};

const _root = r'$new-root';
const _older = r'$older';
const _seen = r'$seen';
const _newer = r'$newer';

ChatMessage row(String event, {String? body}) => ChatMessage(
  id: event,
  eventId: event,
  senderId: '@peer:test',
  senderName: 'Peer',
  body: body ?? event,
  timestamp: DateTime(2026),
);

class _ConcurrentBackend extends ThreadReadsFixture
    implements ConcurrentTimelineBackend {
  _ConcurrentBackend({required super.initialWorkspace});
  final view = ThreadReadsFixture();

  @override
  Future<ChatBackend> createTimelineView() async => view;
}

class _VisibleFixture {
  _VisibleFixture(this.backend) : main = ChatController(backend)..start();

  final ThreadReadsFixture backend;
  final ChatController main;
  late final ChatController pane;
  late final ReadCoordinator coordinator;
  final desktop = TestDesktop()
    ..current = const DesktopStatus(permission: 'denied', focused: true);
  int sequence = 0;
  String get room => backend.current.id;
  String get key => conversationKey(room, _root);
  ThreadReadsFixture get view => backend is _ConcurrentBackend
      ? (backend as _ConcurrentBackend).view
      : backend;

  static Future<_VisibleFixture> create(bool side) async {
    final initial = WorkspaceSnapshot(threadReads: pendingReads());
    final fixture = _VisibleFixture(
      side
          ? _ConcurrentBackend(initialWorkspace: initial)
          : ThreadReadsFixture(initialWorkspace: initial),
    );
    fixture.backend.roomStream.add(
      RoomListUpdate(
        rooms: [fixture.backend.current, _pendingRoom],
        status: ConnectionStatus.online,
      ),
    );
    await fixture.main.selectRoom(fixture.backend.current);
    await fixture.main.openThread(fixture.backend.current, _root);
    fixture.pane = fixture.main.threadPanel.value ?? fixture.main;
    fixture.publish();
    await Future<void>.delayed(Duration.zero);
    fixture.coordinator = ReadCoordinator(
      fixture.pane,
      desktop: fixture.desktop,
      sendUpdates: false,
    );
    return fixture;
  }

  void publish({String? changedBody}) =>
      view.timelines[pane.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: sequence++,
          messages: [
            row(_root),
            row(_older),
            row(_seen, body: changedBody),
            row(_newer),
            ChatMessage(
              id: 'local-echo',
              senderId: '@self:test',
              senderName: 'Self',
              body: 'Pending send',
              timestamp: DateTime(2026),
              isOwn: true,
            ),
          ],
        ),
      );

  void report(String event) => pane.visibility.value = ConversationVisibility(
    roomId: room,
    generation: pane.timelineGeneration,
    messages: [MessageVisibility(event, 0, 1, 1)],
  );

  Future<void> decline(WidgetTester tester) async {
    await coordinator.start();
    report(_seen);
    await tester.pump(const Duration(milliseconds: 250));
    expect(pane.reads.locallyViewed(room, _seen), isTrue);
    expect(main.threadReads.value.containsKey(key), isFalse);
    expect(main.readWarning.value, contains('Thread read tracking is full'));
    expect(main.threadReads.value.length, maxThreadReads);
  }

  void freeOne() {
    final entry = main.threadReads.value.entries.first;
    main.acknowledgeThreadRead(entry.key, entry.value);
  }

  Future<void> dispose() async {
    await coordinator.dispose();
    await main.dispose();
    await backend.roomStream.close();
    if (backend is _ConcurrentBackend) await view.roomStream.close();
    await desktop.eventStream.close();
  }
}

void main() {
  useGenericPlatform();
  test('count exhaustion preserves every accepted entry and permits retry', () {
    final state = ChatAccountState();
    addTearDown(state.dispose);
    final initial = pendingReads();
    for (final position in initial.values) {
      expect(state.recordThreadRead(position), isTrue);
    }
    final before = state.threadReads.value;
    const next = ThreadReadPosition('!new:test', r'$root', r'$seen');
    expect(state.recordThreadRead(next), isFalse);
    expect(state.threadReads.value, same(before));
    expect(state.threadReadCapacityWarning, isNotNull);
    expect(
      state.threadReceiptFrontier(
        conversationKey(next.roomId, next.rootEventId),
      ),
      isNull,
    );
    for (final entry in initial.entries) {
      expect(state.threadReads.value[entry.key], same(entry.value));
    }
    final first = initial.entries.first;
    expect(state.acknowledgeThreadRead(first.key, first.value), isTrue);
    expect(state.recordThreadRead(next), isTrue);
    expect(state.threadReads.value.length, maxThreadReads);
    expect(state.threadReadCapacityWarning, isNull);
  });

  test(
    'existing thread advances at count capacity without losing other work',
    () {
      final state = ChatAccountState();
      addTearDown(state.dispose);
      final initial = pendingReads();
      for (final position in initial.values) {
        state.recordThreadRead(position);
      }
      final first = initial.entries.first;
      final next = ThreadReadPosition(
        first.value.roomId,
        first.value.rootEventId,
        r'$newer',
      );
      expect(state.recordThreadRead(next), isTrue);
      expect(state.threadReads.value.length, maxThreadReads);
      expect(state.threadReads.value[first.key], same(next));
      expect(state.acknowledgeThreadRead(first.key, first.value), isFalse);
      for (final entry in initial.entries.skip(1)) {
        expect(state.threadReads.value[entry.key], same(entry.value));
      }
    },
  );

  test('byte exhaustion preserves a smaller pending position and its acknowledgement', () {
    final state = ChatAccountState();
    addTearDown(state.dispose);
    for (var i = 0; i < 4; i++) {
      expect(
        state.recordThreadRead(
          ThreadReadPosition(
            '$i${'\u0001' * 4000}',
            '\u0002' * 4000,
            '\u0003' * 4000,
          ),
        ),
        isTrue,
      );
    }
    const original = ThreadReadPosition('!small:test', r'$root', r'$short');
    expect(state.recordThreadRead(original), isTrue);
    final before = state.threadReads.value;
    final key = conversationKey(original.roomId, original.rootEventId);
    final larger = ThreadReadPosition(
      original.roomId,
      original.rootEventId,
      '\u0004' * 4000,
    );
    expect(
      threadReadBytes({...before, key: larger}),
      greaterThan(maxThreadReadBytes),
    );
    expect(state.recordThreadRead(larger), isFalse);
    expect(state.threadReads.value, same(before));
    expect(state.threadReads.value[key], same(original));
    expect(state.threadReceiptFrontier(key), original.eventId);
    expect(state.threadReadCapacityWarning, isNotNull);
    expect(
      state.recordThreadRead(
        ThreadReadPosition('!another:test', r'$other', '\u0004' * 4000),
      ),
      isFalse,
    );
    expect(state.threadReads.value, same(before));
    expect(state.acknowledgeThreadRead(key, original), isTrue);
    expect(state.threadReads.value.length, 4);
    expect(
      threadReadBytes(state.threadReads.value),
      lessThanOrEqualTo(maxThreadReadBytes),
    );
  });

  test(
    'a full queue persists and cold-replays all accepted work beside drafts',
    () async {
      final initial = pendingReads();
      final backend = ThreadReadsFixture(
        initialWorkspace: WorkspaceSnapshot(threadReads: initial),
      );
      final controller = ChatController(backend);
      WorkspaceSnapshot saved;
      try {
        expect(
          controller.recordThreadRead('!new:test', r'$new', r'$newest'),
          isFalse,
        );
        controller.saveDraft('!draft:test', 'A draft still saves');
        await controller.flushLocalState();
        saved = WorkspaceSnapshot.fromJson(backend.saved!.toJson());
        expect(saved.threadReads.keys, initial.keys);
        expect(saved.drafts['!draft:test'], 'A draft still saves');
        expect(controller.workspaceWarning.value, isNull);
      } finally {
        await controller.dispose();
        await backend.roomStream.close();
      }
      final restoredBackend = ThreadReadsFixture(initialWorkspace: saved)
        ..offline = false;
      final restored = ChatController(restoredBackend);
      restored.connection.value = ConnectionStatus.online;
      final desktop = TestDesktop();
      final coordinator = ReadCoordinator(restored, desktop: desktop);
      try {
        await coordinator.start();
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (restored.threadReads.value.isNotEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          restoredBackend.threadCalls.map((call) => call.$2),
          initial.values.map((position) => position.rootEventId),
        );
        expect(restored.threadReads.value, isEmpty);
      } finally {
        await coordinator.dispose();
        await restored.dispose();
        await restoredBackend.roomStream.close();
        await desktop.eventStream.close();
      }
    },
  );

  for (final side in [false, true]) {
    genericTestWidgets(
      '${side ? 'side' : 'inline'} pane retries unchanged completed visibility when capacity frees',
      (tester) async {
        final fixture = (await tester.runAsync(
          () => _VisibleFixture.create(side),
        ))!;
        addTearDown(() => tester.runAsync(fixture.dispose));
        await fixture.decline(tester);
        final visibility = fixture.pane.visibility.value;
        fixture.freeOne();
        expect(fixture.pane.visibility.value, same(visibility));
        expect(fixture.main.threadReads.value[fixture.key]!.eventId, _seen);
        expect(fixture.main.threadReads.value.length, maxThreadReads);
        expect(fixture.main.readWarning.value, isNull);
        await fixture.main.flushLocalState();
        expect(fixture.backend.saved!.threadReads[fixture.key]!.eventId, _seen);
      },
    );
  }

  for (final interruption in ['blur', 'obscure', 'pause']) {
    genericTestWidgets(
      'declined local observation retries after $interruption ends',
      (tester) async {
        final fixture = (await tester.runAsync(
          () => _VisibleFixture.create(true),
        ))!;
        addTearDown(() => tester.runAsync(fixture.dispose));
        await fixture.decline(tester);
        void Function()? reveal;
        switch (interruption) {
          case 'blur':
            fixture.desktop.eventStream.add(const DesktopFocusChanged(false));
          case 'obscure':
            reveal = fixture.main.obscureConversation();
          case 'pause':
            fixture.coordinator.pause();
        }
        fixture.freeOne();
        expect(
          fixture.main.threadReads.value.containsKey(fixture.key),
          isFalse,
        );
        switch (interruption) {
          case 'blur':
            fixture.desktop.eventStream.add(const DesktopFocusChanged(true));
          case 'obscure':
            reveal!();
          case 'pause':
            fixture.coordinator.resume();
        }
        await tester.pump();
        expect(fixture.main.threadReads.value[fixture.key]!.eventId, _seen);
        await fixture.main.flushLocalState();
      },
    );
  }

  genericTestWidgets(
    'later declined observations replace the candidate without an older read rewinding it',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => _VisibleFixture.create(true),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      await fixture.decline(tester);
      fixture.report(_newer);
      await tester.pump(const Duration(milliseconds: 250));
      fixture.report(_older);
      await tester.pump(const Duration(milliseconds: 250));
      fixture.report(_newer);
      fixture.freeOne();
      expect(fixture.main.threadReads.value[fixture.key]!.eventId, _newer);
      await fixture.main.flushLocalState();
    },
  );

  genericTestWidgets(
    'changed content cannot reuse a declined completed observation',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => _VisibleFixture.create(true),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      await fixture.decline(tester);
      fixture.publish(changedBody: 'Changed after dwell');
      await tester.pump();
      fixture.freeOne();
      expect(fixture.main.threadReads.value.containsKey(fixture.key), isFalse);
      await fixture.main.flushLocalState();
    },
  );

  genericTestWidgets(
    'stale visibility cannot retry until the current generation is visible again',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => _VisibleFixture.create(true),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      await fixture.decline(tester);
      fixture.pane.visibility.value = ConversationVisibility(
        roomId: fixture.room,
        generation: fixture.pane.timelineGeneration - 1,
        messages: const [MessageVisibility(_seen, 0, 1, 1)],
      );
      fixture.freeOne();
      expect(fixture.main.threadReads.value.containsKey(fixture.key), isFalse);
      fixture.report(_seen);
      expect(fixture.main.threadReads.value[fixture.key]!.eventId, _seen);
      await fixture.main.flushLocalState();
    },
  );

  genericTestWidgets(
    'navigation cannot retarget a declined observation to another thread',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => _VisibleFixture.create(false),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      await fixture.decline(tester);
      final oldGeneration = fixture.pane.timelineGeneration;
      await tester.runAsync(() async {
        await fixture.main.openThread(fixture.backend.current, r'$other-root');
        fixture.view.timelines[fixture.pane.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: fixture.pane.timelineGeneration,
            sequence: 0,
            messages: [row(r'$other-root'), row(_seen)],
          ),
        );
        await Future<void>.delayed(Duration.zero);
      });
      expect(fixture.pane.timelineGeneration, greaterThan(oldGeneration));
      fixture.report(_seen);
      fixture.freeOne();
      await tester.pump();
      expect(fixture.main.threadReads.value.containsKey(fixture.key), isFalse);
      expect(
        fixture.main.threadReads.value.containsKey(
          conversationKey(fixture.room, r'$other-root'),
        ),
        isFalse,
      );
      await fixture.main.flushLocalState();
    },
  );

  genericTestWidgets(
    'disposal prevents a declined observation from being queued later',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => _VisibleFixture.create(true),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      await fixture.decline(tester);
      await tester.runAsync(fixture.coordinator.dispose);
      fixture.freeOne();
      expect(fixture.main.threadReads.value.containsKey(fixture.key), isFalse);
      await fixture.main.flushLocalState();
    },
  );

  genericTestWidgets(
    'an inline thread cannot replay another device private room marker',
    (tester) async {
      final backend =
          ThreadReadsFixture(
              initialWorkspace: WorkspaceSnapshot(threadReads: pendingReads()),
            )
            ..current = const ChatRoom(
              id: '!remote:test',
              name: 'Remote',
              readEventId: r'$remote',
              fullyReadEventId: r'$base',
              latestEventId: r'$remote',
              unreadCount: 1,
            );
      final main = (await tester.runAsync(
        () async => ChatController(backend)..start(),
      ))!;
      final desktop = TestDesktop()
        ..current = const DesktopStatus(permission: 'denied', focused: true);
      final coordinator = ReadCoordinator(
        main,
        desktop: desktop,
        sendUpdates: false,
      );
      addTearDown(
        () => tester.runAsync(() async {
          await coordinator.dispose();
          await main.dispose();
          await backend.roomStream.close();
          await desktop.eventStream.close();
        }),
      );
      await tester.runAsync(() async {
        backend.roomStream.add(
          RoomListUpdate(
            rooms: [backend.current, _pendingRoom],
            status: ConnectionStatus.online,
          ),
        );
        await main.selectRoom(backend.current);
        backend.timelines[main.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: main.timelineGeneration,
            sequence: 0,
            readEventId: r'$remote',
            fullyReadEventId: r'$base',
            readStartKnown: true,
            messages: [row(r'$base'), row(r'$gap'), row(r'$remote')],
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          main.reads.forRoom(backend.current.id)!.viewed,
          contains(r'$remote'),
        );
        await main.openThread(backend.current, r'$remote');
        backend.timelines[main.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: main.timelineGeneration,
            sequence: 0,
            messages: [row(r'$remote'), row(r'$reply')],
          ),
        );
        await Future<void>.delayed(Duration.zero);
      });
      main.setPublicReadReceipts(true);
      await coordinator.start();
      main.visibility.value = ConversationVisibility(
        roomId: backend.current.id,
        generation: main.timelineGeneration,
        messages: const [MessageVisibility(r'$remote', 0, 1, 1)],
      );
      final first = main.threadReads.value.entries.first;
      main.acknowledgeThreadRead(first.key, first.value);
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        main.threadReads.value.containsKey(
          conversationKey(backend.current.id, r'$remote'),
        ),
        isFalse,
      );
      expect(backend.threadCalls, isEmpty);
      await main.flushLocalState();
    },
  );

  genericTestWidgets(
    'capacity warning survives a failed receipt sync instead of claiming every read is saved',
    (tester) async {
      final backend = ThreadReadsFixture(
        initialWorkspace: WorkspaceSnapshot(threadReads: pendingReads()),
      );
      final controller = (await tester.runAsync(
        () async => ChatController(backend),
      ))!;
      final desktop = TestDesktop();
      final coordinator = ReadCoordinator(controller, desktop: desktop);
      addTearDown(
        () => tester.runAsync(() async {
          await coordinator.dispose();
          await controller.dispose();
          await backend.roomStream.close();
          await desktop.eventStream.close();
        }),
      );
      controller.recordThreadRead('!new:test', r'$root', r'$seen');
      final warning = controller.readWarning.value;
      controller.connection.value = ConnectionStatus.online;
      await coordinator.start();
      await tester.pump(const Duration(milliseconds: 200));
      expect(backend.threadCalls, hasLength(maxThreadReads));
      expect(controller.readWarning.value, warning);
      expect(controller.readWarning.value, contains('have not been saved'));
      await tester.runAsync(coordinator.dispose);
      await controller.flushLocalState();
    },
  );

  test(
    'freeing capacity does not clear an unrelated replacement error',
    () async {
      final backend = ThreadReadsFixture(
        initialWorkspace: WorkspaceSnapshot(threadReads: pendingReads()),
      );
      final controller = ChatController(backend);
      try {
        controller.recordThreadRead('!new:test', r'$root', r'$seen');
        controller.readWarning.value = 'The Matrix connection stopped.';
        final first = controller.threadReads.value.entries.first;
        controller.acknowledgeThreadRead(first.key, first.value);
        expect(controller.readWarning.value, 'The Matrix connection stopped.');
      } finally {
        await controller.dispose();
        await backend.roomStream.close();
      }
    },
  );
}
