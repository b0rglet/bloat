import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

Future<void> main() async {
  final config = await readProbeConfiguration();
  final accounts = (config['accounts'] as List).cast<Map>();
  final room = config['room'] as String,
      event = config['event'] as String,
      query = config['query'] as String;
  try {
    for (final a in accounts) {
      if (config['server'] case final String server) {
        final live = await ChatSession.restore(
          homeserver: server,
          sessionJson: a['session'],
          dataPath: a['path'],
          storeSecret: a['key'],
        );
        try {
          final hits = await live
              .searchCachedMessages(query, roomId: room)
              .firstWhere((p) => p.complete);
          if (hits.results.single.eventId != event) {
            throw StateError('live target');
          }
          final reply = config['threadQuery'] as String;
          final matching = await live
              .searchCachedMessages(reply, roomId: room, threadRoot: event)
              .firstWhere((p) => p.complete);
          final unrelated = await live
              .searchCachedMessages(reply, roomId: room, threadRoot: r'$other')
              .firstWhere((p) => p.complete);
          if (matching.results.single.eventId != config['threadEvent'] ||
              matching.results.single.threadRoot != event ||
              unrelated.results.isNotEmpty) {
            throw StateError('live thread search');
          }
          await live.logout();
        } finally {
          live.dispose();
        }
      } else {
        final reader = await HistoryArchive.open(
          dataPath: a['path'],
          storeSecret: a['key'],
          userId: a['user'],
          deviceId: a['device'],
        );
        try {
          final cancelled = reader.search(query).listen((_) {});
          await cancelled.cancel();
          final hits = await reader.search(query).firstWhere((p) => p.complete);
          final selected = hits.results.single;
          if (selected.roomId != room || selected.eventId != event) {
            throw StateError('archive target');
          }
          final context = await reader.context(
            room,
            event,
            threadRoot: selected.threadRoot,
          );
          if (!context.any((m) => m.eventId == event && m.body == query) ||
              !context.any((m) => m.body == config['neighbor']) ||
              context.any((m) => m.eventId == config['threadEvent'])) {
            throw StateError('main context');
          }
          for (final obsolete in (config['obsolete'] as List).cast<String>()) {
            final hidden = await reader
                .search(obsolete)
                .firstWhere((p) => p.complete);
            if (hidden.results.isNotEmpty ||
                context.any((m) => m.body.contains(obsolete))) {
              throw StateError('obsolete content');
            }
          }
          final thread = await reader
              .search(config['threadQuery'] as String, roomId: room)
              .firstWhere((p) => p.complete);
          final child = thread.results.single;
          if (child.eventId != config['threadEvent'] ||
              child.threadRoot != event) {
            throw StateError('thread target');
          }
          final replies = await reader.context(
            room,
            child.eventId,
            threadRoot: child.threadRoot,
          );
          if (!replies.any(
                (m) =>
                    m.eventId == child.eventId &&
                    m.body == config['threadQuery'],
              ) ||
              replies.any((m) => m.threadRoot != event && m.eventId != event)) {
            throw StateError('thread context');
          }
        } finally {
          reader.dispose();
        }
      }
    }
    if (!config.containsKey('server')) {
      final a = accounts.first, b = accounts.last;
      try {
        final wrong = await HistoryArchive.open(
          dataPath: a['path'],
          storeSecret: a['key'],
          userId: b['user'],
          deviceId: b['device'],
        );
        wrong.dispose();
        throw StateError('archive owner mismatch');
      } on CoreError catch (error) {
        if (error.kind != CoreErrorKind.storage) rethrow;
      }
      await Isolate.run(() async {
        final reader = await HistoryArchive.open(
          dataPath: a['path'],
          storeSecret: a['key'],
          userId: a['user'],
          deviceId: a['device'],
        );
        await reader.search(query).firstWhere((page) => page.complete);
        // The exiting isolate relinquishes the remaining native handle.
      });
    }
    writeProbeRecord('archiveProbe', {'passed': true});
  } catch (error) {
    writeProbeRecord('archiveProbe', {
      'passed': false,
      'category': probeErrorCategory(error),
      if (error is StateError &&
          const {
            'live target',
            'live thread search',
            'archive target',
            'main context',
            'obsolete content',
            'thread target',
            'thread context',
            'archive owner mismatch',
          }.contains(error.message))
        'detail': error.message,
    });
    exitCode = 1;
  }
}
