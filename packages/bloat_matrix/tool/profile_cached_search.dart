/// Time the packaged native library, Dart decoding and focused context on the
/// synthetic store used by the five-year Rust benchmark. Run on a fixture copy.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> main(List<String> args) async {
  final options = args.skip(1).toSet();
  final idle = options.contains('--idle'),
      reopen = options.contains('--reopen');
  final archived = options.contains('--archive');
  if (args.isEmpty ||
      options.difference({'--idle', '--reopen', '--archive'}).isNotEmpty ||
      archived && (idle || reopen)) {
    throw ArgumentError(
      'Pass the synthetic fixture directory. Add --archive for offline archive search, or --idle and/or --reopen for a signed-in session.',
    );
  }
  final path = Directory(args.first).absolute.path;
  const secret = 'synthetic-search-store-secret-at-least-32-bytes';
  if ((await File('$path/SYNTHETIC_SEARCH_FIXTURE').readAsString()).trim() !=
      secret) {
    throw StateError(
      'This benchmark requires a marked synthetic search fixture.',
    );
  }
  if (archived) {
    await _profileArchive(path, secret);
    return;
  }
  // No homeserver history is available. Reject a network context lookup even
  // if a later implementation falls back and happens to yield the target.
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var contextRequests = 0;
  server.listen((request) async {
    if (request.uri.path.contains('/context/') ||
        request.uri.path.endsWith('/messages')) {
      contextRequests++;
    }
    final versions = request.uri.path == '/_matrix/client/versions';
    request.response.statusCode = versions ? 200 : 404;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode(
        versions
            ? {
                'versions': ['v1.15'],
              }
            : {
                'errcode': 'M_NOT_FOUND',
                'error': 'No remote history in this fixture',
              },
      ),
    );
    await request.response.close();
  });
  ChatSession? session;
  StreamSubscription<RoomUpdate>? rooms;
  try {
    const room = '!room:test';
    Future<ChatSession> restore() => ChatSession.restore(
      homeserver: 'http://127.0.0.1:${server.port}',
      dataPath: path,
      storeSecret: secret,
      sessionJson: jsonEncode({
        'kind': 'Matrix',
        'session': {
          'access_token': 'synthetic-search-token',
          'user_id': '@me:test',
          'device_id': 'INDEX',
        },
      }),
    );
    if (reopen) {
      final previous = await restore();
      final firstRooms = Completer<void>();
      final watcher = previous.watchRooms().listen((_) {
        if (!firstRooms.isCompleted) firstRooms.complete();
      });
      try {
        await firstRooms.future.timeout(const Duration(seconds: 30));
        await previous
            .watchTimeline(
              roomId: room,
              subscriptionId: 1,
              eventId: r'$scale000000100',
            )
            .first
            .timeout(const Duration(seconds: 30));
        await previous.closeTimeline(subscriptionId: 1);
        final ready = await previous
            .searchCachedMessages('year0-unique', roomId: room)
            .firstWhere((page) => page.complete);
        if (ready.results.length != 1) {
          throw StateError('The first session could not search.');
        }
      } finally {
        await watcher.cancel();
        await previous.shutdown();
        previous.dispose();
      }
    }
    final restoreTimer = Stopwatch()..start();
    session = await restore();
    restoreTimer.stop();
    if (idle) {
      final ready = Completer<void>();
      rooms = session.watchRooms().listen(
        (_) {
          if (!ready.isCompleted) ready.complete();
        },
        onError: (Object error) {
          if (!ready.isCompleted) ready.completeError(error);
        },
      );
      await ready.future.timeout(const Duration(seconds: 30));
      await Future<void>.delayed(const Duration(seconds: 4));
    }
    final samples = <String, List<int>>{}, targets = <int>[];
    var subscription = 0;
    for (var round = 0; round < 20; round++) {
      final year = round % 5;
      for (final query in [
        'commonneedle',
        'sparsepattern',
        'nomatch-uniquetext',
        'year$year-unique',
      ]) {
        final oldestFirst = query == 'commonneedle' && round.isOdd;
        final timer = Stopwatch()..start();
        final page = await session
            .searchCachedMessages(query, roomId: room, oldestFirst: oldestFirst)
            .firstWhere((p) => p.complete)
            .timeout(const Duration(seconds: 30));
        final ms = timer.elapsedMilliseconds;
        final expected = query == 'commonneedle'
            ? 100
            : query == 'sparsepattern'
            ? 37
            : query == 'nomatch-uniquetext'
            ? 0
            : 1;
        if (page.invalidated || page.results.length != expected) {
          throw StateError('Unexpected search results ($query).');
        }
        if (oldestFirst && page.results.first.eventId != r'$scale000000000') {
          throw StateError(
            'The oldest page did not begin at the start of the corpus.',
          );
        }
        samples
            .putIfAbsent(
              query.startsWith('year')
                  ? 'unique'
                  : oldestFirst
                  ? 'oldestCommon'
                  : query,
              () => [],
            )
            .add(ms);
        if (query.startsWith('year') && round < 5) {
          final hit = page.results.single;
          final expectedId =
              '\$scale${(year * 73050 + 100).toString().padLeft(9, '0')}';
          if (hit.eventId != expectedId) {
            throw StateError('Search returned a different event.');
          }
          timer.reset();
          final update = await session
              .watchTimeline(
                roomId: hit.roomId,
                subscriptionId: ++subscription,
                eventId: hit.eventId,
                threadRootId: hit.threadRoot,
              )
              .first
              .timeout(const Duration(seconds: 30));
          if (!update.messages.any(
            (m) => m.eventId == expectedId && m.body.contains(query),
          )) {
            throw StateError(
              'Focused context did not contain the search result.',
            );
          }
          targets.add(timer.elapsedMilliseconds);
          await session.closeTimeline(subscriptionId: subscription);
        }
      }
    }
    if (contextRequests != 0) {
      throw StateError('A local result requested network history.');
    }
    stdout.writeln(
      jsonEncode({
        'syncOwnerIdleSeconds': idle ? 4 : 0,
        'reopenedInProcess': reopen,
        'restoreMs': restoreTimer.elapsedMilliseconds,
        'queryToDecodedFirstPageMs': samples,
        'fiveExactContextMs': targets,
        'networkHistoryRequests': contextRequests,
      }),
    );
  } finally {
    try {
      await rooms?.cancel();
      await session?.shutdown();
    } finally {
      session?.dispose();
      await server.close(force: true);
    }
  }
}

Future<void> _profileArchive(String path, String secret) async {
  final timer = Stopwatch()..start();
  final archive = await HistoryArchive.open(
    dataPath: path,
    storeSecret: secret,
    userId: '@me:test',
    deviceId: 'INDEX',
  );
  final openMs = timer.elapsedMilliseconds;
  final queryTimes = <int>[], contextTimes = <int>[], pageTimes = <int>[];
  try {
    for (var i = 0; i < 20; i++) {
      final year = i % 5;
      final query = 'year$year-unique';
      final expected =
          '\$scale${(year * 73050 + 100).toString().padLeft(9, '0')}';
      timer.reset();
      final page = await archive.search(query).firstWhere((p) => p.complete);
      queryTimes.add(timer.elapsedMilliseconds);
      final hit = page.results.single;
      if (hit.eventId != expected) throw StateError('Unexpected yearly match.');
      timer.reset();
      final rows = await archive.context(
        hit.roomId,
        hit.eventId,
        threadRoot: hit.threadRoot,
      );
      contextTimes.add(timer.elapsedMilliseconds);
      if (rows.length < 2 ||
          !rows.any((m) => m.eventId == expected && m.body.contains(query))) {
        throw StateError('Missing archive target or neighboring messages.');
      }
    }
    final pages = StreamIterator(
      archive.search('commonneedle', oldestFirst: true),
    );
    try {
      final seen = <String>{};
      for (var pageNumber = 0; pageNumber < 3; pageNumber++) {
        timer.reset();
        do {
          if (!await pages.moveNext()) {
            throw StateError('Search closed before the requested page.');
          }
        } while (!pages.current.complete);
        pageTimes.add(timer.elapsedMilliseconds);
        final page = pages.current;
        if (!page.limited ||
            page.page != pageNumber ||
            page.results.length != 100 ||
            !page.results.every((match) => seen.add(match.eventId))) {
          throw StateError('Missing or duplicate archive page results.');
        }
        for (var i = 0; i < page.results.length; i++) {
          final event =
              '\$scale${(100 * pageNumber + i).toString().padLeft(9, '0')}';
          if (page.results[i].eventId != event) {
            throw StateError('Oldest-first cursor skipped an event.');
          }
        }
        if (pageNumber < 2) await archive.nextPage(page.searchId);
      }
    } finally {
      await pages.cancel();
    }
    stdout.writeln(
      jsonEncode({
        'archiveOpenMs': openMs,
        'queryToDecodedYearlyMatchMs': queryTimes,
        'exactContextMs': contextTimes,
        'three100ResultPagesMs': pageTimes,
      }),
    );
  } finally {
    archive.dispose();
  }
}
