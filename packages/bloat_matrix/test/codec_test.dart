import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:bloat_matrix/src/ffi/wire.dart';
import 'package:bloat_matrix/bloat_matrix.dart';

void main() {
  test(
    'thread names preserve clear requests, queue failures and permissions',
    () {
      final writer = WireWriter()
        ..optionalString('Planning 🧵')
        ..boolean(true)
        ..optionalString('')
        ..boolean(true)
        ..optionalString('Could not load');
      final reader = WireReader(writer.finish());
      final name = readThreadNameState(reader);
      reader.finish();
      expect(name.name, 'Planning 🧵');
      expect(name.canRename, isTrue);
      expect(name.pendingName, '');
      expect(name.sendFailed, isTrue);
      expect(name.error, 'Could not load');
    },
  );
  test(
    'paged device and reaction replies preserve continuation and totals',
    () {
      final deviceReader = WireReader(
        (WireWriter()
              ..u32(0)
              ..u32(605)
              ..optionalString('DEVICE-0199'))
            .finish(),
      );
      final devices = readAccountDevicePage(deviceReader);
      deviceReader.finish();
      expect(devices.total, 605);
      expect(devices.nextCursor, 'DEVICE-0199');
      final reactionReader = WireReader(
        (WireWriter()
              ..u32(1)
              ..string('🎉')
              ..string('@last:test')
              ..u32(2020)
              ..optionalString('["🎉","@last:test"]'))
            .finish(),
      );
      final reactions = readReactionDetailsPage(reactionReader);
      reactionReader.finish();
      expect(reactions.participants.single.key, '🎉');
      expect(reactions.participants.single.senderId, '@last:test');
      expect(reactions.total, 2020);
      expect(reactions.nextCursor, '["🎉","@last:test"]');
    },
  );
  test('security setup eligibility is separate from published identity', () {
    final writer = WireWriter()
      ..string('DEVICE')
      ..boolean(false)
      ..string('disabled')
      ..string('Unknown')
      ..boolean(true)
      ..boolean(true);
    final reader = WireReader(writer.finish());
    final security = readAccountSecurity(reader);
    reader.finish();
    expect(security.verified, isFalse);
    expect(security.hasIdentity, isTrue);
    expect(security.canInitialize, isTrue);
  });
  test('verification offers retain opaque ownership and exact peer device', () {
    final writer = WireWriter()
      ..u32(2)
      ..string('verification-100')
      ..string('@alice:example.org')
      ..string('ALICE_DEVICE')
      ..string('verification-101')
      ..string('@bob:example.org')
      ..string('BOB_DEVICE');
    final bytes = writer.finish();
    final reader = WireReader(bytes);
    final offers = reader.list(() => readVerificationOffer(reader));
    reader.finish();
    expect(offers.map((offer) => offer.id), [
      'verification-100',
      'verification-101',
    ]);
    expect(offers.map((offer) => offer.userId), [
      '@alice:example.org',
      '@bob:example.org',
    ]);
    expect(offers.map((offer) => offer.deviceId), [
      'ALICE_DEVICE',
      'BOB_DEVICE',
    ]);
    final truncated = WireReader(
      Uint8List.sublistView(bytes, 0, bytes.length - 1),
    );
    expect(
      () => truncated.list(() => readVerificationOffer(truncated)),
      throwsFormatException,
    );
  });
  test(
    'poll wire preserves Unicode, selection, visibility and permissions',
    () {
      final w = WireWriter()
        ..string('Lunch? 🥗')
        ..u32(2)
        ..string('one')
        ..string('Pizza')
        ..u32(3)
        ..boolean(true)
        ..string('two')
        ..string('Soup')
        ..u32(1)
        ..boolean(false)
        ..u32(2)
        ..u32(3)
        ..boolean(false)
        ..boolean(true)
        ..boolean(true)
        ..boolean(false)
        ..boolean(true);
      final bytes = w.finish();
      final reader = WireReader(bytes);
      final poll = readPoll(reader);
      reader.finish();
      expect(poll.question, 'Lunch? 🥗');
      expect(poll.answers.first.selected, isTrue);
      expect(poll.answers.last.votes, 1);
      expect(poll.maxSelections, 2);
      expect(poll.totalVoters, 3);
      expect(poll.canVote, isTrue);
      expect(poll.canEnd, isFalse);
      expect(poll.edited, isTrue);
      expect(
        () => readPoll(
          WireReader(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
        ),
        throwsRangeError,
      );
    },
  );
  test('sticker catalogs preserve packs, order, URIs and notices', () {
    final writer = WireWriter()
      ..u32(1)
      ..string('["user","im.ponies.user_emotes"]')
      ..string('Cats 🐈')
      ..u32(2)
      ..string('wave')
      ..string('Waving cat')
      ..string('mxc://example.org/wave')
      ..string('sleep')
      ..string('sleep')
      ..string('mxc://example.org/sleep')
      ..u32(1)
      ..string('Element\'s sticker widget could not be read.');
    final reader = WireReader(writer.finish());
    final catalog = readStickerCatalog(reader);
    reader.finish();
    expect(catalog.notices, ['Element\'s sticker widget could not be read.']);
    final pack = catalog.packs.single;
    expect(pack.id, '["user","im.ponies.user_emotes"]');
    expect(pack.name, 'Cats 🐈');
    expect(pack.stickers.map((s) => s.shortcode), ['wave', 'sleep']);
    expect(pack.stickers.first.body, 'Waving cat');
    expect(pack.stickers.last.url, 'mxc://example.org/sleep');
    expect(MessageKind.values.last, MessageKind.sticker);
    expect(MessageKind.sticker.index, 5);
  });
  test('Native ABI rejects mismatched libraries, VM APIs and reply frames', () {
    expect(nativeAbiVersion, 47);
    validateNativeAbi(libraryVersion: nativeAbiVersion, dartApiMajor: 2);
    for (final version in [0, nativeAbiVersion - 1, nativeAbiVersion + 1]) {
      expect(
        () => validateNativeAbi(libraryVersion: version, dartApiMajor: 2),
        throwsStateError,
      );
    }
    for (final version in [1, 3]) {
      expect(
        () => validateNativeAbi(
          libraryVersion: nativeAbiVersion,
          dartApiMajor: version,
        ),
        throwsStateError,
      );
    }
    for (final frame in [
      null,
      Uint8List(0),
      Uint8List.fromList([24]),
      Uint8List.fromList([nativeAbiVersion + 1]),
    ]) {
      expect(() => readNativeFrame(frame), throwsFormatException);
    }
    final frame = readNativeFrame(
      Uint8List.fromList([nativeAbiVersion, 7, 0, 0, 0]),
    );
    expect(frame.u32(), 7);
    frame.finish();
  });
  test('room changes preserve notification settings, favourites, activity and avatars', () {
    for (final mode in [null, ...RoomNotificationMode.values]) {
      final writer = WireWriter()
        ..u32(9)
        ..boolean(true)
        ..string('!room:test')
        ..string('Room')
        ..string('Topic')
        ..boolean(true)
        ..u32(7)
        ..u32(3)
        ..u32(2)
        ..boolean(true)
        ..optionalString(r'$latest')
        ..optionalString(r'$read')
        ..optionalString(r'$fully-read')
        ..boolean(false)
        ..u32(0)
        ..boolean(mode != null);
      if (mode != null) writer.u32(mode.index);
      writer
        ..boolean(true)
        ..boolean(true)
        ..u64(1234567)
        ..optionalString('mxc://test/avatar')
        ..u32(1)
        ..string(r'$thread')
        ..u64(8)
        ..u64(4)
        ..u64(1)
        ..u64(1001)
        ..u64(40)
        ..u64(9);
      final bytes = writer.finish();
      final reader = WireReader(bytes);
      final change = readRoomChange(reader);
      reader.finish();
      expect(change.revision, 9);
      expect(change.room!.notificationMode, mode);
      expect(change.room!.favourite, isTrue);
      expect(change.room!.latestActivityMs, 1234567);
      expect(change.room!.avatar, 'mxc://test/avatar');
      expect(change.room!.unreadThreads, [
        (root: r'$thread', unread: 8, notifications: 4, mentions: 1),
      ]);
      expect(change.room!.unreadThreadTotals, (
        threads: 1001,
        notifications: 40,
        mentions: 9,
      ));
      expect(change.room!.unreadCount, 7);
      expect(change.room!.notificationCount, 3);
      expect(change.room!.mentionCount, 2);
      expect(change.room!.markedUnread, isTrue);
      expect(change.room!.readEventId, r'$read');
      expect(
        () => readRoomChange(
          WireReader(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
        ),
        throwsRangeError,
      );
    }
  });
  test(
    'notification threading follows trust without changing routing identity',
    () {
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
    },
  );
  test('media pages preserve skipped count, encryption, thread targets and cursors', () {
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

  test('Timeline message actions, formatting, trust and threads preserve independent states', () {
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
      ..boolean(true)
      ..u64(1234567)
      ..u32(65)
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
      ..boolean(true)
      ..string('crab.png')
      ..string('image/png')
      ..u64(80)
      ..boolean(true)
      ..boolean(true)
      ..u64(0)
      ..u64(0)
      ..string('reply:crab-revision')
      ..boolean(true) // the quoted message is an action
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
      ..u32(MessageAuthenticity.verified.index)
      ..boolean(false)
      ..optionalString('<strong>Updated text</strong>')
      ..optionalString('mxc://test/alice')
      ..boolean(true) // an action
      ..optionalString('Kept words') // what it said when it was removed
      ..optionalString('<i>Kept</i> words');
    final r = WireReader(w.finish());
    final message = readTimelineMessage(r);
    r.finish();
    expect(message.emote, isTrue);
    expect(message.deletedBody, 'Kept words');
    expect(message.deletedFormattedBody, '<i>Kept</i> words');
    expect(message.reply?.emote, isTrue);
    expect(message.id, 'stable-row');
    expect(message.formattedBody, '<strong>Updated text</strong>');
    expect(message.threadRootId, r'$thread-root');
    expect(message.threadReplyCount, 7);
    expect(message.edited, isTrue);
    expect(message.reply?.body, 'Quoted 🦀');
    expect(message.reply?.eventId, 'quoted-event');
    expect(message.reply?.authenticity, MessageAuthenticity.unsignedDevice);
    expect(message.authenticity, MessageAuthenticity.verified);
    expect(message.readers.single, (userId: '@bob:test', timestampMs: 1234567));
    expect(message.readerCount, 65);
    expect(message.senderAvatar, 'mxc://test/alice');
    expect(message.reply?.image?.name, 'crab.png');
    expect(message.reply?.image?.encrypted, isTrue);
    expect(message.reply?.image?.contentRevision, 'reply:crab-revision');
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

  test('Message versions keep their order, HTML and times', () {
    final w = WireWriter()
      ..u32(2)
      ..string('Frist')
      ..optionalString(null)
      ..u64(1)
      ..string('First')
      ..optionalString('<b>First</b>')
      ..u64(9000000002);
    final r = WireReader(w.finish());
    final versions = r.list(() => readMessageVersion(r));
    r.finish();
    expect(
      [
        for (final version in versions)
          [version.body, version.formattedBody, version.timestampMs],
      ],
      [
        ['Frist', null, 1],
        ['First', '<b>First</b>', 9000000002],
      ],
    );
  });
}
