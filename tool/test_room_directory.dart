/// Real encrypted room management, permission guards and explicit mentions.
library;

import 'package:test/test.dart';

import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';

void main() => matrixTests({
  'RoomDirectoryTests.test_private_room_creation_invitation_metadata_and_permission_guards':
      (c) async {
        final room =
            (await c.a('create_private', {
                  'name': 'Private study',
                  'topic': 'Initial topic',
                }))['room']
                as String;
        final info = await eventually(() async {
          try {
            return await c.a('directory', {'room': room});
          } on WorkerFailure catch (error) {
            if (error.message.contains('permissions are not available yet')) {
              return null;
            }
            rethrow;
          }
        });
        expect(info['encrypted'], true);
        expect(info['name_edit'], true);
        expect(info['invite'], true);
        expect(info['topic'], 'Initial topic');
        final bobId = '@bob:${c.server.name}';
        await c.a('invite_member', {'room': room, 'user': bobId});
        await eventually(
          () async =>
              ((await c.a('directory', {'room': room}))['members'] as List).any(
                (m) => m['id'] == bobId && m['membership'] == 'invite',
              ),
        );
        await c.b('join_room', {'target': room});
        await eventually(
          () async => (await c.a('directory', {'room': room}))['total'] == 2,
        );
        await c.a('room_name', {'room': room, 'value': 'Renamed study'});
        await c.a('room_topic', {'room': room, 'value': 'Updated topic'});
        await eventually(() async {
          final d = await c.b('directory', {'room': room});
          return d['name'] == 'Renamed study' && d['topic'] == 'Updated topic';
        });
        final bobInfo = await c.b('directory', {'room': room});
        expect(bobInfo['name_edit'], false);
        expect(bobInfo['topic_edit'], false);
        for (final op in ['room_name', 'room_topic']) {
          await expectLater(
            c.b(op, {'room': room, 'value': 'Denied'}),
            throwsA(
              isA<WorkerFailure>().having(
                (e) => e.message,
                'message',
                contains('permission'),
              ),
            ),
          );
        }
        expect(
          (await c.a('directory', {'room': room, 'query': 'bob'}))['matched'],
          1,
        );
        expect(
          (await c.a('directory', {
            'room': room,
            'query': 'not-here',
          }))['matched'],
          0,
        );
        await c.a('open', {'room': room});
        await c.b('open', {'room': room});
        await c.a('send', {
          'room': room,
          'body': 'Encrypted created-room text',
        });
        await eventually(
          () async => (await c.rows(
            c.bob,
            roomId: room,
          )).any((m) => m['body'] == 'Encrypted created-room text'),
        );
      },
  'RoomDirectoryTests.test_explicit_mentions_survive_encryption_edit_reply_and_offline_queue':
      (c) async {
        final bobId = '@bob:${c.server.name}',
            body = 'Hello @bob:${c.server.name}';
        await c.a('send', {'room': c.room, 'body': body});
        final target = await c.waitMessage(c.alice, body);
        await c.waitMessage(c.bob, body);
        final mentions = await c.b('event_mentions', {
          'room': c.room,
          'event': target['event'],
        });
        expect(mentions['user_ids'], [bobId]);
        expect(mentions['room'] ?? false, false);
        await c.a('edit', {
          'room': c.room,
          'row': target['id'],
          'body': 'Edited $bobId',
        });
        await c.waitMessage(c.bob, 'Edited $bobId');
        await c.proxy.setOnline(false);
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.a('send', {'room': c.room, 'body': 'Offline $bobId'});
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isNotEmpty,
        );
        await c.proxy.setOnline(true);
        final received = await c.waitMessage(c.bob, 'Offline $bobId');
        await c.assertOnce(c.bob, 'Offline $bobId');
        expect(
          (await c.b('event_mentions', {
            'room': c.room,
            'event': received['event'],
          }))['user_ids'],
          [bobId],
        );
        await c.a('reply', {
          'room': c.room,
          'row': target['id'],
          'body': 'Reply mention $bobId',
        });
        final reply = await c.waitMessage(c.bob, 'Reply mention $bobId');
        expect(
          (await c.b('event_mentions', {
            'room': c.room,
            'event': reply['event'],
          }))['user_ids'],
          contains(bobId),
        );
        await c.a('open', {'room': c.room, 'root': target['event']});
        await c.b('open', {'room': c.room, 'root': target['event']});
        await c.a('thread_send', {
          'room': c.room,
          'root': target['event'],
          'body': 'Thread mention $bobId',
        });
        final thread = await c.waitMessage(c.bob, 'Thread mention $bobId');
        expect(thread['thread_root'], target['event']);
        expect(
          (await c.b('event_mentions', {
            'room': c.room,
            'event': thread['event'],
          }))['user_ids'],
          contains(bobId),
        );
      },
});
