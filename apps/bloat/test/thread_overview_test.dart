import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/thread_overview.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';

ThreadOverviewEntry entry(
  String id, {
  String body = 'An original message',
  int count = 3,
}) => ThreadOverviewEntry(
  root: ThreadMessagePreview(
    eventId: id,
    senderName: 'Peer',
    body: body,
    timestamp: DateTime(2026),
  ),
  replyCount: count,
  latest: ThreadMessagePreview(
    eventId: '$id-reply',
    senderName: 'Other',
    body: 'A recent reply',
    timestamp: DateTime(2026, 10, 31),
  ),
);

void main() {
  test(
    'creation and activity order use different dates across pages and persist',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      ThreadOverviewEntry dated(String id, int created, int active) {
        ThreadMessagePreview preview(String event, int day) =>
            ThreadMessagePreview(
              eventId: event,
              senderName: 'Peer',
              body: id,
              timestamp: DateTime.utc(2026, 1, day),
            );
        return ThreadOverviewEntry(
          root: preview(id, created),
          latest: preview('$id-reply', active),
          replyCount: 1,
          unreadCount: id == 'old' ? 4 : 0,
        );
      }

      backend.overviewLoader = (_, token) async => token == null
          ? ThreadOverviewPage([
              dated('old', 1, 20),
              dated('middle', 7, 15),
            ], nextBatch: 'more')
          : ThreadOverviewPage([dated('new', 10, 11)]);
      final overview = ThreadOverviewController(main);
      await overview.refresh();
      expect(overview.items.map((e) => e.root.eventId), ['old', 'middle']);
      await overview.setSort(ThreadSort.creationDate);
      expect(overview.items.map((e) => e.root.eventId), [
        'new',
        'middle',
        'old',
      ]);
      expect(overview.hasMore, isFalse);
      await main.flushLocalState();
      expect(
        WorkspaceSnapshot.fromJson(backend.saved!.toJson()).threadSort,
        ThreadSort.creationDate,
      );
      await overview.setSort(ThreadSort.recentActivity);
      expect(overview.items.map((e) => e.root.eventId), [
        'old',
        'middle',
        'new',
      ]);
      overview.dispose();
      await main.dispose();
    },
  );
  test(
    'returning to a room restores previously loaded directory pages',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      backend.overviewLoader = (_, cursor) async => cursor == null
          ? ThreadOverviewPage([entry('one')], nextBatch: 'next')
          : ThreadOverviewPage([entry('two')]);
      final firstVisit = ThreadOverviewController(main);
      await firstVisit.refresh();
      await firstVisit.loadMore();
      firstVisit.dispose();
      await main.selectRoom(secondRoom);
      await main.selectRoom(firstRoom);
      final nextVisit = ThreadOverviewController(main);
      await nextVisit.refresh();
      expect(nextVisit.items.map((item) => item.root.eventId), ['one', 'two']);
      nextVisit.dispose();
      await main.dispose();
    },
  );

  test(
    'thread read acknowledgements refresh an already loading overview promptly',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      ThreadOverviewPage page(int unread) => ThreadOverviewPage([
        ThreadOverviewEntry(
          root: entry(r'$root').root,
          latest: entry(r'$root').latest,
          replyCount: 2,
          unreadCount: unread,
        ),
      ]);
      backend.overviewPage = page(2);
      final model = ThreadOverviewController(main);
      await model.refresh();
      model.setVisible(true);
      final pending = Completer<ThreadOverviewPage>();
      backend.overviewLoader = (_, _) => pending.future;
      final stale = model.refresh();
      main.threadReads.value = {
        conversationKey(firstRoom.id, r'$root'): ThreadReadPosition(
          firstRoom.id,
          r'$root',
          r'$last',
        ),
      };
      backend.overviewLoader = (_, _) async => page(0);
      pending.complete(page(2));
      await stale;
      for (
        var i = 0;
        i < 10 && (model.loading || model.items.single.unreadCount != 0);
        i++
      ) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(model.items.single.unreadCount, 0);
      expect(backend.overviewCalls.length, 3);
      model.dispose();
      await main.dispose();
    },
  );

  test(
    'room timeline hides replies and local echoes but retains thread roots',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      ChatMessage message(String id, {String? root, bool pending = false}) =>
          ChatMessage(
            id: id,
            eventId: pending ? null : id,
            threadRootId: root,
            senderId: '@peer:test',
            senderName: 'Peer',
            body: id,
            timestamp: DateTime(2026),
          );
      backend.timelines[main.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: main.timelineGeneration,
          sequence: 0,
          messages: [
            message(r'$root'),
            message(r'$reply', root: r'$root'),
            message('pending', root: r'$root', pending: true),
            message(r'$selfRoot', root: r'$selfRoot'),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(main.timeline.value.messages.map((m) => m.id), [
        r'$root',
        r'$selfRoot',
      ]);
      await main.dispose();
    },
  );
  test('directory loads server threads beyond the room window and paginates without duplicates', () async {
    final backend = PaneBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    backend.overviewLoader = (room, from) async => from == null
        ? ThreadOverviewPage([entry(r'$older')], nextBatch: 'older-page')
        : ThreadOverviewPage([entry(r'$older'), entry(r'$oldest')]);
    final model = ThreadOverviewController(main);
    await model.refresh();
    expect(main.timeline.value.messages, isEmpty);
    expect(model.items.map((v) => v.root.eventId), [r'$older']);
    expect(model.hasMore, isTrue);
    await model.loadMore();
    expect(model.items.length, 2);
    expect(model.hasMore, isFalse);
    expect(backend.overviewCalls, [
      (firstRoom.id, null),
      (firstRoom.id, 'older-page'),
    ]);
    expect(main.reads.progress, isEmpty);
    model.dispose();
    await main.dispose();
  });
  test('a complete server directory removes empty threads despite stale room and pane summaries', () async {
    final backend = PaneBackend()
      ..overviewPage = ThreadOverviewPage([
        entry(r'$actual', count: 1),
        entry(r'$empty', count: 0),
      ]);
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    ChatMessage root(String id) => ChatMessage(
      id: id,
      eventId: id,
      senderId: '@peer:test',
      senderName: 'Peer',
      body: id,
      timestamp: DateTime(2026),
      threadReplyCount: id == r'$actual' ? 8 : 1,
    );
    backend.timelines[main.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: main.timelineGeneration,
        sequence: 0,
        messages: [root(r'$actual'), root(r'$empty')],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await main.openThread(firstRoom, r'$empty');
    final pane = main.threadPanel.value!;
    backend.views.single.timelines[pane.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: pane.timelineGeneration,
        sequence: 0,
        messages: [
          root(r'$empty'),
          ChatMessage(
            id: 'deleted',
            eventId: r'$deleted',
            threadRootId: r'$empty',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Message removed',
            timestamp: DateTime(2026),
            kind: MessageKind.redacted,
          ),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final model = ThreadOverviewController(main);
    await model.refresh();
    expect(model.items.map((t) => t.root.eventId), [r'$actual']);
    expect(model.items.single.replyCount, 1);
    // Some servers omit the now empty root entirely on subsequent pages.
    backend.overviewPage = ThreadOverviewPage([entry(r'$actual', count: 1)]);
    await model.refresh();
    expect(model.items.map((t) => t.root.eventId), [r'$actual']);
    model.dispose();
    await main.dispose();
  });
  test('unloaded older roots remain available until the directory covers their page', () async {
    final backend = PaneBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    ChatMessage root(String id) => ChatMessage(
      id: id,
      eventId: id,
      senderId: '@peer:test',
      senderName: 'Peer',
      body: id,
      timestamp: DateTime(2026),
      threadReplyCount: 1,
    );
    backend.timelines[main.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: main.timelineGeneration,
        sequence: 0,
        messages: [root(r'$older'), root(r'$empty')],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    backend.overviewLoader = (_, token) async => token == null
        ? ThreadOverviewPage([
            entry(r'$newest'),
            entry(r'$empty', count: 0),
          ], nextBatch: 'older')
        : ThreadOverviewPage([entry(r'$older')]);
    final model = ThreadOverviewController(main);
    await model.refresh();
    expect(model.items.map((t) => t.root.eventId).toSet(), {
      r'$newest',
      r'$older',
    });
    await model.loadMore();
    expect(model.items.map((t) => t.root.eventId).toSet(), {
      r'$newest',
      r'$older',
    });
    // A later complete directory can remove that root even if the old room
    // timeline still contains a positive summary for it.
    backend.overviewLoader = (_, _) async =>
        ThreadOverviewPage([entry(r'$newest')]);
    await model.refresh();
    expect(model.items.map((t) => t.root.eventId), [r'$newest']);
    model.dispose();
    await main.dispose();
  });
  test('late room replies cannot replace a new directory and failed refresh retains prior entries', () async {
    final backend = PaneBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    final pending = Completer<ThreadOverviewPage>();
    backend.overviewLoader = (room, _) async => room == firstRoom.id
        ? pending.future
        : ThreadOverviewPage([entry(r'$new-room')]);
    final model = ThreadOverviewController(main);
    final old = model.refresh();
    await main.selectRoom(secondRoom);
    await model.refresh();
    pending.complete(ThreadOverviewPage([entry(r'$stale')]));
    await old;
    expect(model.items.single.root.eventId, r'$new-room');
    backend.overviewLoader = (_, _) async => throw const ChatFailure('Offline');
    await model.refresh();
    expect(model.items.single.root.eventId, r'$new-room');
    expect(model.error, 'Offline');
    model.dispose();
    await main.dispose();
  });
}
