// Disposable loopback acceptance through the public manual ABI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

Future<void> main() async {
  final input = StreamIterator(probeInputLines());
  ChatSession? session;
  final subscriptions = <StreamSubscription<dynamic>>[];
  Object? failure;
  void marker(String stage) =>
      writeProbeRecord('media_history', {'stage': stage});
  Future<void> until(bool Function() ready) => waitForProbe(
    ready,
    timeout: const Duration(seconds: 90),
    interval: const Duration(milliseconds: 20),
    failed: () => failure != null,
    failure: () =>
        StateError('Media history fixture did not reach its expected state.'),
  );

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
      () => active.any(
        (m) => m.body == 'Live historyneedle while browsing media',
      ),
    );
    // New arrivals do not reorder an already visible search page. Refresh
    // explicitly after the live sync, as the app's Refresh results action does.
    final refreshed = await session
        .searchCachedMessages('historyneedle', roomId: room)
        .firstWhere((batch) => batch.complete && !batch.invalidated)
        .timeout(const Duration(seconds: 30));
    results = refreshed;
    if (!refreshed.results.any(
      (m) => m.body == 'Live historyneedle while browsing media',
    )) {
      throw StateError('Refreshed local search missed the live message.');
    }
    if (summary!.fullyReadEventId != fullyRead) {
      throw StateError('Browsing media advanced the read marker.');
    }
    // Fetch through multiple SDK batches on a fresh device. The original
    // encrypted messages are outside its live timeline and span key rotations.
    var batches = 0;
    HistoryProgress last;
    do {
      last = await session.loadHistory(room, pageLimit: 2).last;
      if (!last.finished || ++batches > 40) {
        throw StateError('Room history backfill did not finish.');
      }
    } while (!last.reachedStart);
    for (final oldestFirst in [true, false]) {
      final page = await session
          .searchCachedMessages(
            'Navigation fixture ',
            roomId: room,
            oldestFirst: oldestFirst,
          )
          .firstWhere((page) => page.complete && !page.invalidated);
      final expected = oldestFirst
          ? 'Navigation fixture 0'
          : 'Navigation fixture 619';
      if (page.results.firstOrNull?.body != expected || !page.limited) {
        throw StateError(
          'Room history did not return the global date boundary: $expected.',
        );
      }
    }
    if (summary!.fullyReadEventId != fullyRead) {
      throw StateError(
        'Searching older room history advanced the read marker.',
      );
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
    writeProbeRecord('media_history', {
      'passed': true,
      'pages': pages,
      'files': found.length,
    });
  } catch (error) {
    writeProbeRecord('media_history', {
      'category': error.runtimeType.toString(),
      'detail': error is StateError ? error.message : null,
    });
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
