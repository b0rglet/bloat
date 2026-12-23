import 'dart:io';
import 'dart:typed_data';

import 'package:bloat_matrix/src/client.dart';
import 'package:bloat_matrix/src/ffi/wire.dart';
import 'package:bloat_matrix/src/models.dart';
import 'package:bloat_matrix/src/room_feature_wire.dart';
import 'package:test/test.dart';

void main() {
  test('Dart reads reply records from the shipping Rust encoders', () async {
    final output = await Directory.systemTemp.createTemp('bloat-wire-');
    addTearDown(() => output.delete(recursive: true));
    final executable =
        '${output.path}/samples${Platform.isWindows ? '.exe' : ''}';
    final build = await Process.run('rustc', [
      '--edition=2024',
      'tool/fixtures/wire_samples.rs',
      '-o',
      executable,
    ]);
    expect(build.exitCode, 0, reason: build.stderr.toString());
    final run = await Process.run(executable, [], stdoutEncoding: null);
    expect(run.exitCode, 0, reason: run.stderr.toString());
    final reader = WireReader(Uint8List.fromList(run.stdout as List<int>));
    final security = readAccountSecurity(reader);
    expect(
      [
        security.deviceId,
        security.verified,
        security.recovery,
        security.backup,
        security.hasIdentity,
        security.canInitialize,
      ],
      ['DEVICE', true, 'recover', 'backup', false, true],
    );
    final verification = readVerificationUpdate(reader);
    expect(
      [
        verification.stage,
        verification.deviceId,
        verification.emoji,
        verification.emojiLabels,
        verification.decimals,
      ],
      [
        'compare',
        'REMOTE',
        ['🐟'],
        ['fish'],
        [23, 4567],
      ],
    );
    final session = readSessionRecord(reader);
    expect(
      [
        session.homeserver,
        session.userId,
        session.deviceId,
        session.sessionJson,
      ],
      ['https://example.invalid', '@a:example', 'LOCAL', '{}'],
    );
    final notification = readIncomingNotification(reader);
    expect(
      [
        notification.roomId,
        notification.eventId,
        notification.roomName,
        notification.senderId,
        notification.senderName,
        notification.body,
        notification.timestampMs,
        notification.noisy,
        notification.highlighted,
        notification.authenticity.name,
        notification.threadRootId,
      ],
      [
        '!room:test',
        r'$event',
        'Room',
        '@b:test',
        'Bob',
        null,
        -21,
        true,
        false,
        'verified',
        r'$root',
      ],
    );
    final directory = readRoomDirectory(reader),
        member = directory.members.single;
    expect(
      [
        directory.name,
        directory.topic,
        directory.encrypted,
        directory.canInvite,
        directory.canSetName,
        directory.canSetTopic,
        directory.total,
        directory.matched,
        member.id,
        member.name,
        member.membership,
        directory.nextCursor,
      ],
      [
        'Directory',
        'Topic',
        true,
        false,
        true,
        false,
        500,
        3,
        '@c:test',
        'C',
        'join',
        'continue',
      ],
    );
    final rooms = readRoomUpdate(reader), invite = rooms.invitations.single;
    expect(readRoomUpdate(reader).sendIssues, isNull);
    expect(readRoomUpdate(reader).sendIssues, isEmpty);
    final issue = rooms.sendIssues!.single;
    expect(issue.reviewToken, isNull);
    expect(issue.waitingOffset, 0);
    expect(issue.failed, isTrue);
    expect(
      [
        issue.roomId,
        issue.transactionId,
        issue.kind,
        issue.createdAtMs,
        issue.reason,
        issue.canRetry,
        issue.retrying,
        issue.waitingCount,
        issue.waiting.isEmpty,
      ],
      [
        '!blocked:test',
        'upload',
        'attachment',
        1700000000000,
        'Upload failed (HTTP 413).',
        true,
        false,
        3,
        true,
      ],
    );
    expect(
      [
        rooms.sequence,
        rooms.status.name,
        rooms.rooms.length,
        rooms.actionRevision,
        invite.id,
        invite.name,
        invite.inviterId,
        invite.inviterName,
        invite.encrypted,
        invite.isDirect,
      ],
      [
        11,
        'reconnecting',
        1,
        12,
        '!invite:test',
        'Invitation',
        '@i:test',
        'Inviter',
        false,
        true,
      ],
    );
    final summary = rooms.rooms.single;
    expect(
      [
        summary.id,
        summary.name,
        summary.topic,
        summary.encrypted,
        summary.unreadCount,
        summary.notificationCount,
        summary.mentionCount,
        summary.markedUnread,
        summary.latestEventId,
        summary.readEventId,
        summary.fullyReadEventId,
        summary.isSpace,
        summary.spaceChildren,
        summary.notificationMode?.name,
        summary.favourite,
        summary.latestActivityMs,
        summary.avatar,
        summary.unreadThreads,
        summary.unreadThreadTotals,
      ],
      [
        '!summary:test',
        'Summary',
        'Topic of the room',
        true,
        29,
        17,
        3,
        false,
        r'$latest',
        r'$read',
        r'$fully-read',
        true,
        ['!child-a:test', '!child-b:test'],
        'muted',
        false,
        8000000001,
        'mxc://test/avatar',
        [(root: r'$unread-root', unread: 11, notifications: 7, mentions: 2)],
        (threads: 1001, notifications: 0x0102030405060708, mentions: 9),
      ],
    );
    final poll = readPoll(reader), answer = poll.answers.single;
    expect(
      [
        poll.question,
        answer.id,
        answer.text,
        answer.votes,
        answer.selected,
        poll.maxSelections,
        poll.totalVoters,
        poll.closed,
        poll.resultsVisible,
        poll.canVote,
        poll.canEnd,
        poll.edited,
      ],
      ['Lunch?', 'a', 'Soup', 3, true, 1, 4, true, true, false, false, true],
    );
    final devices = readAccountDevicePage(reader),
        device = devices.devices.single;
    expect(
      [
        devices.total,
        devices.nextCursor,
        device.id,
        device.name,
        device.current,
        device.trust,
        device.lastSeenMs,
        device.lastSeenIp,
      ],
      [4, 'devices', 'PHONE', 'Primary', false, 'verified', 9876543210, null],
    );
    final reactions = readReactionDetailsPage(reader),
        reaction = reactions.participants.single;
    expect(
      [reaction.key, reaction.senderId, reactions.total, reactions.nextCursor],
      ['🐟', '@p:test', 2, null],
    );
    final media = readRoomMediaPage(reader),
        item = media.items.single,
        file = item.attachment;
    expect(
      [
        item.eventId,
        item.senderId,
        item.senderName,
        item.timestampMs,
        item.threadRoot,
        item.authenticity.name,
        file.name,
        file.mime,
        file.size,
        file.image,
        file.encrypted,
        file.transferred,
        file.total,
        file.contentRevision,
        media.nextBatch,
        media.scanned,
        media.missingKeys,
        media.skippedItems,
      ],
      [
        r'$media',
        '@m:test',
        'M',
        456,
        r'$media-root',
        'unknownDevice',
        'photo.png',
        'image/png',
        4000000001,
        true,
        false,
        42,
        789,
        'rev',
        'images',
        71,
        2,
        5,
      ],
    );
    final search = readCachedSearchBatch(reader), match = search.results.single;
    expect(
      [
        match.orderKey,
        match.threadRoot,
        match.roomId,
        match.roomName,
        match.eventId,
        match.senderId,
        match.body,
        match.timestampMs,
        match.authenticity.name,
        search.scannedEvents,
        search.scannedRooms,
        search.complete,
        search.limited,
        search.searchId,
        search.page,
        search.pendingEvents,
        search.invalidated,
      ],
      [
        9000000001,
        r'$original',
        '!search:test',
        'Search',
        r'$found',
        '@s:test',
        'Match',
        99,
        'unverifiedIdentity',
        501,
        8,
        true,
        false,
        9,
        10,
        11,
        true,
      ],
    );
    final threads = readThreadPage(reader),
        thread = threads.items.single,
        root = thread.root;
    expect(
      [
        root.eventId,
        root.senderId,
        root.senderName,
        root.body,
        root.timestampMs,
        root.kind.name,
        root.authenticity.name,
        thread.latest,
        thread.replyCount,
        thread.readCounts?.unread,
        thread.readCounts?.mentions,
        threads.nextBatch,
      ],
      [
        r'$thread',
        '@t:test',
        'T',
        'Question',
        101,
        'poll',
        'verified',
        null,
        7,
        5,
        2,
        null,
      ],
    );
    final name = readThreadNameState(reader);
    expect(
      [
        name.name,
        name.canRename,
        name.pendingName,
        name.sendFailed,
        name.error,
      ],
      ['Thread', true, null, true, 'offline'],
    );
    final profile = readAccountProfileRecord(reader);
    expect(
      [
        profile.displayName,
        profile.deviceName,
        profile.hasAvatar,
        profile.managedAccount,
      ],
      ['Ali', 'Tablet', true, false],
    );
    final actions = readMemberActionsRecord(reader);
    expect(
      [
        actions.own,
        actions.ignored,
        actions.membership,
        actions.powerLevel,
        actions.ownPowerLevel,
        actions.canKick,
        actions.canBan,
        actions.canUnban,
        actions.canSetPower,
      ],
      [false, true, 'join', '10', '50', true, false, false, true],
    );
    final discovered = readRoomDiscoveryRecord(reader);
    final room = discovered.rooms.single;
    expect(
      [
        room.id,
        room.name,
        room.alias,
        room.topic,
        room.members,
        room.joined,
        room.isSpace,
        room.joinRule,
        room.joinTarget,
        discovered.nextBatch,
      ],
      [
        '!d:test',
        'Garden',
        '#garden:test',
        'Plants',
        51,
        false,
        true,
        'restricted',
        '!d:test?via=test',
        'page 2',
      ],
    );
    final policy = readRoomPolicyRecord(reader);
    expect(
      [
        policy.join,
        policy.history,
        policy.editJoin,
        policy.editHistory,
        policy.editLevels,
        policy.notifyRoom,
        policy.manageChildren,
        policy.pin,
        policy.levels,
        policy.allowedRooms,
      ],
      [
        'restricted',
        'shared',
        true,
        false,
        true,
        false,
        true,
        false,
        ['50', '100'],
        ['!space:test'],
      ],
    );
    final progress = readHistoryProgressRecord(reader);
    expect(
      [
        progress.pages,
        progress.events,
        progress.reachedStart,
        progress.finished,
      ],
      [3, 52, true, false],
    );
    final exported = readHistoryExportBatchRecord(reader);
    final message = exported.messages.single;
    expect(
      [
        message.eventId,
        message.senderId,
        message.body,
        message.timestampMs,
        exported.scannedEvents,
        exported.finished,
        exported.limited,
      ],
      [r'$history', '@h:test', 'Snow', -4100, 9, false, true],
    );
    final review = readRoomSendIssue(reader);
    expect(review.transactionId, issue.transactionId);
    expect(review.reason, issue.reason);
    expect(review.reviewToken, 'revision');
    expect(review.waitingOffset, 50);
    expect(review.waitingCount, 51);
    final queued = review.waiting.single;
    expect(
      [queued.transactionId, queued.kind, queued.createdAtMs, queued.preview],
      ['later', 'message', null, 'Review ☕'],
    );
    final pending = readPendingChange(reader);
    expect(
      [pending.transactionId, pending.kind, pending.failed, pending.canRetry],
      ['txn-135', 'edit', true, false],
    );
    final catalog = readStickerCatalog(reader);
    expect(
      [
        for (final pack in catalog.packs) ...[
          pack.id,
          pack.name,
          for (final sticker in pack.stickers)
            [sticker.shortcode, sticker.body, sticker.url],
        ],
        catalog.notices,
      ],
      [
        'pack-a',
        'Animals',
        ['cat', 'A cat', 'mxc://test/cat'],
        ['dog', 'A dog', 'mxc://test/dog'],
        'pack-b',
        'Plants',
        ['fern', 'Fern', 'mxc://test/fern'],
        ['Widget unreachable'],
      ],
    );
    final timeline = readTimelineUpdate(reader);
    expect(
      [
        timeline.subscriptionId,
        timeline.sequence,
        timeline.messages.length,
        timeline.readEventId,
        timeline.fullyReadEventId,
        timeline.readStartKnown,
      ],
      [21, 22, 2, r'$read-marker', null, true],
    );
    final membership = timeline.membershipChanges.single;
    expect(membership.messageIndex, 1);
    expect(membership.id, 'member-row');
    expect(membership.userId, '@alex:test');
    expect(membership.name, 'Alex 🦀');
    expect(membership.timestampMs, 1800000000123);
    expect(membership.joined, isTrue);
    // Actions keep their kind of message on both records.
    expect(timeline.messages[0].emote, isFalse);
    expect(timeline.messages[0].reply!.emote, isTrue);
    expect(timeline.messages[1].emote, isTrue);
    // What a deleted message showed, kept on this device.
    expect(timeline.messages[0].deletedBody, isNull);
    expect(timeline.messages[0].deletedFormattedBody, isNull);
    expect(timeline.messages[1].deletedBody, 'Deleted words');
    expect(timeline.messages[1].deletedFormattedBody, '<i>Deleted</i> words');
    final full = timeline.messages[0],
        reply = full.reply!,
        replyImage = reply.image!,
        reaction2 = full.reactions.single,
        change = full.pendingChanges.single,
        sticker = full.attachment!,
        timelinePoll = full.poll!;
    expect(
      [
        full.id,
        full.eventId,
        full.transactionId,
        full.senderId,
        full.senderName,
        full.body,
        full.timestampMs,
        full.isOwn,
        full.status.name,
        full.kind.name,
        full.readers,
        full.readerCount,
        full.highlighted,
        full.notifiable,
        full.edited,
        full.canReply,
        full.canEdit,
        full.canRedact,
        full.canReact,
        full.editStatus?.name,
        full.redactionStatus?.name,
        full.threadRootId,
        full.threadReplyCount,
        full.authenticity.name,
        full.formattedBody,
        full.senderAvatar,
      ],
      [
        'item-1',
        r'$sticker',
        'txn-sticker',
        '@u:test',
        'U',
        'A cat',
        -7,
        true,
        'failed',
        'sticker',
        [
          (userId: '@r1:test', timestampMs: 0x0102030405060708),
          (userId: '@r2:test', timestampMs: null),
        ],
        65,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        'pending',
        'sent',
        r'$timeline-root',
        13,
        'verificationViolation',
        '<b>A cat</b>',
        'mxc://test/u',
      ],
    );
    expect(
      [
        reply.eventId,
        reply.senderId,
        reply.senderName,
        reply.body,
        reply.unavailable,
        reply.authenticity.name,
        replyImage.name,
        replyImage.mime,
        replyImage.size,
        replyImage.image,
        replyImage.encrypted,
        replyImage.transferred,
        replyImage.total,
        replyImage.contentRevision,
      ],
      [
        r'$parent',
        '@q:test',
        'Q',
        'Parent',
        false,
        'sentInClear',
        'reply.jpg',
        'image/jpeg',
        2048,
        true,
        true,
        1,
        2048,
        'reply-rev',
      ],
    );
    expect(
      [
        reaction2.key,
        reaction2.count,
        reaction2.senders,
        reaction2.selected,
        reaction2.pending,
        reaction2.failed,
        change.transactionId,
        change.kind,
        change.failed,
        change.canRetry,
      ],
      [
        '👍',
        3,
        ['@x:test', '@y:test'],
        true,
        false,
        true,
        'txn-react',
        'reaction',
        false,
        true,
      ],
    );
    expect(
      [
        sticker.name,
        sticker.mime,
        sticker.size,
        sticker.image,
        sticker.encrypted,
        sticker.transferred,
        sticker.total,
        sticker.contentRevision,
        timelinePoll.question,
        timelinePoll.answers,
        timelinePoll.maxSelections,
        timelinePoll.totalVoters,
        timelinePoll.closed,
        timelinePoll.resultsVisible,
        timelinePoll.canVote,
        timelinePoll.canEnd,
        timelinePoll.edited,
      ],
      [
        'cat.webp',
        'image/webp',
        6000000001,
        true,
        false,
        5,
        6,
        'sticker-rev',
        'Tea?',
        isEmpty,
        2,
        0,
        false,
        false,
        true,
        true,
        false,
      ],
    );
    final bare = timeline.messages[1];
    expect(
      [
        bare.id,
        bare.eventId,
        bare.transactionId,
        bare.senderId,
        bare.senderName,
        bare.body,
        bare.timestampMs,
        bare.isOwn,
        bare.status.name,
        bare.kind.name,
        bare.readers,
        bare.readerCount,
        bare.highlighted,
        bare.notifiable,
        bare.edited,
        bare.reply,
        bare.reactions,
        bare.canReply,
        bare.canEdit,
        bare.canRedact,
        bare.canReact,
        bare.pendingChanges,
        bare.editStatus,
        bare.redactionStatus,
        bare.attachment,
        bare.threadRootId,
        bare.threadReplyCount,
        bare.authenticity.name,
        bare.poll,
        bare.formattedBody,
        bare.senderAvatar,
      ],
      [
        'item-2',
        null,
        null,
        '@v:test',
        'V',
        'Plain',
        8000000002,
        false,
        'sent',
        'text',
        isEmpty,
        0,
        false,
        true,
        false,
        null,
        isEmpty,
        false,
        true,
        false,
        true,
        isEmpty,
        null,
        null,
        null,
        null,
        0,
        'unknown',
        null,
        null,
        null,
      ],
    );
    final changed = readRoomChange(reader), changedRoom = changed.room!;
    expect(
      [
        changed.revision,
        changedRoom.id,
        changedRoom.name,
        changedRoom.topic,
        changedRoom.encrypted,
        changedRoom.unreadCount,
        changedRoom.notificationCount,
        changedRoom.mentionCount,
        changedRoom.markedUnread,
        changedRoom.latestEventId,
        changedRoom.readEventId,
        changedRoom.fullyReadEventId,
        changedRoom.isSpace,
        changedRoom.spaceChildren,
        changedRoom.notificationMode,
        changedRoom.favourite,
        changedRoom.latestActivityMs,
        changedRoom.avatar,
        changedRoom.unreadThreads,
        changedRoom.unreadThreadTotals,
      ],
      [
        41,
        '!bare:test',
        'Bare',
        '',
        false,
        1,
        2,
        0,
        true,
        null,
        null,
        null,
        false,
        isEmpty,
        null,
        true,
        null,
        null,
        isEmpty,
        (threads: 0, notifications: 0, mentions: 0),
      ],
    );
    final removed = readRoomChange(reader);
    expect([removed.revision, removed.room], [42, null]);
    final offers = reader.list(() => readVerificationOffer(reader));
    expect(
      [
        for (final offer in offers) [offer.id, offer.userId, offer.deviceId],
      ],
      [
        ['offer-1', '@o:test', 'OTHER'],
        ['offer-2', '@p:test', 'PAD'],
      ],
    );
    final error = readCoreError(reader);
    expect(
      [error.kind.name, error.message, error.retryable],
      ['roomUnavailable', 'Room is gone', true],
    );
    final location = readMessageLocation(reader);
    expect([location.roomId, location.eventId], ['!linked:test', r'$linked']);
    expect(readLatestEditPage(reader), (eventId: r'$edit', next: null));
    expect(readLatestEditPage(reader), (eventId: null, next: 'older'));
    final usage = readMediaStorageUsage(reader);
    expect([usage.bytes, usage.known], [5000000003, true]);
    expect(readSearchIndexStatus(reader), SearchIndexStatus.retrying);
    expect(readMemberProfile(reader), (
      name: 'Member',
      avatarKey: 'mxc://test/member',
    ));
    // Rust variant names in declaration order must name the Dart value at the
    // same index, with nothing left over on either side.
    void expectVariants(List<Enum> values) {
      final pairs = reader.list(() => (reader.string(), reader.u32()));
      expect(
        [
          for (final (rust, index) in pairs)
            (rust[0].toLowerCase() + rust.substring(1), values[index].name),
        ],
        [for (final value in values) (value.name, value.name)],
      );
    }

    expectVariants(MessageKind.values);
    expectVariants(MessageStatus.values);
    expectVariants(CoreErrorKind.values);
    expectVariants(SearchIndexStatus.values);
    expectVariants(SyncStatus.values);
    expectVariants(RoomNotificationMode.values);
    expectVariants(MessageAuthenticity.values);
    final notification2 = readIncomingNotification(reader);
    expect(
      [
        notification2.roomId,
        notification2.eventId,
        notification2.roomName,
        notification2.senderId,
        notification2.senderName,
        notification2.body,
        notification2.timestampMs,
        notification2.noisy,
        notification2.highlighted,
        notification2.authenticity.name,
        notification2.threadRootId,
      ],
      [
        '!room2:test',
        r'$event2',
        'Room 2',
        '@e:test',
        'Eve',
        'Hello',
        1700000000000,
        false,
        true,
        'mismatchedSender',
        null,
      ],
    );
    final devices2 = readAccountDevicePage(reader),
        device2 = devices2.devices.single;
    expect(
      [
        devices2.total,
        devices2.nextCursor,
        device2.id,
        device2.name,
        device2.current,
        device2.trust,
        device2.lastSeenMs,
        device2.lastSeenIp,
      ],
      [1, null, 'LAPTOP', 'Laptop', true, 'unverified', null, '192.0.2.7'],
    );
    final threads2 = readThreadPage(reader),
        thread2 = threads2.items.single,
        latest2 = thread2.latest!;
    expect(
      [
        thread2.root.eventId,
        thread2.root.senderId,
        thread2.root.senderName,
        thread2.root.body,
        thread2.root.timestampMs,
        thread2.root.kind.name,
        thread2.root.authenticity.name,
        latest2.eventId,
        latest2.senderId,
        latest2.senderName,
        latest2.body,
        latest2.timestampMs,
        latest2.kind.name,
        latest2.authenticity.name,
        thread2.replyCount,
        thread2.readCounts,
        threads2.nextBatch,
      ],
      [
        r'$root2',
        '@w:test',
        'W',
        'Start',
        202,
        'text',
        'unknown',
        r'$latest2',
        '@z:test',
        'Z',
        'Fern',
        303,
        'sticker',
        'unsignedDevice',
        4,
        null,
        'threads 2',
      ],
    );
    final name2 = readThreadNameState(reader);
    expect(
      [
        name2.name,
        name2.canRename,
        name2.pendingName,
        name2.sendFailed,
        name2.error,
      ],
      [null, false, 'Renamed', false, null],
    );
    final versions = reader.list(() => readMessageVersion(reader));
    expect(
      [
        for (final version in versions)
          [version.body, version.formattedBody, version.timestampMs],
      ],
      [
        ['Frist', null, 9000000001],
        ['First', '<b>First</b>', 9000000002],
      ],
    );
    final call = readCallState(reader);
    expect(
      [
        call.phase,
        call.microphone,
        call.camera,
        call.screen,
        call.speaking,
        for (final member in call.members)
          [
            member.userId,
            member.deviceId,
            member.bloat,
            member.connected,
            member.speaking,
            member.microphone,
            member.camera,
            member.screen,
          ],
        call.notice,
        call.endedReason,
      ],
      [
        CallPhase.reconnecting,
        false,
        true,
        ScreenShare.preview,
        true,
        ['@b:test', 'BDEVICE', true, true, false, true, true, false],
        ['@c:test', 'CDEVICE', false, false, true, false, false, true],
        'Your camera stopped.',
        null,
      ],
    );
    final ended = readCallState(reader);
    expect(
      [
        ended.phase,
        ended.microphone,
        ended.camera,
        ended.screen,
        ended.members,
        ended.endedReason,
      ],
      [
        CallPhase.ended,
        true,
        false,
        ScreenShare.off,
        isEmpty,
        'The call ended.',
      ],
    );
    final size = readVideoSize(reader);
    expect(
      [size.width, size.height, size.rotation, size.aspectRatio],
      [1280, 720, 90, 720 / 1280],
    );
    reader.finish();
  });
}
