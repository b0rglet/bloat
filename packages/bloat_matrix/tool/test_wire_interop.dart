import 'dart:io';
import 'dart:typed_data';

import 'package:bloat_matrix/src/ffi/wire.dart';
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
        0,
        12,
        '!invite:test',
        'Invitation',
        '@i:test',
        'Inviter',
        false,
        true,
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
    reader.finish();
  });
}
