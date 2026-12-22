/// Cross-server regression for duplicate likes from a single account.
library;

import 'dart:convert';

import 'package:test/test.dart';

import '../matrix_fixture.dart';
import 'matrix_case.dart';
import 'matrix_worker.dart';

Future<void> checkReactionDelivery(
  MatrixCase c, {
  bool seedDuplicate = false,
}) async {
  final base = '/_matrix/client/v3/rooms/${Uri.encodeComponent(c.room)}';
  final session = jsonDecode(c.aliceRecord['session'] as String)['session'];
  // Count actual stored events. Two SDKs can agree on a count of one
  // while both have grouped duplicate annotations by sender.
  Future<int> storedLikes(String event) async {
    final page = await matrixRequest(
      c.server.url,
      '$base/messages?dir=b&limit=100',
      token: session['access_token'] as String,
    );
    return (page['chunk'] as List).where((e) {
      final relation = e['content']['m.relates_to'];
      return e['type'] == 'm.reaction' &&
          e['sender'] == session['user_id'] &&
          relation?['event_id'] == event &&
          relation?['rel_type'] == 'm.annotation' &&
          relation?['key'] == '👍';
    }).length;
  }

  Future<void> like(Map<String, dynamic> row) =>
      c.a('react', {'room': c.room, 'row': row['id'], 'key': '👍'});
  Future<void> drained() => eventually(
    () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
  );

  final first = await c.waitMessage(c.alice, 'Encrypted baseline');
  await like(first);
  await drained();
  expect(c.proxy.reactionTransactions, hasLength(1));
  expect(await storedLikes(first['event']), 1);

  await c.b('send', {'room': c.room, 'body': 'Lost acknowledgement'});
  final next = await c.waitMessage(c.alice, 'Lost acknowledgement');
  c.proxy.holdNextSend = true;
  await like(next);
  await c.proxy.acceptedSend.wait(timeout: const Duration(seconds: 30));
  expect(c.proxy.reactionTransactions, hasLength(2));
  await c.alice.kill();
  c.proxy.releaseSend.set();
  c.alice = await c.restoreAlice();
  await c.a('start_sync');
  await c.a('open', {'room': c.room});
  await drained();

  // A replay after a lost response must reuse the committed reaction.
  expect(c.proxy.reactionTransactions, hasLength(2));
  expect(await storedLikes(first['event']), 1);
  expect(await storedLikes(next['event']), 1);

  // While Bloat is offline, another client on the same account reacts.
  // Bloat sees an unselected button. A single press must not add a copy.
  await c.b('send', {'room': c.room, 'body': 'Stale reaction state'});
  final stale = await c.waitMessage(c.alice, 'Stale reaction state');
  final id = stale['event'] as String;
  Future<void> seed(String transaction) async {
    await matrixRequest(
      c.server.url,
      '$base/send/m.reaction/$transaction',
      token: session['access_token'] as String,
      method: 'PUT',
      body: {
        'm.relates_to': {
          'event_id': id,
          'rel_type': 'm.annotation',
          'key': '👍',
        },
      },
    );
  }

  await c.proxy.setOnline(false);
  await seed('other-client');
  expect(
    (await c.waitMessage(c.alice, 'Stale reaction state'))['reactions'],
    isEmpty,
  );
  await like(stale);
  await c.proxy.setOnline(true);
  await drained();
  expect(c.proxy.reactionTransactions, hasLength(2));
  expect(await storedLikes(id), 1);

  // Dendrite permits duplicate annotations. Keep a second person's like
  // on the message to check the scope of the explicit removal.
  if (seedDuplicate) await seed('older-duplicate');
  final peer = await c.waitMessage(c.bob, 'Stale reaction state');
  await c.b('react', {'room': c.room, 'row': peer['id'], 'key': '👍'});
  await c.b('send', {'room': c.room, 'body': 'Sync after reactions'});
  await c.waitMessage(c.alice, 'Sync after reactions');
  expect(await storedLikes(id), seedDuplicate ? 2 : 1);
  final selected = await c.waitMessage(c.alice, 'Stale reaction state');
  final chip = (selected['reactions'] as List).single;
  expect(chip['selected'], isTrue);
  expect(chip['count'], 2);
  await like(selected);
  await drained();
  await eventually(
    () async => await storedLikes(id) == 0,
    description: 'all copies of the account’s like removed',
  );
  final remaining = await c.waitMessage(c.alice, 'Stale reaction state');
  final other = (remaining['reactions'] as List).single;
  expect(other['selected'], isFalse);
  expect(other['count'], 1);
  expect(c.proxy.reactionTransactions, hasLength(2));

  // A redacted reaction must not suppress an intentional new like.
  await like(remaining);
  await drained();
  expect(c.proxy.reactionTransactions, hasLength(3));
  expect(await storedLikes(id), 1);
}
