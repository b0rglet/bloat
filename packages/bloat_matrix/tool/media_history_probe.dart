// Disposable loopback acceptance through the public manual ABI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> main() async {
  final input = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  ChatSession? session;
  final subscriptions = <StreamSubscription<dynamic>>[];
  Object? failure;
  void marker(String stage) =>
      stdout.writeln(jsonEncode({'media_history': true, 'stage': stage}));
  Future<void> until(bool Function() ready) async {
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!ready()) {
      if (failure != null || DateTime.now().isAfter(deadline)) {
        throw StateError(
          'Media history fixture did not reach its expected state.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  try {
    await input.moveNext();
    final config = jsonDecode(input.current) as Map<String, dynamic>;
    final uri = Uri.parse(config['server'] as String);
    if (uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        await Directory(config['path'] as String).exists()) {
      throw StateError('Disposable loopback data required.');
    }
    session = await ChatSession.login(
      homeserver: uri.toString(),
      username: 'alice',
      password: config['password'] as String,
      dataPath: config['path'] as String,
      storeSecret: config['secret'] as String,
    );
    final room = config['room'] as String, old = config['old'] as String;
    RoomSummary? summary;
    subscriptions.add(
      session.watchRooms().listen((u) {
        summary = u.rooms.where((r) => r.id == room).firstOrNull;
      }, onError: (Object error) => failure = error),
    );
    await until(() => summary != null);
    await session.recoverKeys(recoveryKey: config['recovery'] as String);
    List<TimelineMessage> active = [];
    final live = session
        .watchTimeline(roomId: room, subscriptionId: 1)
        .listen((u) => active = u.messages, onError: (Object e) => failure = e);
    subscriptions.add(live);
    await until(() => active.any((m) => m.attachment?.name == 'recent.bin'));
    if (active.any((m) => m.eventId == old)) {
      throw StateError('Old media must be outside the active window.');
    }
    final fullyRead = summary!.fullyReadEventId;
    CachedSearchBatch? results;
    subscriptions.add(
      session
          .searchCachedMessages('historyneedle', roomId: room)
          .listen((u) => results = u, onError: (Object e) => failure = e),
    );
    marker('watching');
    await input.moveNext(); // Host sends live traffic while we read old pages.
    final found = <String, RoomMediaItem>{};
    String? cursor;
    var pages = 0;
    var missingKeys = 0;
    var skippedItems = 0;
    final tokens = <String>{};
    do {
      var page = await session.roomMedia(room, from: cursor);
      // Room.messages schedules SDK backup downloads for missing sessions.
      // A visible gallery retries that same cursor while those keys arrive.
      for (var attempt = 0; page.missingKeys > 0 && attempt < 10; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        page = await session.roomMedia(room, from: cursor);
      }
      missingKeys += page.missingKeys;
      skippedItems += page.skippedItems;
      if (page.scanned > 100 || page.items.length > 100) {
        throw StateError('Unbounded media page.');
      }
      for (final item in page.items) {
        found[item.eventId] = item;
      }
      cursor = page.nextBatch;
      if (cursor != null && !tokens.add(cursor)) {
        throw StateError('Repeated media cursor.');
      }
      if (++pages > 20) throw StateError('Media history did not terminate.');
    } while (cursor != null);
    if (pages < 6 ||
        found.length != 2 ||
        !found.containsKey(old) ||
        skippedItems != 0) {
      throw StateError(
        'Historical media incomplete: pages=$pages files=${found.length} old=${found.containsKey(old)} missing_keys=$missingKeys skipped_items=$skippedItems.',
      );
    }
    final item = found[old]!;
    if (!item.attachment.encrypted || item.attachment.size != 2 * 1024 * 1024) {
      throw StateError('Encrypted metadata mismatch.');
    }
    final bytes = await session.downloadAttachment(
      roomId: room,
      messageId: old,
    );
    if (bytes.length != 2 * 1024 * 1024 ||
        bytes.indexed.any((p) => p.$2 != p.$1 % 251)) {
      throw StateError('Old encrypted file bytes mismatch.');
    }
    await until(
      () =>
          results?.results.any(
                (m) => m.body == 'Live historyneedle while browsing media',
              ) ==
              true &&
          active.any(
            (m) => m.body == 'Live historyneedle while browsing media',
          ),
    );
    if (summary!.fullyReadEventId != fullyRead) {
      throw StateError('Browsing media advanced the read marker.');
    }
    marker('paged_media_and_live_search');
    final match = results!.results.singleWhere(
      (m) => m.body == 'Live historyneedle while browsing media',
    );
    await live.cancel();
    await session.closeTimeline(subscriptionId: 1);
    List<TimelineMessage> focused = [];
    subscriptions.add(
      session
          .watchTimeline(
            roomId: room,
            subscriptionId: 2,
            eventId: match.eventId,
          )
          .listen(
            (u) => focused = u.messages,
            onError: (Object e) => failure = e,
          ),
    );
    await until(
      () => focused.any(
        (m) => m.eventId == match.eventId && m.body == match.body,
      ),
    );
    marker('search_context_exact');
    marker('redact_old');
    await input.moveNext();
    var rejected = false;
    try {
      await session.downloadAttachment(roomId: room, messageId: old);
    } on CoreError {
      rejected = true;
    }
    if (!rejected) {
      throw StateError('A redacted gallery entry remained downloadable.');
    }
    marker('redaction_checked');
    for (final token in ['', 'x' * 4097]) {
      var invalid = false;
      try {
        await session.roomMedia(room, from: token);
      } on CoreError catch (e) {
        invalid = e.kind == CoreErrorKind.invalidInput;
      }
      if (!invalid) throw StateError('Invalid media cursor accepted.');
    }
    stdout.writeln(
      jsonEncode({
        'media_history': true,
        'passed': true,
        'pages': pages,
        'files': found.length,
      }),
    );
  } catch (error) {
    stdout.writeln(
      jsonEncode({
        'media_history': true,
        'category': error.runtimeType.toString(),
        'detail': error is StateError ? error.message : null,
      }),
    );
    exitCode = 1;
  } finally {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    if (session != null) {
      await session.shutdown();
      session.dispose();
    }
    await input.cancel();
  }
}
