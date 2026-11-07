/// Reproduce partial live windows using real server-generated sync limits.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'live_history_audit.dart';
import 'matrix_fixture.dart';
import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';

void main() => matrixTests({
  'LimitedHistoryTests.test_limited_reconnect_search_context_and_cold_restore': (c) async {
    final session = jsonDecode(c.aliceRecord['session'] as String)['session'];
    Future<String> marker() async =>
        (await matrixRequest(
              c.server.url,
              '/_matrix/client/v3/user/${Uri.encodeComponent(session['user_id'] as String)}/rooms/${Uri.encodeComponent(c.room)}/account_data/m.fully_read',
              token: session['access_token'] as String,
            ))['event_id']
            as String;
    final baseline = await c.waitMessage(c.alice, 'Encrypted baseline');
    await c.a('read', {'room': c.room, 'event': baseline['event']});
    await eventually(() async => await marker() == baseline['event']);
    await c.b('send', {'room': c.room, 'body': 'Searchable before the gap'});
    final before = await c.waitMessage(c.alice, 'Searchable before the gap');
    await c.proxy.setOnline(false);
    await eventually(
      () async => (await c.a('state'))['state'] == 'Reconnecting',
    );
    await c.bob.call(
      'seed',
      args: {'room': c.room, 'count': 48},
      timeout: const Duration(seconds: 180),
    );
    final target = await c.waitMessage(c.bob, 'Navigation fixture 17');
    await c.a('send', {'room': c.room, 'body': 'Queued through limited sync'});
    c.proxy.syncTimelineLimit = 3;
    await c.proxy.setOnline(true);
    await c.waitMessage(c.alice, 'Navigation fixture 47');
    await c.waitMessage(c.bob, 'Queued through limited sync');
    await c.assertOnce(c.bob, 'Queued through limited sync');
    expect(c.proxy.filteredSyncRequests, greaterThan(0));
    expect(c.proxy.limitedSyncBatches, greaterThan(0));
    final visible = await c.rows(c.alice);
    expect(
      visible.any((m) => m['event'] == target['event']),
      false,
      reason: 'The controlled live snapshot must omit the older target.',
    );
    final cachedBefore = await c.a('search_cache', {
      'room': c.room,
      'query': 'Searchable before the gap',
    });
    expect(
      (cachedBefore['results'] as List).any(
        (m) => m['event'] == before['event'],
      ),
      true,
    );
    expect(
      (await c.a('search_cache', {
        'room': c.room,
        'query': 'Navigation fixture 17',
      }))['results'],
      isEmpty,
    );
    final expected = <String, String>{
      for (final m in await c.rows(c.bob))
        if (m['event'] != null &&
            (m['body'] as String).startsWith('Navigation fixture '))
          m['event'] as String: m['body'] as String,
    };
    expect(expected.length, 48);
    final audit = await requireLiveEvents(c.alice, c.room, expected);
    stdout.writeln('Strict limited live audit: ${jsonEncode(audit)}');
    final matches =
        (await c.a('search_cache', {
              'room': c.room,
              'query': 'Navigation fixture 17',
            }))['results']
            as List;
    expect(
      matches
          .where((m) => m['body'] == 'Navigation fixture 17')
          .map((m) => m['event'])
          .toList(),
      [target['event']],
    );
    await c.a('open', {'room': c.room, 'event': target['event']});
    expect(
      (await c.waitMessage(c.alice, 'Navigation fixture 17'))['event'],
      target['event'],
    );
    expect(
      await marker(),
      baseline['event'],
      reason: 'Search/context must not move read state.',
    );
    await c.alice.close();
    c.alice = await c.restoreAlice();
    await c.a('start_sync');
    await eventually(() async => (await c.a('state'))['state'] == 'Online');
    await c.a('open', {'room': c.room, 'event': target['event']});
    expect(
      (await c.waitMessage(c.alice, 'Navigation fixture 17'))['event'],
      target['event'],
    );
    expect(await marker(), baseline['event']);
  },
});
