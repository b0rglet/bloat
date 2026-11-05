/// Strict live projections: no search/context read may heal the audited view.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'matrix_process_tests.dart';

List<Map<String, dynamic>> projection(
  List<dynamic> rows,
  Map<String, String> expected,
) {
  final byEvent = {
    for (final row in rows)
      if (row['event'] != null) row['event']: row,
  };
  return expected.entries.indexed.map((pair) {
    final (index, entry) = pair;
    final row = byEvent[entry.key];
    return <String, dynamic>{
      'index': index,
      'event_hash': sha256
          .convert(utf8.encode(entry.key))
          .toString()
          .substring(0, 16),
      'kind': row?['kind'] ?? 'absent',
      'status': row?['status'],
      'occurrences': rows.where((r) => r['event'] == entry.key).length,
      'body_matches': row?['body'] == entry.value,
    };
  }).toList();
}

Future<Map<String, dynamic>> requireLiveEvents(
  Worker worker,
  String room,
  Map<String, String> expected, {
  int maxPages = 20,
  Duration settle = const Duration(seconds: 15),
}) async {
  Future<List<Map<String, dynamic>>> current() async => projection(
    await worker.call('messages', args: {'room': room}) as List,
    expected,
  );
  bool complete(List<Map<String, dynamic>> rows) => rows.every(
    (r) =>
        r['body_matches'] == true &&
        r['kind'] == 'Text' &&
        r['occurrences'] == 1,
  );
  var states = await current();
  final initial = states;
  var pages = 0, reachedStart = false;
  for (var page = 0; page < maxPages; page++) {
    if (complete(states)) break;
    reachedStart = await worker.call('paginate') as bool;
    pages++;
    states = await current();
    if (reachedStart) break;
  }
  final watch = Stopwatch()..start();
  while (!complete(states)) {
    if (watch.elapsed >= settle) {
      throw WorkerFailure(
        'Live projection failed after SDK backfill: ${jsonEncode({'pages': pages, 'reached_start': reachedStart, 'initial': initial, 'final': states})}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    states = await current();
  }
  return {
    'expected': expected.length,
    'pages': pages,
    'reached_start': reachedStart,
    'initial_absent': initial.where((r) => r['kind'] == 'absent').length,
    'initial_missing_keys': initial
        .where((r) => r['kind'] == 'MissingKeys')
        .length,
  };
}
