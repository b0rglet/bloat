import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/thread_overview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_overview_test.dart' show entry;
import 'thread_panes_test.dart' show settleController;

void main() {
  late PaneBackend backend;
  late ChatController chat;
  late ThreadOverviewController model;
  late Completer<ThreadOverviewPage> pending;
  var disposed = false;

  Future<void> prepare(WidgetTester tester) async {
    backend = PaneBackend();
    chat = ChatController(backend)..start();
    await chat.selectRoom(firstRoom);
    await tester.pump();
    pending = Completer<ThreadOverviewPage>();
    backend.overviewLoader = (_, _) => pending.future;
    model = ThreadOverviewController(chat);
    disposed = false;
    addTearDown(() async {
      if (!disposed) model.dispose();
      if (!pending.isCompleted) pending.complete(const ThreadOverviewPage([]));
      await settleController(tester, chat.dispose());
    });
    model.setVisible(true);
    expect(model.loading, isTrue);
    expect(backend.overviewCalls, [(firstRoom.id, null)]);
  }

  var replies = 0;
  void activity() {
    chat.timeline.value = TimelineState(
      room: chat.selection.value,
      messages: [
        ChatMessage(
          id: 'root',
          eventId: r'$root',
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'Root',
          timestamp: DateTime(2026),
          threadReplyCount: ++replies,
        ),
      ],
    );
  }

  void useFreshResult() {
    backend.overviewLoader = (_, _) async =>
        ThreadOverviewPage([entry(r'$fresh')]);
  }

  testWidgets('activity during a slow load coalesces into one fresh fetch', (
    tester,
  ) async {
    await prepare(tester);
    activity();
    await tester.pump(const Duration(milliseconds: 500));
    activity();
    await tester.pump(const Duration(milliseconds: 500));
    activity();
    await tester.pump(const Duration(seconds: 1));
    // This last signal has a timer still pending when the first fetch ends.
    // The immediate catch-up also covers it, so it must not cause a third fetch.
    activity();
    await tester.pump(const Duration(milliseconds: 100));
    expect(backend.overviewCalls, hasLength(1));
    useFreshResult();
    pending.complete(ThreadOverviewPage([entry(r'$stale')]));
    await tester.pump();
    expect(backend.overviewCalls, hasLength(2));
    expect(model.items.single.root.eventId, r'$fresh');
    await tester.pump(const Duration(seconds: 5));
    expect(backend.overviewCalls, hasLength(2));
    expect(model.loading, isFalse);
  });

  testWidgets(
    'only thread activity in the selected room refetches its overview',
    (tester) async {
      await prepare(tester);
      useFreshResult();
      pending.complete(const ThreadOverviewPage([]));
      await tester.pump();
      chat.rooms.value = [
        firstRoom,
        ChatRoom(id: secondRoom.id, name: secondRoom.name, latestActivityMs: 2),
      ];
      await tester.pump(const Duration(seconds: 2));
      expect(backend.overviewCalls, hasLength(1));
      chat.rooms.value = [
        ChatRoom(id: firstRoom.id, name: firstRoom.name, latestActivityMs: 3),
        chat.rooms.value.last,
      ];
      await tester.pump(const Duration(seconds: 2));
      expect(backend.overviewCalls, hasLength(1));
      activity();
      await tester.pump(const Duration(seconds: 2));
      expect(backend.overviewCalls, hasLength(2));
    },
  );

  testWidgets('receipts in another room are ignored and local reads coalesce', (
    tester,
  ) async {
    await prepare(tester);
    useFreshResult();
    pending.complete(const ThreadOverviewPage([]));
    await tester.pump();
    chat.threadReads.value = {
      'other': ThreadReadPosition(secondRoom.id, 'root', 'a'),
    };
    await tester.pump(const Duration(seconds: 2));
    expect(backend.overviewCalls, hasLength(1));
    for (final id in ['a', 'b', 'c']) {
      chat.threadReads.value = {
        'ours': ThreadReadPosition(firstRoom.id, 'root', id),
      };
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(backend.overviewCalls, hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(backend.overviewCalls, hasLength(2));
  });

  testWidgets('a failed load without new activity does not retry itself', (
    tester,
  ) async {
    await prepare(tester);
    useFreshResult();
    pending.completeError(const ChatFailure('Fixture offline'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(backend.overviewCalls, hasLength(1));
    expect(model.loading, isFalse);
    expect(model.error, 'Fixture offline');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed catch-up fetch stops until another activity signal', (
    tester,
  ) async {
    await prepare(tester);
    activity();
    await tester.pump(const Duration(seconds: 1));
    final catchUp = Completer<ThreadOverviewPage>();
    backend.overviewLoader = (_, _) => catchUp.future;
    pending.complete(ThreadOverviewPage([entry(r'$stale')]));
    await tester.pump();
    expect(backend.overviewCalls, hasLength(2));
    useFreshResult();
    catchUp.completeError(const ChatFailure('Catch-up offline'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(backend.overviewCalls, hasLength(2));
    expect(model.items.single.root.eventId, r'$stale');
    expect(model.error, 'Catch-up offline');
    activity();
    await tester.pump(const Duration(seconds: 1));
    expect(backend.overviewCalls, hasLength(3));
    expect(model.items.single.root.eventId, r'$fresh');
    expect(model.error, isNull);
    expect(tester.takeException(), isNull);
  });

  for (final hidden in [true, false]) {
    testWidgets(
      'queued activity waits while ${hidden ? 'hidden' : 'offline'} and refreshes on return',
      (tester) async {
        await prepare(tester);
        activity();
        await tester.pump(const Duration(seconds: 1));
        if (hidden) {
          model.setVisible(false);
        } else {
          chat.connection.value = ConnectionStatus.reconnecting;
        }
        useFreshResult();
        pending.complete(ThreadOverviewPage([entry(r'$stale')]));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        expect(backend.overviewCalls, hasLength(1));
        expect(model.items.single.root.eventId, r'$stale');
        if (hidden) {
          model.setVisible(true);
        } else {
          chat.connection.value = ConnectionStatus.online;
        }
        await tester.pump();
        expect(backend.overviewCalls, hasLength(2));
        expect(model.items.single.root.eventId, r'$fresh');
      },
    );
  }

  testWidgets('old-room completion cannot consume or replay new-room work', (
    tester,
  ) async {
    await prepare(tester);
    activity();
    await tester.pump(const Duration(seconds: 1));
    model.setVisible(false);
    await chat.selectRoom(secondRoom);
    await tester.pump();
    final newRoom = Completer<ThreadOverviewPage>();
    backend.overviewLoader = (_, _) => newRoom.future;
    model.setVisible(true);
    expect(backend.overviewCalls, [
      (firstRoom.id, null),
      (secondRoom.id, null),
    ]);
    pending.complete(ThreadOverviewPage([entry(r'$stale')]));
    await tester.pump();
    expect(model.loading, isTrue);
    expect(model.items, isEmpty);
    newRoom.complete(ThreadOverviewPage([entry(r'$new-room')]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(backend.overviewCalls, hasLength(2));
    expect(model.items.single.root.eventId, r'$new-room');
  });

  testWidgets('an old-room timer cannot queue a new-room refresh', (
    tester,
  ) async {
    await prepare(tester);
    activity();
    await tester.pump(const Duration(milliseconds: 500));
    final newRoom = Completer<ThreadOverviewPage>();
    backend.overviewLoader = (_, _) => newRoom.future;
    // Isolate selection from subsequent new-room timeline activity so any
    // timer still firing here belongs to the room that was left.
    chat.selection.value = secondRoom;
    await tester.pump(const Duration(milliseconds: 500));
    pending.complete(ThreadOverviewPage([entry(r'$stale')]));
    newRoom.complete(ThreadOverviewPage([entry(r'$new-room')]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(backend.overviewCalls, [
      (firstRoom.id, null),
      (secondRoom.id, null),
    ]);
    expect(model.items.single.root.eventId, r'$new-room');
  });

  testWidgets('disposing a slow overview cancels its queued activity refresh', (
    tester,
  ) async {
    await prepare(tester);
    activity();
    await tester.pump(const Duration(seconds: 1));
    model.dispose();
    disposed = true;
    useFreshResult();
    pending.complete(ThreadOverviewPage([entry(r'$stale')]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(backend.overviewCalls, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}
