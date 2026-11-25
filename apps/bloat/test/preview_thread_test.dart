import 'dart:async';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the sample thread shares replies across views and keeps them out of General', () async {
    final preview = ThreadedPreviewBackend();
    addTearDown(preview.shutdown);
    final rooms = (await preview.watchRooms().first).rooms;
    final general = rooms.singleWhere((room) => room.name == 'General').id;
    final sample = (await preview.listThreads(general)).items.single;
    final root = sample.root.eventId;
    expect(sample.replyCount, 3);
    expect((await preview.listThreads(rooms.last.id)).items, isEmpty);

    final room = StreamIterator(preview.watchTimeline(general, 1));
    addTearDown(room.cancel);
    await room.moveNext();
    ChatMessage roomRoot() =>
        room.current.messages.singleWhere((m) => m.eventId == root);
    expect(roomRoot().threadReplyCount, 3);

    final side = await preview.createTimelineView();
    final threads = side as ThreadBackend;
    final replies = StreamIterator(threads.watchThread(general, 1, root));
    addTearDown(replies.cancel);
    await replies.moveNext();
    expect(replies.current.messages.first.eventId, root);
    expect(
      replies.current.messages.skip(1).map((m) => m.threadRootId),
      everyElement(root),
    );
    await threads.sendThreadText(general, root, 'See you on Saturday');
    await replies.moveNext();
    expect(replies.current.messages.last.status, SendStatus.pending);
    await room.moveNext();
    expect(roomRoot().threadReplyCount, 4);
    expect(
      room.current.messages.any((m) => m.body == 'See you on Saturday'),
      isFalse,
    );
    await replies.cancel();
    await side.closeTimeline(1);
    await side.shutdown();

    // Acknowledgement still reaches the room after closing the thread pane.
    await room.moveNext();
    final reopened = await preview.createTimelineView();
    addTearDown(reopened.shutdown);
    final batch = await (reopened as ThreadBackend)
        .watchThread(general, 1, root)
        .first;
    expect(batch.messages.last.body, 'See you on Saturday');
    expect(batch.messages.last.status, SendStatus.sent);
    expect(
      (await preview.listThreads(general)).items.single.latest?.eventId,
      batch.messages.last.eventId,
    );
  });
}
