import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:bloat_matrix/src/ffi/wire.dart';
import 'package:bloat_matrix/bloat_matrix.dart';

void main() {
  test('ABI 17 rejects mismatched libraries, VM APIs and reply frames', () {
    expect(nativeAbiVersion, 17);
    validateNativeAbi(libraryVersion: 17, dartApiMajor: 2);
    for (final version in [0, 16, 18]) {
      expect(
        () => validateNativeAbi(libraryVersion: version, dartApiMajor: 2),
        throwsStateError,
      );
    }
    for (final version in [1, 3]) {
      expect(
        () => validateNativeAbi(libraryVersion: 17, dartApiMajor: version),
        throwsStateError,
      );
    }
    for (final frame in [
      null,
      Uint8List(0),
      Uint8List.fromList([16]),
      Uint8List.fromList([18]),
    ]) {
      expect(() => readNativeFrame(frame), throwsFormatException);
    }
    final frame = readNativeFrame(Uint8List.fromList([17, 7, 0, 0, 0]));
    expect(frame.u32(), 7);
    frame.finish();
  });
  test('ABI 17 notification threading follows trust without changing routing identity', () {
    for (final root in [null, r'$thread-root']) {
      final writer = WireWriter()
        ..string('!room:test')
        ..string(r'$reply')
        ..string('Room')
        ..string('@peer:test')
        ..string('Peer')
        ..optionalString('Body');
      writer.bytes.add(Uint8List(8));
      writer
        ..boolean(true)
        ..boolean(true)
        ..u32(MessageAuthenticity.verified.index)
        ..optionalString(root);
      final reader = WireReader(writer.finish());
      final notification = readIncomingNotification(reader);
      reader.finish();
      expect(notification.roomId, '!room:test');
      expect(notification.eventId, r'$reply');
      expect(notification.authenticity, MessageAuthenticity.verified);
      expect(notification.threadRootId, root);
    }
  });
  test('ABI 17 media pages preserve skipped count, encryption, thread targets and cursors', () {
    final writer = WireWriter()
      ..u32(1)
      ..string(r'$file')
      ..string('@peer:test')
      ..string('Peer 🦀')
      ..u32(123)
      ..u32(0)
      ..string('image.png')
      ..string('image/png')
      ..u32(2048)
      ..u32(0)
      ..boolean(true)
      ..boolean(true)
      ..u32(0)
      ..u32(0)
      ..u32(0)
      ..u32(0)
      ..string('opaque-media-revision')
      ..optionalString(r'$thread')
      ..u32(MessageAuthenticity.verified.index)
      ..optionalString('older')
      ..u32(100)
      ..u32(3)
      ..u32(7);
    final bytes = writer.finish();
    final reader = WireReader(bytes);
    final page = readRoomMediaPage(reader);
    reader.finish();
    expect(page.items.single.threadRoot, r'$thread');
    expect(page.items.single.attachment.encrypted, isTrue);
    expect(page.items.single.attachment.size, 2048);
    expect(
      page.items.single.attachment.contentRevision,
      'opaque-media-revision',
    );
    expect(page.items.single.senderName, 'Peer 🦀');
    expect(page.nextBatch, 'older');
    expect(page.scanned, 100);
    expect(page.missingKeys, 3);
    expect(page.skippedItems, 7);
    // Reject a partial count and the previous ABI's entire missing field.
    for (var removed = 1; removed <= 4; removed++) {
      expect(
        () => readRoomMediaPage(
          WireReader(Uint8List.sublistView(bytes, 0, bytes.length - removed)),
        ),
        throwsRangeError,
      );
    }
  });
  test('thread pages preserve optional SDK unread and mention counts', () {
    final writer = WireWriter()..u32(2);
    void preview(String id) {
      writer
        ..string(id)
        ..string('@peer:test')
        ..string('Peer')
        ..string('Encrypted 🦀')
        ..u32(123)
        ..u32(0)
        ..u32(MessageKind.text.index)
        ..u32(MessageAuthenticity.verified.index);
    }

    preview(r'$first');
    writer
      ..u32(0)
      ..u32(2)
      ..u32(1)
      ..u32(7)
      ..u32(0)
      ..u32(1)
      ..u32(0);
    preview(r'$second');
    writer
      ..u32(0)
      ..u32(1)
      ..u32(0)
      ..optionalString('older');
    final bytes = writer.finish();
    final reader = WireReader(bytes);
    final page = readThreadPage(reader);
    reader.finish();
    expect(page.items.first.readCounts!.unread, 7);
    expect(page.items.first.readCounts!.mentions, 1);
    expect(page.items.last.readCounts, isNull);
    expect(page.nextBatch, 'older');
    expect(
      () => readThreadPage(
        WireReader(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
      ),
      throwsFormatException,
    );
  });

  test(
    'media payload is bounded and supports more than the snapshot list limit',
    () {
      final bytes = Uint8List(200000)..[199999] = 42;
      final writer = WireWriter()..payload(bytes);
      final reader = WireReader(writer.finish());
      expect(reader.payload(), bytes);
      reader.finish();
      final tooLarge = WireWriter()..u32(16 * 1024 * 1024 + 1);
      expect(
        () => WireReader(tooLarge.finish()).payload(),
        throwsFormatException,
      );
      final truncated = WireWriter()..u32(10);
      expect(
        () => WireReader(truncated.finish()).payload(),
        throwsFormatException,
      );
    },
  );
  test(
    'codec rejects truncated headers, invalid optionals and oversized counts',
    () {
      expect(() => WireReader(Uint8List(2)).u32(), throwsRangeError);
      final writer = WireWriter()..u32(2);
      expect(
        () => WireReader(writer.finish()).optional(() => 'unused'),
        throwsFormatException,
      );
      final tooMany = WireWriter()..u32(100001);
      expect(
        () => WireReader(tooMany.finish()).list(() => 'unused'),
        throwsFormatException,
      );
    },
  );
  test('codec rejects trailing bytes and preserves UTF-8', () {
    final writer = WireWriter()
      ..string('Alice 🦀')
      ..boolean(true);
    final reader = WireReader(writer.finish());
    expect(reader.string(), 'Alice 🦀');
    expect(reader.boolean(), isTrue);
    reader.finish();
    expect(() => WireReader(Uint8List(1)).finish(), throwsFormatException);
  });

  test('ABI 17 message actions, trust and thread metadata preserve independent states', () {
    final w = WireWriter()
      ..string('stable-row')
      ..optionalString('event')
      ..optionalString(null)
      ..string('@alice:test')
      ..string('Alice')
      ..string('Updated text');
    w.bytes.add(Uint8List(8)); // timestamp i64
    w
      ..boolean(true)
      ..u32(MessageStatus.sent.index)
      ..u32(MessageKind.text.index)
      ..u32(1)
      ..string('@bob:test')
      ..boolean(false)
      ..boolean(true)
      ..boolean(true)
      ..u32(1)
      ..string('quoted-event')
      ..string('@bob:test')
      ..string('Bob')
      ..string('Quoted 🦀')
      ..boolean(false)
      ..u32(MessageAuthenticity.unsignedDevice.index)
      ..u32(1)
      ..string('👍')
      ..u32(2)
      ..u32(2)
      ..string('@alice:test')
      ..string('@bob:test')
      ..boolean(true)
      ..boolean(false)
      ..boolean(true)
      ..boolean(true)
      ..boolean(true)
      ..boolean(false)
      ..boolean(true)
      ..u32(1)
      ..string('edit-transaction')
      ..string('edit')
      ..boolean(true)
      ..boolean(true)
      ..u32(1)
      ..u32(MessageStatus.failed.index)
      ..u32(0)
      ..u32(0)
      ..optionalString(r'$thread-root')
      ..u32(7)
      ..u32(MessageAuthenticity.verified.index);
    final r = WireReader(w.finish());
    final message = readTimelineMessage(r);
    r.finish();
    expect(message.id, 'stable-row');
    expect(message.threadRootId, r'$thread-root');
    expect(message.threadReplyCount, 7);
    expect(message.edited, isTrue);
    expect(message.reply?.body, 'Quoted 🦀');
    expect(message.reply?.eventId, 'quoted-event');
    expect(message.reply?.authenticity, MessageAuthenticity.unsignedDevice);
    expect(message.authenticity, MessageAuthenticity.verified);
    expect(message.readBy, ['@bob:test']);
    expect(message.reactions.single.selected, isTrue);
    expect(message.reactions.single.failed, isTrue);
    expect(message.reactions.single.count, 2);
    expect(message.canRedact, isFalse);
    expect(message.canEdit, isTrue);
    expect(message.pendingChanges.single.transactionId, 'edit-transaction');
    expect(message.pendingChanges.single.canRetry, isTrue);
    expect(message.status, MessageStatus.sent);
    expect(message.editStatus, MessageStatus.failed);
    expect(message.redactionStatus, isNull);
  });
}
