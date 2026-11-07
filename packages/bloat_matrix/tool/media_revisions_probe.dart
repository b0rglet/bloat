/// Actual independent encrypted media edits through the production public ABI.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

// Fixture-only runtime is shared with checkout tools, outside package lib/.
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/javascript_client.dart' show JavaScriptClient;
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/matrix_worker.dart' show eventually;
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/tool_runtime.dart';
import '../../../tool/matrix_fixture.dart';

void checkMedia(bool value, String message) {
  if (!value) throw ToolFailure(message);
}

Future<void> main() => toolMain(() async {
  final root = await Directory.systemTemp.createTemp('bloat-media-revisions-');
  LocalMatrixServer? server;
  ChatSession? bloat;
  JavaScriptClient? alice, bob;
  final subscriptions = <StreamSubscription<dynamic>>[];
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24), recovery = fixtureSecret(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    final peer = alice = await JavaScriptClient.start();
    await peer.call(
      'login',
      args: {'server': server.url, 'user': 'alice', 'password': password},
    );
    await peer.call(
      'bootstrap',
      args: {'password': password, 'passphrase': recovery},
    );
    final room = await peer.call(
      'create_room',
      args: {'name': 'Encrypted media revisions'},
    ) as String;
    final first = List.generate(32 * 1024, (i) => i % 251),
        second = List.generate(32 * 1024, (i) => (i + 79) % 251);
    for (final (label, bytes) in [('first', first), ('second', second)]) {
      await peer.call(
        'media_prepare',
        args: {'label': label, 'name': 'same.bin', 'bytes': bytes},
      );
    }
    // Put the attachment inside a page with several originals, away from its
    // cursor boundary, so fresh edit filtering is exercised on later revisions.
    await peer.call('send_many', args: {'room': room, 'count': 5});
    final original = await peer.call(
      'media_send',
      args: {'room': room, 'label': 'first'},
    ) as String;
    await peer.call('send_many', args: {'room': room, 'count': 5});
    checkMedia(
      await peer.call(
            'event_encrypted',
            args: {'room': room, 'event': original},
          ) ==
          true,
      'Independent media event was not encrypted on the server.',
    );
    await eventually(
      () => peer.call('backup_ready', args: {'room': room}),
      timeout: const Duration(seconds: 120),
    );
    bloat = await ChatSession.login(
      homeserver: server.url,
      username: 'alice',
      password: password,
      dataPath: '${root.path}/bloat',
      storeSecret: fixtureSecret(32),
    );
    var joined = false;
    Object? failure;
    subscriptions.add(
      bloat.watchRooms().listen(
        (u) => joined = u.rooms.any((r) => r.id == room),
        onError: (Object e) => failure = e,
      ),
    );
    await eventually(() => joined || failure != null);
    checkMedia(failure == null, 'Room sync failed.');
    await bloat.recoverKeys(recoveryKey: recovery);
    final trusted = await bloat.sessionRecord();
    await eventually(
      () async =>
          (await peer.call(
            'device_trust',
            args: {'user': trusted.userId, 'device': trusted.deviceId},
          ))['signed_by_owner'] ==
          true,
      timeout: const Duration(seconds: 90),
    );
    List<TimelineMessage> live = [];
    subscriptions.add(
      bloat
          .watchTimeline(roomId: room, subscriptionId: 1)
          .listen((u) => live = u.messages, onError: (Object e) => failure = e),
    );
    final session = bloat;
    Future<List<RoomMediaItem>> gallery() async {
      final found = <RoomMediaItem>[];
      String? token;
      final cursors = <String>{};
      for (var page = 0; page < 4; page++) {
        final result = await session.roomMedia(room, from: token);
        found.addAll(result.items);
        token = result.nextBatch;
        if (token == null) return found;
        checkMedia(cursors.add(token), 'Media cursor repeated.');
      }
      throw const ToolFailure('Fixture exceeded its bounded media pages.');
    }

    Future<RoomMediaItem?> originalFile() async {
      final items = await gallery();
      checkMedia(
        items.every((i) => i.eventId == original),
        'An aggregation became a standalone gallery file.',
      );
      checkMedia(
        items.length <= 1,
        'Media revisions duplicated the canonical file.',
      );
      return items.singleOrNull;
    }

    final initial = await eventually(
      originalFile,
      timeout: const Duration(seconds: 90),
    );
    checkMedia(
      initial!.attachment.encrypted,
      'Independent attachment was not encrypted.',
    );
    checkMedia(
      RegExp(r'^[a-f0-9]{64}$').hasMatch(initial.attachment.contentRevision),
      'Content revision is not opaque.',
    );
    checkMedia(
      jsonEncode(
            await session.downloadAttachment(
              roomId: room,
              messageId: original,
              contentRevision: initial.attachment.contentRevision,
            ),
          ) ==
          jsonEncode(first),
      'Initial encrypted bytes changed.',
    );
    stdout.writeln(
      'PASS encrypted attachment, opaque revision and canonical gallery identity',
    );

    // Keep URL, filename and size fixed while varying authenticated encryption
    // metadata. Cached and freshly decrypted bytes must agree for one revision.
    Future<RoomMediaItem> sourceEdit(String label, String previous) async {
      await peer.call(
        'media_edit',
        args: {'room': room, 'label': label, 'original': original},
      );
      final item = await eventually(() async {
        final value = await originalFile();
        return value != null && value.attachment.contentRevision != previous
            ? value
            : null;
      });
      await eventually(
        () => live.any(
          (m) =>
              m.eventId == original &&
              m.attachment?.contentRevision == item!.attachment.contentRevision,
        ),
      );
      return item!;
    }

    Future<List<int>> currentBytes(RoomMediaItem item) =>
        session.downloadAttachment(
          roomId: room,
          messageId: original,
          contentRevision: item.attachment.contentRevision,
        );
    await peer.call(
      'media_variant',
      args: {'source': 'first', 'label': 'bad-hash', 'kind': 'hash'},
    );
    final badHash = await sourceEdit(
      'bad-hash',
      initial.attachment.contentRevision,
    );
    try {
      await currentBytes(badHash);
      throw const ToolFailure(
        'Cached plaintext bypassed the changed attachment hash.',
      );
    } on CoreError catch (error) {
      checkMedia(
        error.kind == CoreErrorKind.network,
        'Changed hash must fail verification.',
      );
    }
    var previous = badHash;
    for (final kind in ['iv', 'key']) {
      final restored = await sourceEdit(
        'first',
        previous.attachment.contentRevision,
      );
      checkMedia(
        jsonEncode(await currentBytes(restored)) == jsonEncode(first),
        'Valid source must retain its original cached bytes.',
      );
      await peer.call(
        'media_variant',
        args: {'source': 'first', 'label': 'changed-$kind', 'kind': kind},
      );
      final changed = await sourceEdit(
        'changed-$kind',
        restored.attachment.contentRevision,
      );
      final cached = await currentBytes(changed);
      checkMedia(
        jsonEncode(cached) != jsonEncode(first),
        'Changed encryption metadata returned old plaintext.',
      );
      await session.clearDownloadedMedia();
      checkMedia(
        jsonEncode(await currentBytes(changed)) == jsonEncode(cached),
        'Cached and refetched bytes disagree for the same revision.',
      );
      previous = changed;
    }
    final restored = await sourceEdit(
      'first',
      previous.attachment.contentRevision,
    );
    checkMedia(
      jsonEncode(await currentBytes(restored)) == jsonEncode(first),
      'Restored source must download original bytes.',
    );
    stdout.writeln(
      'PASS source-bound encrypted cache: changed hash rejects cached plaintext; changed IV/key agree before and after cache clear',
    );

    await peer.call(
      'send_many',
      args: {'room': room, 'count': 120},
      timeout: const Duration(seconds: 180),
    );
    final edit = await peer.call(
      'media_edit',
      args: {'room': room, 'label': 'second', 'original': original},
    ) as String;
    checkMedia(
      await peer.call('event_encrypted', args: {'room': room, 'event': edit}) ==
          true,
      'Media replacement was not encrypted on the server.',
    );
    final edited = await eventually(() async {
      final item = await originalFile();
      return item != null &&
              item.attachment.contentRevision !=
                  initial.attachment.contentRevision
          ? item
          : null;
    }, timeout: const Duration(seconds: 90));
    checkMedia(
      edited!.eventId == original,
      'Edited media changed canonical identity.',
    );
    checkMedia(
      edited.attachment.name == initial.attachment.name &&
          edited.attachment.size == initial.attachment.size,
      'Fixture must preserve name and size.',
    );
    await eventually(
      () => live.any(
        (m) =>
            m.eventId == original &&
            m.attachment?.contentRevision == edited.attachment.contentRevision,
      ),
      timeout: const Duration(seconds: 90),
    );
    try {
      await session.downloadAttachment(
        roomId: room,
        messageId: original,
        contentRevision: initial.attachment.contentRevision,
      );
      throw const ToolFailure('Stale revision downloaded replacement bytes.');
    } on CoreError catch (error) {
      checkMedia(
        error.kind == CoreErrorKind.invalidInput,
        'Stale revision error was misclassified.',
      );
    }
    checkMedia(
      jsonEncode(
            await session.downloadAttachment(
              roomId: room,
              messageId: original,
              contentRevision: edited.attachment.contentRevision,
            ),
          ) ==
          jsonEncode(second),
      'Edited encrypted bytes or cache identity changed.',
    );
    await session.clearDownloadedMedia();
    checkMedia(
      jsonEncode(
            await session.downloadAttachment(
              roomId: room,
              messageId: original,
              contentRevision: edited.attachment.contentRevision,
            ),
          ) ==
          jsonEncode(second),
      'Refetched encrypted bytes changed.',
    );
    stdout.writeln(
      'PASS edit outside history page, same metadata, stale revision rejection and encrypted cache/refetch bytes',
    );

    final repeated = await peer.call(
      'media_edit',
      args: {'room': room, 'label': 'second', 'original': original},
    ) as String;
    final latest = await eventually(() async {
      final item = await originalFile();
      return item != null &&
              item.attachment.contentRevision !=
                  edited.attachment.contentRevision
          ? item
          : null;
    });
    checkMedia(repeated != edit, 'Fixture reused edit identity.');
    checkMedia(
      latest!.attachment.name == edited.attachment.name &&
          latest.attachment.size == edited.attachment.size,
      'Repeated edit changed metadata.',
    );
    stdout.writeln(
      'PASS repeated edit with identical media source and metadata changes revision',
    );

    final other = bob = await JavaScriptClient.start();
    await other.call(
      'login',
      args: {'server': server.url, 'user': 'bob', 'password': password},
    );
    await other.call(
      'bootstrap',
      args: {'password': password, 'passphrase': fixtureSecret(24)},
    );
    await peer.call('invite', args: {'room': room, 'user': '@bob:bloat.local'});
    await other.call('join_room', args: {'room': room});
    await other.call(
      'media_prepare',
      args: {'label': 'forged', 'name': 'same.bin', 'bytes': first},
    );
    final forged = await other.call(
      'media_edit',
      args: {'room': room, 'label': 'forged', 'original': original},
    ) as String;
    checkMedia(
      await other.call(
            'event_encrypted',
            args: {'room': room, 'event': forged},
          ) ==
          true,
      'Cross-sender fixture must use a real encrypted event.',
    );
    // Also test an authenticated same-sender plaintext replacement for an
    // encrypted original. Only the SDK decides its validity and provenance.
    final saved =
        jsonDecode((await session.sessionRecord()).sessionJson) as Map;
    final token = (saved['session'] as Map)['access_token'] as String;
    final unencrypted = {
      'msgtype': 'm.file',
      'body': 'same.bin',
      'url': 'mxc://bloat.local/forged-clear',
      'info': {'size': first.length, 'mimetype': 'application/octet-stream'},
    };
    final clear = await matrixRequest(
      server.url,
      '/_matrix/client/v3/rooms/${Uri.encodeComponent(room)}/send/m.room.message/invalid-clear',
      method: 'PUT',
      token: token,
      body: {
        ...unencrypted,
        'm.new_content': unencrypted,
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': original},
      },
    );
    await eventually(() => live.any((m) => m.eventId == original));
    final defended = await originalFile();
    checkMedia(
      defended!.attachment.contentRevision == latest.attachment.contentRevision,
      'Invalid replacement changed attachment authority.',
    );
    checkMedia(
      (await gallery()).every(
        (i) => i.eventId != forged && i.eventId != clear['event_id'],
      ),
      'Invalid edit was exposed as a file.',
    );
    stdout.writeln(
      'PASS SDK rejects cross-sender and plaintext edits without gallery duplicates',
    );

    await peer.call('redact', args: {'room': room, 'event': repeated});
    final reverted = await eventually(() async {
      final item = await originalFile();
      return item?.attachment.contentRevision ==
              edited.attachment.contentRevision
          ? item
          : null;
    });
    checkMedia(
      reverted!.eventId == original,
      'Redacted edit changed canonical identity.',
    );
    await peer.call('redact', args: {'room': room, 'event': original});
    await eventually(() async => (await gallery()).isEmpty);
    try {
      await session.downloadAttachment(
        roomId: room,
        messageId: original,
        contentRevision: reverted.attachment.contentRevision,
      );
      throw const ToolFailure('Redacted message retained download authority.');
    } on CoreError catch (error) {
      checkMedia(
        error.kind == CoreErrorKind.invalidInput,
        'Redacted media error was misclassified.',
      );
    }
    stdout.writeln(
      'PASS edit redaction restores prior revision and original redaction removes cached download authority',
    );
  } finally {
    await bloat?.shutdown();
    for (final sub in subscriptions) {
      await sub.cancel();
    }
    bloat?.dispose();
    await bob?.close();
    await alice?.close();
    await server?.stop();
    await root.delete(recursive: true);
  }
});
