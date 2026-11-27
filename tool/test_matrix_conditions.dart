/// Real encrypted workloads with larger accounts and controlled WAN failures.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';
import 'matrix_fixture.dart';
import 'live_history_audit.dart';
import 'lib/matrix_probe.dart';

final realisticConditionsCases = <String, MatrixTest>{
  'RealisticConditionsTests.test_fifty_encrypted_rooms_switch_without_losing_history':
      (c) async {
        final rooms = <String>[];
        // The primary Rust fixture has no Synapse per-user ten-second join limiter.
        for (var index = 0; index < 49; index++) {
          final room = await c.b('create_room', {
            'name': 'Account-size fixture $index',
            'invite': '@alice:bloat.local',
          }) as String;
          await c.a('join', {'room': room});
          rooms.add(room);
        }
        await eventually(
          () async =>
              ((await c.a('state'))['rooms'] as List? ?? []).length >= 50,
          timeout: const Duration(seconds: 120),
          description: '50 encrypted room summaries',
        );
        for (final index in [48, 0, 24, 48]) {
          final room = rooms[index];
          await c.a('open', {'room': room});
          await c.b('open', {'room': room});
          if (index != 48 ||
              !(await c.rows(
                c.alice,
                roomId: room,
              )).any((m) => m['body'] == 'Large-account cached fixture')) {
            await c.b('send', {
              'room': room,
              'body': 'Large-account cached fixture',
            });
          }
          await eventually(
            () async => (await c.rows(
              c.alice,
              roomId: room,
            )).any((m) => m['body'] == 'Large-account cached fixture'),
            timeout: const Duration(seconds: 60),
          );
          expect(
            ((await c.a('state'))['rooms'] as List).every(
              (r) => r['encrypted'] == true,
            ),
            isTrue,
          );
        }
      },
  'RealisticConditionsTests.test_wan_delay_mixed_media_and_offline_queue_remain_correct':
      (c) async {
        c.proxy.latencySeconds = .25;
        for (var index = 0; index < 8; index++) {
          await c.a('send', {'room': c.room, 'body': 'Delayed text $index'});
        }
        final payload = List.generate(256 * 1024, (i) => i % 256);
        await c.a('attachment', {
          'room': c.room,
          'name': 'WAN fixture.bin',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final media = await eventually(
          () async => (await c.rows(c.bob))
              .where(
                (m) =>
                    m['body'] == 'WAN fixture.bin' && m['attachment'] != null,
              )
              .firstOrNull,
          timeout: const Duration(seconds: 90),
        );
        expect(media!['attachment']['encrypted'], isTrue);
        expect(
          await c.b('download', {'room': c.room, 'row': media['id']}),
          payload,
        );
        final image = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
        );
        await c.a('attachment', {
          'room': c.room,
          'name': 'WAN fixture.png',
          'mime': 'image/png',
          'bytes': image,
        });
        final picture = await eventually(
          () async => (await c.rows(c.bob))
              .where(
                (m) =>
                    m['body'] == 'WAN fixture.png' && m['attachment'] != null,
              )
              .firstOrNull,
          timeout: const Duration(seconds: 90),
        );
        expect(picture!['attachment']['encrypted'], isTrue);
        expect(picture['attachment']['image'], isTrue);
        expect(
          await c.b('download', {'room': c.room, 'row': picture['id']}),
          image,
        );
        for (var index = 0; index < 8; index++) {
          await c.waitMessage(c.bob, 'Delayed text $index');
          await c.assertOnce(c.bob, 'Delayed text $index');
        }
        await c.proxy.setOnline(false);
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.a('send', {
          'room': c.room,
          'body': 'Queued on the delayed connection',
        });
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isNotEmpty,
        );
        await c.proxy.setOnline(true);
        await c.waitMessage(c.bob, 'Queued on the delayed connection');
        await c.assertOnce(c.bob, 'Queued on the delayed connection');
      },
  'RealisticConditionsTests.test_sustained_encrypted_media_and_network_switch_recovery': (c) async {
    final limit =
        int.tryParse(
          Platform.environment['BLOAT_CONDITIONS_SYNC_LIMIT'] ?? '0',
        ) ??
        0;
    c.proxy.syncTimelineLimit = limit == 0 ? null : limit;
    if (limit != 0) {
      await c.proxy.setOnline(false);
      await eventually(
        () async => (await c.a('state'))['state'] == 'Reconnecting',
      );
    }
    final payload = List.generate(1024 * 1024, (i) => i % 256),
        expected = <String>[];
    for (var index = 0; index < 8; index++) {
      final name = 'Sustained media $index.bin';
      expected.add(name);
      await c.a('attachment', {
        'room': c.room,
        'name': name,
        'mime': 'application/octet-stream',
        'bytes': payload,
      });
      await c.b('send', {'room': c.room, 'body': 'Media traffic text $index'});
    }
    if (limit != 0) await c.proxy.setOnline(true);
    for (final name in expected) {
      final media = await eventually(
        () async =>
            (await c.rows(c.bob))
                .where((m) => m['body'] == name && m['attachment'] != null)
                .firstOrNull,
        timeout: const Duration(seconds: 90),
      );
      expect(media!['attachment']['encrypted'], isTrue);
      expect(
        await c.b('download', {'room': c.room, 'row': media['id']}),
        payload,
      );
    }
    await c.proxy.setOnline(false);
    await eventually(
      () async => (await c.a('state'))['state'] == 'Reconnecting',
    );
    for (var index = 0; index < 3; index++) {
      await c.a('attachment', {
        'room': c.room,
        'name': 'Offline media $index.bin',
        'mime': 'application/octet-stream',
        'bytes': payload,
      });
    }
    await c.a('send', {
      'room': c.room,
      'body': 'Text after media while offline',
    });
    c.proxy.latencySeconds = .1;
    c.proxy.syncTimelineLimit = limit == 0 ? null : limit;
    await c.proxy.setOnline(true);
    for (var index = 0; index < 3; index++) {
      final name = 'Offline media $index.bin';
      final media = await eventually(
        () async =>
            (await c.rows(c.bob))
                .where((m) => m['body'] == name && m['attachment'] != null)
                .firstOrNull,
        timeout: const Duration(seconds: 90),
      );
      expect(
        await c.b('download', {'room': c.room, 'row': media!['id']}),
        payload,
      );
      expect((await c.rows(c.bob)).where((m) => m['body'] == name).length, 1);
    }
    await c.waitMessage(c.bob, 'Text after media while offline');
    await c.assertOnce(c.bob, 'Text after media while offline');
    final required = {for (var i = 0; i < 8; i++) 'Media traffic text $i'};
    var visible = (await c.rows(c.alice)).map((m) => m['body']).toSet();
    if (limit != 0) {
      expect(c.proxy.limitedSyncBatches, greaterThan(0));
      expect(
        required.difference(visible),
        isNotEmpty,
        reason: 'Controlled sync must omit an older message before backfill.',
      );
    }
    final expectedEvents = await eventually(() async {
      final found = <String, String>{
        for (final row in await c.rows(c.bob))
          if (row['event'] != null &&
              row['status'] == 'Sent' &&
              required.contains(row['body']))
            row['event'] as String: row['body'] as String,
      };
      return found.length == required.length ? found : null;
    });
    try {
      stdout.writeln(
        'Strict live history audit: ${jsonEncode(await requireLiveEvents(c.alice, c.room, expectedEvents!))}',
      );
    } on WorkerFailure {
      stdout.writeln(
        'SDK projection diagnostic: ${jsonEncode(await c.a('debug_live_projection', {'room': c.room, 'events': expectedEvents!.keys.toList()}))}',
      );
      rethrow;
    }
    for (var page = 0; page < 20; page++) {
      if (required.difference(visible).isEmpty) break;
      await c.a('paginate');
      visible = (await c.rows(c.alice)).map((m) => m['body']).toSet();
    }
    if (required.difference(visible).isNotEmpty) {
      final rows = await c.rows(c.alice),
          cache = await c.a('search_cache', {
            'room': c.room,
            'query': 'Media traffic text',
          }),
          peer = await c.rows(c.bob);
      final peerEvents = {
        for (final m in peer)
          if (m['event'] != null) m['body']: m['event'],
      };
      final liveKinds = {
        for (final m in rows)
          if (m['event'] != null) m['event']: m['kind'],
      };
      stdout.writeln(
        jsonEncode({
          'missing_text_indexes': [
            for (var i = 0; i < 8; i++)
              if (!visible.contains('Media traffic text $i')) i,
          ],
          'limited_batches': c.proxy.limitedSyncBatches,
          'loaded_count': visible.length,
          'live_row_count': rows.length,
          'live_expected_kinds': [
            for (var i = 0; i < 8; i++)
              liveKinds[peerEvents['Media traffic text $i']] ?? 'absent',
          ],
          'cached_indexes': [
            for (var i = 0; i < 8; i++)
              if ((cache['results'] as List).any(
                (m) => m['body'] == 'Media traffic text $i',
              ))
                i,
          ],
          'sender_sent_indexes': [
            for (var i = 0; i < 8; i++)
              if (peer.any(
                (m) =>
                    m['body'] == 'Media traffic text $i' &&
                    m['status'] == 'Sent',
              ))
                i,
          ],
          'sender_queue': (await c.b('queue', {'room': c.room}) as List).length,
        }),
      );
    }
    final matches =
        (await c.a('search_cache', {
              'room': c.room,
              'query': 'Media traffic text',
            }))['results']
            as List;
    expect(matches.map((m) => m['body']).toSet(), required);
    expect(matches.length, required.length);
    for (final match in matches) {
      await c.a('open', {'room': c.room, 'event': match['event']});
      final actual = await c.waitMessage(c.alice, match['body'] as String);
      expect(actual['event'], match['event']);
      await c.assertOnce(c.alice, match['body'] as String);
    }
    await c.a('open', {'room': c.room});
    await c.waitMessage(c.alice, 'Text after media while offline');
  },
  'RealisticConditionsTests.test_missing_keys_recover_in_place_through_the_manual_abi': (c) async {
    // Keep more encrypted history than a single initial sync page.
    for (var index = 0; index < 40; index++) {
      await c.b('send', {'room': c.room, 'body': 'Recovery history $index'});
    }
    const body = 'Late recovery fixture';
    await c.b('send', {'room': c.room, 'body': body});
    final target = await c.waitMessage(c.alice, body);
    final recovery = await c.a('enable_recovery');
    // Recovery setup starts SDK-owned uploads asynchronously. The fresh device
    // below can only recover this event after its exact room key is backed up.
    final savedSession =
        jsonDecode(c.aliceRecord['session'] as String)['session'] as Map;
    final token = savedSession['access_token'] as String;
    final encryptedTarget = await matrixRequest(
      c.server.url,
      '/_matrix/client/v3/rooms/${Uri.encodeComponent(c.room)}/event/${Uri.encodeComponent(target['event'] as String)}',
      token: token,
    );
    final backup = await matrixRequest(
      c.server.url,
      '/_matrix/client/v3/room_keys/version',
      token: token,
    );
    await eventually(() async {
      try {
        final backedUp = await matrixRequest(
          c.server.url,
          '/_matrix/client/v3/room_keys/keys/${Uri.encodeComponent(c.room)}/${Uri.encodeComponent(encryptedTarget['content']['session_id'] as String)}?version=${Uri.encodeQueryComponent(backup['version'] as String)}',
          token: token,
        );
        return backedUp['session_data'] is Map;
      } on MatrixHttpException catch (error) {
        if (error.statusCode != HttpStatus.notFound) rethrow;
        return false;
      }
    }, description: 'target room key in the disposable server backup');
    await c.alice.close();
    await c.bob.close();
    stdout.writeln(
      'Late recovery fixture: exact target room key backed up before source close.',
    );
    await runJsonProbe(
      'tool/missing_key_probe.dart',
      {
        'server': c.server.url,
        'password': c.password,
        'room': c.room,
        'event': target['event'],
        'body': body,
        'path': '${c.root.path}/fresh-late-keys',
        'check_unreads': true,
        'secret': fixtureSecret(32),
        'recovery': recovery,
      },
      recordKey: 'bloat_missing_keys',
      timeout: const Duration(seconds: 180),
      onRecord: (report, input) {
        if (report['passed'] == true) {
          expect(report['initially_missing_keys'], isTrue);
          expect(report['same_row'], isTrue);
          expect(report['same_event'], isTrue);
          expect(report['recovered_receipt_stable'], isTrue);
        }
      },
    );
  },
};
void main() => matrixTests(realisticConditionsCases);
