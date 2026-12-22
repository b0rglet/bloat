/// Independent Go homeserver coverage, including its explicit thread limitation.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'matrix_fixture.dart';
import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';
import 'lib/reaction_delivery.dart';
import 'dendrite_fixture.dart';
import 'lib/matrix_probe.dart';

void main() => matrixTests({
  'DendriteTests.test_one_like_even_after_lost_ack_and_stale_sync': (c) =>
      checkReactionDelivery(c, seedDuplicate: true),
  'DendriteTests.test_encryption_recovery_media_queue_search_and_cold_restore': (c) async {
    Future<dynamic> readMarker() async {
      final session = jsonDecode(c.aliceRecord['session'] as String)['session'];
      final path =
          '/_matrix/client/v3/user/${Uri.encodeComponent(session['user_id'] as String)}/rooms/${Uri.encodeComponent(c.room)}/account_data/m.fully_read';
      return (await matrixRequest(
        c.server.url,
        path,
        token: session['access_token'] as String,
      ))['event_id'];
    }

    final versions = await matrixRequest(
      c.server.url,
      '/_matrix/client/versions',
    );
    expect(versions['versions'], contains('v1.0'));
    stdout.writeln(
      'Dendrite advertised client versions: ${(versions['versions'] as List).join(', ')}',
    );
    final recovery = await c.a('enable_recovery');
    await c.b('send', {'room': c.room, 'body': 'Dendrite exact cached target'});
    final target = await c.waitMessage(c.alice, 'Dendrite exact cached target');
    await c.a('read', {'room': c.room, 'event': target['event']});
    await eventually(() async => await readMarker() == target['event']);
    final payload = List.generate(256 * 1024, (i) => i % 256);
    await c.proxy.setOnline(false);
    await eventually(
      () async => (await c.a('state'))['state'] == 'Reconnecting',
    );
    await c.a('attachment', {
      'room': c.room,
      'name': 'Dendrite offline file.bin',
      'mime': 'application/octet-stream',
      'bytes': payload,
    });
    await c.a('send', {
      'room': c.room,
      'body': 'Dendrite queued encrypted text',
    });
    await c.proxy.setOnline(true);
    await c.waitMessage(c.bob, 'Dendrite queued encrypted text');
    await c.assertOnce(c.bob, 'Dendrite queued encrypted text');
    final media = await c.waitMessage(c.bob, 'Dendrite offline file.bin');
    expect(media['attachment']['encrypted'], isTrue);
    expect(
      await c.b('download', {'room': c.room, 'row': media['id']}),
      payload,
    );
    await c.assertOnce(c.bob, 'Dendrite offline file.bin');
    final matches =
        (await c.a('search_cache', {
              'room': c.room,
              'query': 'Dendrite exact cached target',
            }))['results']
            as List;
    expect(matches.map((m) => m['event']).toList(), [target['event']]);
    await c.a('open', {'room': c.room, 'event': target['event']});
    expect(
      (await c.waitMessage(c.alice, target['body'] as String))['event'],
      target['event'],
    );
    expect(await readMarker(), target['event']);
    final session = jsonDecode(
      (await c.a('record'))['session'] as String,
    )['session'];
    try {
      await matrixRequest(
        c.server.url,
        '/_matrix/client/v1/rooms/${Uri.encodeComponent(c.room)}/threads',
        token: session['access_token'] as String,
      );
      fail('Recheck the expected thread-directory capability limit.');
    } on MatrixHttpException catch (error) {
      expect(error.body['errcode'], 'M_UNRECOGNIZED');
      stdout.writeln(
        'Dendrite thread directory: HTTP ${error.statusCode} M_UNRECOGNIZED',
      );
    }
    await c.alice.close();
    c.alice = await c.restoreAlice();
    await c.a('start_sync');
    await eventually(() async => (await c.a('state'))['state'] == 'Online');
    await c.a('open', {'room': c.room, 'event': target['event']});
    expect(
      (await c.waitMessage(c.alice, target['body'] as String))['event'],
      target['event'],
    );
    expect(await readMarker(), target['event']);
    await c.alice.close();
    await c.bob.close();
    await runJsonProbe(
      'tool/missing_key_probe.dart',
      {
        'server': c.server.url,
        'password': c.password,
        'room': c.room,
        'event': target['event'],
        'body': target['body'],
        'path': '${c.root.path}/fresh-recovery',
        'secret': fixtureSecret(32),
        'recovery': recovery,
        'unsupported_threads': true,
      },
      recordKey: 'bloat_missing_keys',
      timeout: const Duration(seconds: 180),
      onRecord: (report, _) {
        if (report['passed'] == true) {
          expect(report['unsupported_threads_classified'], isTrue);
        }
      },
    );
    stdout.writeln(
      'PASS Dendrite 0.15.2: classic encrypted sync, offline queue/media bytes, cached exact context, cold store and public-ABI backup recovery',
    );
  },
}, serverFactory: (directory) => LocalDendriteServer.create(directory));
