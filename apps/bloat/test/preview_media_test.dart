import 'dart:typed_data';

import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('streamed preview files stay in their room or thread and retain captions and bytes', () async {
    final owner = ThreadedPreviewBackend();
    addTearDown(owner.shutdown);
    final general = (await owner.watchRooms().first).rooms.first.id;
    final root = (await owner.listThreads(general)).items.single.root.eventId;
    final side = await owner.createTimelineView();
    addTearDown(side.shutdown);
    final media = side as MediaTransferBackend;
    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    await owner.sendAttachment(general, 'notes.txt', 'text/plain', bytes);
    await media.sendAttachmentStream(
      general,
      'photo.png',
      'image/png',
      bytes.length,
      Stream.fromIterable([bytes.sublist(0, 2), bytes.sublist(2)]),
      threadRoot: root,
      caption: 'At the park',
    );

    final replies = await (side as ThreadBackend)
        .watchThread(general, 1, root)
        .firstWhere((batch) => batch.messages.last.status == SendStatus.sent);
    final photo = replies.messages.last;
    expect(photo.body, 'At the park');
    expect(photo.threadRootId, root);
    expect(photo.attachment!.image, isTrue);
    expect(photo.attachment!.size, bytes.length);
    final room = await owner.watchTimeline(general, 2).first;
    expect(room.messages.last.body, 'notes.txt');
    expect(room.messages.any((m) => m.id == photo.id), isFalse);
    expect(await owner.downloadAttachment(general, photo.eventId!), bytes);
    expect(
      await media
          .downloadAttachmentStream(
            general,
            photo.id,
            photo.attachment!.contentRevision,
          )
          .expand((chunk) => chunk)
          .toList(),
      bytes,
    );
    await expectLater(
      owner.downloadAttachment('!other', photo.id),
      throwsA(isA<ChatFailure>()),
    );
    await expectLater(
      media.downloadAttachmentStream(general, photo.id, 'stale').drain<void>(),
      throwsA(isA<ChatFailure>()),
    );
    final destination = (await owner.watchRooms().first).rooms[1].id;
    final threadView = side as ThreadedPreviewBackend;
    await threadView.forwardMessage(general, photo.id, destination);
    await threadView.setMessagePin(general, photo.eventId!, true);
    expect(await owner.pinnedMessages(general), contains(photo.eventId));
    expect(
      await owner.messagePreview(general, photo.eventId!),
      'You · At the park',
    );
    await threadView.redactMessage(general, photo.id);
    final copy =
        (await owner
                .watchTimeline(destination, 4)
                .firstWhere(
                  (batch) => batch.messages.last.status == SendStatus.sent,
                ))
            .messages
            .last;
    expect(copy.threadRootId, isNull);
    expect(copy.body, photo.body);
    expect(copy.attachment!.name, photo.attachment!.name);
    expect(await owner.downloadAttachment(destination, copy.id), bytes);
    await expectLater(
      owner.downloadAttachment(general, photo.id),
      throwsA(isA<ChatFailure>()),
    );
    await expectLater(
      media.sendAttachmentStream(
        general,
        'partial.txt',
        'text/plain',
        5,
        Stream.value(bytes),
      ),
      throwsA(isA<ChatFailure>()),
    );
    expect(
      (await owner.watchTimeline(general, 3).first).messages.last.body,
      'notes.txt',
    );
  });
}
