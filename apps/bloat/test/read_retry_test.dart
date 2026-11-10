import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_state_test.dart' show room, message, window, viewed;
import 'thread_read_coordinator_test.dart' show ThreadReadsFixture;

const _room = '!room:test';
const _root = r'$root';
const _seen = r'$y';
const _rejected = ChatFailure(
  'The server rejected this read update. Check account access and retry.',
  kind: ChatFailureKind.roomUnavailable,
);

enum _Operation { room, thread, reminder }

class _Backend extends ThreadReadsFixture {
  _Backend(WorkspaceSnapshot workspace) : super(initialWorkspace: workspace) {
    offline = false;
  }
  ChatFailure? roomFailure, threadFailure, reminderFailure;
  final roomFailures = <String, ChatFailure>{};
  Completer<void>? roomGate, threadGate, reminderGate;

  @override
  Future<RoomChange> advanceReadState(
    String roomId,
    String seenEventId,
    String? fullyReadEventId,
    bool sharePublic,
  ) async {
    calls.add((roomId, seenEventId, fullyReadEventId, sharePublic));
    final failure = roomFailures[roomId] ?? roomFailure;
    await roomGate?.future;
    if (failure != null) throw failure;
    return RoomChange(revision: ++revision, room: current);
  }

  @override
  Future<RoomChange> setRoomUnread(String roomId, bool unread) async {
    calls.add((roomId, null, null, unread));
    final failure = reminderFailure;
    await reminderGate?.future;
    if (failure != null) throw failure;
    return RoomChange(revision: ++revision, room: current);
  }

  @override
  Future<void> markThreadRead(
    String roomId,
    String root,
    String event,
    bool public,
  ) async {
    threadCalls.add((roomId, root, event, public));
    final failure = threadFailure;
    await threadGate?.future;
    if (failure != null) throw failure;
  }
}

class _Controller extends ChatController {
  _Controller(super.backend);
  int flushes = 0;
  bool failFlush = false;
  @override
  Future<void> flushLocalState() {
    flushes++;
    if (failFlush) throw StateError('Save temporarily unavailable.');
    return super.flushLocalState();
  }
}

class _Fixture {
  _Fixture({this.operation = _Operation.room, WorkspaceSnapshot? initial}) {
    backend = _Backend(
      initial ??
          WorkspaceSnapshot(
            readProgress: switch (operation) {
              _Operation.room => const {
                _room: RoomReadProgress(
                  seen: _seen,
                  fullyRead: _seen,
                  pending: true,
                ),
              },
              _Operation.reminder => const {
                _room: RoomReadProgress(reminder: true, reminderPending: true),
              },
              _Operation.thread => const {},
            },
            threadReads: operation == _Operation.thread
                ? {key: const ThreadReadPosition(_room, _root, _seen)}
                : const {},
          ),
    );
    controller = _Controller(backend);
    controller.reads.roomUpdate(room());
    reads = ReadCoordinator(controller, desktop: desktop);
  }
  final _Operation operation;
  final desktop = TestDesktop();
  late final _Backend backend;
  late final _Controller controller;
  late final ReadCoordinator reads;
  String get key => conversationKey(_room, _root);
  int get attempts => backend.calls.length + backend.threadCalls.length;
  bool get pending => switch (operation) {
    _Operation.room => controller.reads.forRoom(_room)!.pending,
    _Operation.thread => controller.threadReads.value.containsKey(key),
    _Operation.reminder => controller.reads.forRoom(_room)!.reminderPending,
  };
  bool get savedPending => switch (operation) {
    _Operation.room =>
      (backend.saved ?? backend.initialWorkspace).readProgress[_room]!.pending,
    _Operation.thread =>
      (backend.saved ?? backend.initialWorkspace).threadReads.containsKey(key),
    _Operation.reminder =>
      (backend.saved ?? backend.initialWorkspace)
          .readProgress[_room]!
          .reminderPending,
  };
  set failure(ChatFailure? value) {
    switch (operation) {
      case _Operation.room:
        backend.roomFailure = value;
      case _Operation.thread:
        backend.threadFailure = value;
      case _Operation.reminder:
        backend.reminderFailure = value;
    }
  }

  void hold(Completer<void> gate) {
    switch (operation) {
      case _Operation.room:
        backend.roomGate = gate;
      case _Operation.thread:
        backend.threadGate = gate;
      case _Operation.reminder:
        backend.reminderGate = gate;
    }
  }

  Future<void> start(WidgetTester tester, {bool online = true}) async {
    if (online) controller.connection.value = ConnectionStatus.online;
    await reads.start();
    await tester.pump(const Duration(milliseconds: 200));
  }

  Future<void> dispose() async {
    await reads.dispose();
    await controller.dispose();
    await backend.roomStream.close();
    await desktop.eventStream.close();
  }
}

void main() {
  for (final operation in _Operation.values) {
    testWidgets(
      '${operation.name}: permanent failure stays pending until retry',
      (tester) async {
        final f = _Fixture(operation: operation)..failure = _rejected;
        addTearDown(() => tester.runAsync(f.dispose));
        await f.start(tester);
        expect(f.attempts, 1);
        expect(f.pending, isTrue);
        expect(f.savedPending, isTrue);
        expect(f.controller.readWarning.value, contains(_rejected.message));
        final blockedProgress = f.controller.reads.forRoom(_room);
        f.controller.reads.recordThreadViewed(_room, message(r'$unrelated'));
        if (operation != _Operation.thread) {
          expect(
            f.controller.reads.forRoom(_room),
            isNot(same(blockedProgress)),
          );
        }
        await tester.pump();
        final flushes = f.controller.flushes;
        for (var i = 0; i < 4; i++) {
          f.controller.connection.value = ConnectionStatus.reconnecting;
          f.controller.connection.value = ConnectionStatus.online;
          await tester.pump(const Duration(seconds: 30));
          expect(f.attempts, 1);
          expect(f.controller.flushes, flushes);
        }
        expect(f.pending, isTrue);
        f.failure = null;
        f.reads.retry();
        await tester.pump(const Duration(milliseconds: 200));
        expect(f.attempts, 2);
        expect(f.pending, isFalse);
        expect(f.controller.readWarning.value, isNull);
        await f.controller.flushLocalState();
        expect(f.savedPending, isFalse);
      },
    );

    testWidgets('${operation.name}: retryable failure backs off and recovers', (
      tester,
    ) async {
      final f = _Fixture(operation: operation)
        ..failure = const ChatFailure(
          'Offline',
          kind: ChatFailureKind.network,
          retryable: true,
        );
      addTearDown(() => tester.runAsync(f.dispose));
      await f.start(tester);
      expect(f.attempts, 1);
      await tester.pump(const Duration(milliseconds: 999));
      expect(f.attempts, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(f.attempts, 2);
      f.failure = null;
      await tester.pump(const Duration(milliseconds: 1999));
      expect(f.attempts, 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(f.attempts, 3);
      expect(f.pending, isFalse);
      await f.controller.flushLocalState();
    });

    testWidgets(
      '${operation.name}: older permanent failure leaves newer work eligible',
      (tester) async {
        final gate = Completer<void>();
        final f = _Fixture(operation: operation)
          ..failure = _rejected
          ..hold(gate);
        addTearDown(() => tester.runAsync(f.dispose));
        await f.start(tester);
        expect(f.attempts, 1);
        switch (operation) {
          case _Operation.room:
            window(f.controller.reads, room());
            viewed(f.controller.reads, r'$b');
          case _Operation.thread:
            expect(
              f.controller.recordThreadRead(_room, _root, r'$new'),
              isTrue,
            );
          case _Operation.reminder:
            f.controller.reads.clearReminderWhenViewed(_room);
        }
        f.failure = null;
        gate.complete();
        await tester.pump();
        expect(f.pending, isTrue);
        await tester.pump(const Duration(milliseconds: 200));
        expect(f.attempts, 2);
        expect(f.pending, isFalse);
        switch (operation) {
          case _Operation.room:
            expect(f.backend.calls.last.$2, r'$b');
          case _Operation.thread:
            expect(f.backend.threadCalls.last.$3, r'$new');
          case _Operation.reminder:
            expect(f.backend.calls.last.$4, isFalse);
        }
        await f.controller.flushLocalState();
      },
    );
  }

  testWidgets('restored progress waits for online and stops when offline', (
    tester,
  ) async {
    final f = _Fixture()
      ..failure = const ChatFailure('Offline', retryable: true);
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester, online: false);
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 0);
    expect(f.controller.flushes, 0);
    expect(f.pending, isTrue);
    f.controller.connection.value = ConnectionStatus.online;
    await tester.pump(const Duration(milliseconds: 200));
    expect(f.attempts, 1);
    f.controller.connection.value = ConnectionStatus.reconnecting;
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 1);
    f.failure = null;
    f.reads.retry();
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 1);
    f.controller.connection.value = ConnectionStatus.online;
    await tester.pump(const Duration(milliseconds: 200));
    expect(f.attempts, 2);
    expect(f.pending, isFalse);
  });

  testWidgets(
    'permanent rejection received offline still offers deliberate retry',
    (tester) async {
      final gate = Completer<void>();
      final f = _Fixture()
        ..failure = _rejected
        ..hold(gate);
      addTearDown(() => tester.runAsync(f.dispose));
      await f.start(tester);
      f.controller.connection.value = ConnectionStatus.reconnecting;
      gate.complete();
      await tester.pump();
      expect(f.controller.readWarning.value, contains(_rejected.message));
      expect(f.reads.canRetry, isTrue);
      f.controller.connection.value = ConnectionStatus.online;
      await tester.pump(const Duration(seconds: 30));
      expect(f.attempts, 1);
      expect(f.reads.canRetry, isTrue);
    },
  );

  for (final unrelatedWarning in [false, true]) {
    testWidgets(
      'resume publishes a paused rejection without replacing another warning: $unrelatedWarning',
      (tester) async {
        final gate = Completer<void>();
        final f = _Fixture()
          ..failure = _rejected
          ..hold(gate);
        addTearDown(() => tester.runAsync(f.dispose));
        await f.start(tester);
        expect(f.attempts, 1);
        f.reads.pause();
        gate.complete();
        await tester.pump();
        expect(f.pending, isTrue);
        expect(f.controller.readWarning.value, isNull);
        if (unrelatedWarning) {
          f.controller.readWarning.value = 'The conversation stream stopped.';
        }
        f.reads.resume();
        expect(
          f.controller.readWarning.value,
          unrelatedWarning
              ? 'The conversation stream stopped.'
              : contains(_rejected.message),
        );
        expect(f.reads.canRetry, !unrelatedWarning);
        final flushes = f.controller.flushes;
        await tester.pump(const Duration(seconds: 30));
        expect(f.attempts, 1);
        expect(f.controller.flushes, flushes);
        expect(f.pending, isTrue);
        if (!unrelatedWarning) {
          f.failure = null;
          f.reads.retry();
          await tester.pump(const Duration(milliseconds: 200));
          expect(f.attempts, 2);
          expect(f.pending, isFalse);
          await f.controller.flushLocalState();
        }
      },
    );
  }

  testWidgets('removed pending work clears only its own retry warning', (
    tester,
  ) async {
    final f = _Fixture()..failure = _rejected;
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester);
    expect(f.reads.canRetry, isTrue);
    f.controller.readWarning.value =
        'The previous conversation could not close.';
    expect(f.reads.canRetry, isFalse);
    f.controller.reads.forget(_room);
    expect(
      f.controller.readWarning.value,
      'The previous conversation could not close.',
    );
    expect(f.reads.canRetry, isFalse);
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 1);
  });

  testWidgets('one rejected room does not suppress another room or reminder', (
    tester,
  ) async {
    final f = _Fixture(
      initial: const WorkspaceSnapshot(
        readProgress: {
          _room: RoomReadProgress(seen: _seen, pending: true),
          '!other:test': RoomReadProgress(seen: r'$other', pending: true),
          '!reminder:test': RoomReadProgress(
            reminder: true,
            reminderPending: true,
          ),
        },
      ),
    );
    f.backend.roomFailures[_room] = _rejected;
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester);
    expect(f.attempts, 3);
    expect(f.pending, isTrue);
    expect(f.controller.reads.forRoom('!other:test')!.pending, isFalse);
    expect(
      f.controller.reads.forRoom('!reminder:test')!.reminderPending,
      isFalse,
    );
    expect(f.controller.readWarning.value, contains(_rejected.message));
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 3);
  });

  testWidgets(
    'expired session stops the whole account until deliberate retry',
    (tester) async {
      final f = _Fixture(
        initial: WorkspaceSnapshot(
          threadReads: {
            conversationKey(_room, _root): const ThreadReadPosition(
              _room,
              _root,
              _seen,
            ),
            conversationKey(_room, r'$another-root'): const ThreadReadPosition(
              _room,
              r'$another-root',
              r'$other',
            ),
          },
          readProgress: const {
            _room: RoomReadProgress(seen: _seen, pending: true),
            '!reminder:test': RoomReadProgress(
              reminder: true,
              reminderPending: true,
            ),
          },
        ),
      );
      f.backend.threadFailure = const ChatFailure(
        'Reopen this account to restore its sign-in.',
        kind: ChatFailureKind.sessionExpired,
      );
      addTearDown(() => tester.runAsync(f.dispose));
      await f.start(tester);
      expect(f.attempts, 1);
      expect(f.controller.threadReads.value, hasLength(2));
      expect(f.pending, isTrue);
      f.controller.recordThreadRead(_room, r'$another-root', r'$new');
      f.controller.connection.value = ConnectionStatus.reconnecting;
      f.controller.connection.value = ConnectionStatus.online;
      await tester.pump(const Duration(seconds: 30));
      expect(f.attempts, 1);
      expect(f.controller.readWarning.value, contains('Reopen this account'));
      f.backend.threadFailure = null;
      f.reads.retry();
      await tester.pump(const Duration(milliseconds: 200));
      expect(f.attempts, 5);
      expect(f.pending, isFalse);
      expect(f.controller.threadReads.value, isEmpty);
    },
  );

  testWidgets('successful reminder is not repeated after its receipt fails', (
    tester,
  ) async {
    final f = _Fixture(
      initial: const WorkspaceSnapshot(
        readProgress: {
          _room: RoomReadProgress(
            seen: _seen,
            pending: true,
            reminder: false,
            reminderPending: true,
          ),
        },
      ),
    )..failure = _rejected;
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester);
    expect(f.attempts, 2);
    expect(f.controller.reads.forRoom(_room)!.reminderPending, isFalse);
    expect(f.pending, isTrue);
    await f.controller.flushLocalState();
    expect(f.backend.saved!.readProgress[_room]!.reminderPending, isFalse);
    f.failure = null;
    f.reads.retry();
    await tester.pump(const Duration(milliseconds: 200));
    expect(f.attempts, 3);
    expect(f.backend.calls.where((call) => call.$2 == null), hasLength(1));
    expect(f.pending, isFalse);
  });

  testWidgets(
    'new reminder is not acknowledged by an older successful update',
    (tester) async {
      final gate = Completer<void>();
      final f = _Fixture(operation: _Operation.reminder)..hold(gate);
      addTearDown(() => tester.runAsync(f.dispose));
      await f.start(tester);
      f.controller.reads.clearReminderWhenViewed(_room);
      gate.complete();
      await tester.pump();
      expect(f.pending, isTrue);
      await tester.pump(const Duration(milliseconds: 200));
      expect(f.backend.calls.map((call) => call.$4), [true, false]);
      expect(f.pending, isFalse);
    },
  );

  testWidgets('targetless pending work does not flush or create a send timer', (
    tester,
  ) async {
    final f = _Fixture(
      initial: const WorkspaceSnapshot(
        readProgress: {
          _room: RoomReadProgress(pending: true, reminderPending: true),
        },
      ),
    );
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(f.attempts, 0);
    expect(f.controller.flushes, 0);
  });

  testWidgets('temporary persistence failure remains retryable', (
    tester,
  ) async {
    final f = _Fixture();
    f.controller.failFlush = true;
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester);
    expect(f.attempts, 0);
    expect(f.pending, isTrue);
    f.controller.failFlush = false;
    await tester.pump(const Duration(seconds: 1));
    expect(f.attempts, 1);
    expect(f.pending, isFalse);
  });

  testWidgets('manual retry cannot send while paused or after disposal', (
    tester,
  ) async {
    final f = _Fixture()..failure = _rejected;
    addTearDown(() => tester.runAsync(f.dispose));
    await f.start(tester);
    f.reads.pause();
    f.failure = null;
    f.reads.retry();
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 1);
    f.reads.resume();
    await tester.pump(const Duration(milliseconds: 200));
    expect(f.attempts, 2);
    await tester.runAsync(f.reads.dispose);
    f.reads.retry();
    await tester.pump(const Duration(seconds: 30));
    expect(f.attempts, 2);
  });
}
