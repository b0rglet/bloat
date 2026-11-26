/// Concurrent encrypted room/thread behavior through the real public Dart ABI.
library;

import 'dart:io';

import 'lib/tool_runtime.dart';
import 'lib/matrix_probe.dart';
import 'matrix_fixture.dart';
import 'lib/matrix_worker.dart';

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-thread-abi-', (fixture) async {
    final bob = fixture.clients.workers['bob']!, room = fixture.room;
    await bob.call(
      'send',
      args: {'room': room, 'body': 'Concurrent thread root'},
    );
    final event = await eventually(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .where(
            (m) => m['body'] == 'Concurrent thread root' && m['event'] != null,
          )
          .map((m) => m['event'])
          .firstOrNull,
    );
    var measuringPage = false, roomPages = 0, relationPages = 0;
    late FaultProxy proxy;
    proxy = await FaultProxy.create(
      fixture.server.url,
      controlSecret: fixtureSecret(32),
      onRequest: (kind) {
        if (measuringPage && kind == 'messages') roomPages++;
        if (measuringPage && kind == 'relations') relationPages++;
      },
      setupRoom: (request) async {
        switch (request['phase']) {
          case 'stage_uncached_thread_reply':
            proxy.holdSyncResponses = true;
            await bob.call('open', args: {'room': room});
            await bob.call(
              'send',
              args: {'room': room, 'body': 'Unrelated to the thread page'},
            );
            await bob.call('open', args: {'room': room, 'root': event});
            const body = 'Reply beyond local thread history';
            await bob.call(
              'thread_send',
              args: {'room': room, 'root': event, 'body': body},
            );
            final reply = await eventually(
              () async =>
                  (await bob.call('messages', args: {'room': room}) as List)
                      .where(
                        (row) => row['body'] == body && row['event'] != null,
                      )
                      .map((row) => row['event'])
                      .firstOrNull,
            );
            measuringPage = true;
            return {'event': reply};
          case 'release_thread_page':
            measuringPage = false;
            proxy.holdSyncResponses = false;
            proxy.releaseSync.set();
            return {'messages': roomPages, 'relations': relationPages};
          default:
            throw StateError('Unknown thread fixture phase.');
        }
      },
    );
    try {
      await runJsonProbe(
        'tool/thread_probe.dart',
        {
          'server': proxy.url,
          'password': fixture.password,
          'path': '${fixture.root.path}/dart',
          'secret': fixtureSecret(32),
          'room': room,
          'root': event,
          'recovery': fixture.clients.recovery['alice'],
          'control': proxy.controlSecret,
        },
        recordKey: 'bloat_threads',
        onRecord: (record, input) async {
          switch (record['stage']) {
            case 'long_name_history':
              proxy.redactedNameHistoryRoot = event as String;
              await bob.call(
                'send',
                args: {'room': room, 'body': 'Ready for long name history'},
              );
            case 'long_name_history_resolved':
              require(
                proxy.completedNameHistoryWalks > 0,
                'The name resolver did not reach the real server page.',
              );
              proxy.redactedNameHistoryRoot = null;
            case 'unopened_thread':
              await bob.call('open', args: {'room': room, 'root': event});
              await bob.call(
                'thread_send',
                args: {
                  'room': room,
                  'root': event,
                  'body': 'Before opening the thread',
                },
              );
              await bob.call('open', args: {'room': room});
            case 'watching':
              await bob.call(
                'send',
                args: {'room': room, 'body': 'Concurrent room message'},
              );
              await bob.call('open', args: {'room': room, 'root': event});
              await bob.call(
                'thread_send',
                args: {
                  'room': room,
                  'root': event,
                  'body': 'Concurrent peer reply',
                },
              );
              await bob.call('open', args: {'room': room});
            case 'thread_preview_edits':
              final root = await eventually(
                () async =>
                    (await bob.call('messages', args: {'room': room}) as List)
                        .where((m) => m['event'] == event)
                        .firstOrNull,
              );
              await bob.call(
                'edit',
                args: {
                  'room': room,
                  'row': root['id'],
                  'body': 'Concurrent thread root edited',
                },
              );
            case 'encrypted_thread_attachment':
              await bob.call('open', args: {'room': room, 'root': event});
              final media = await eventually(
                () async =>
                    (await bob.call('messages', args: {'room': room}) as List)
                        .where(
                          (m) =>
                              m['attachment']?['name'] == 'thread-proof.bin' &&
                              m['event'] != null,
                        )
                        .firstOrNull,
              );
              require(
                media['thread_root'] == event &&
                    media['attachment']['encrypted'] == true,
                'Thread attachment relationship/encryption changed.',
              );
              final bytes = await bob.call(
                'download',
                args: {'room': room, 'row': media['id']},
              ) as List;
              require(
                bytes.length == 256 * 1024 &&
                    bytes.indexed.every((v) => v.$2 == v.$1 % 256),
                'Thread attachment bytes changed.',
              );
              await bob.call('open', args: {'room': room});
            case 'long_thread_seed':
              await bob.call(
                'seed',
                args: {'room': room, 'root': event, 'count': 520},
                timeout: const Duration(seconds: 180),
              );
            case 'long_thread_history_passed':
              await bob.call('open', args: {'room': room, 'root': event});
              await bob.call(
                'thread_send',
                args: {
                  'room': room,
                  'root': event,
                  'body': 'Fresh unread peer reply',
                },
              );
              await eventually(
                () async =>
                    (await bob.call('messages', args: {'room': room}) as List)
                        .any(
                          (m) =>
                              m['body'] == 'Fresh unread peer reply' &&
                              m['event'] != null,
                        ),
              );
              await bob.call('open', args: {'room': room});
            case 'overview_seed':
              for (var index = 0; index < 52; index++) {
                final body = 'Overview root $index';
                await bob.call('send', args: {'room': room, 'body': body});
                final root = await eventually(
                  () async =>
                      (await bob.call('messages', args: {'room': room}) as List)
                          .where((m) => m['body'] == body && m['event'] != null)
                          .map((m) => m['event'])
                          .firstOrNull,
                );
                await bob.call('open', args: {'room': room, 'root': root});
                await bob.call(
                  'thread_send',
                  args: {
                    'room': room,
                    'root': root,
                    'body': 'Overview reply $index',
                  },
                );
                await eventually(
                  () async =>
                      (await bob.call('messages', args: {'room': room}) as List)
                          .any(
                            (m) =>
                                m['body'] == 'Overview reply $index' &&
                                m['event'] != null,
                          ),
                );
                await bob.call('open', args: {'room': room});
              }
            case 'reject_thread_name':
              proxy.rejectNextMutation = true;
              await bob.call(
                'send',
                args: {'room': room, 'body': 'Ready for rejected thread name'},
              );
            case 'reject_thread_edit':
              proxy.rejectNextMutation = true;
              await bob.call(
                'send',
                args: {'room': room, 'body': 'Ready for rejected thread edit'},
              );
            case 'paused':
              await bob.call('open', args: {'room': room, 'root': event});
              for (var index = 0; index < 8; index++) {
                await bob.call(
                  'thread_send',
                  args: {
                    'room': room,
                    'root': event,
                    'body': 'Paused peer reply $index',
                  },
                );
              }
              await bob.call('open', args: {'room': room});
              await bob.call(
                'send',
                args: {
                  'room': room,
                  'body': 'Main stays live while thread paused',
                },
              );
          }
        },
      );
      await bob.call('open', args: {'room': room, 'root': event});
      for (final body in [
        'Quoted root outside the side window',
        'Durable thread reply after pane close',
      ]) {
        final row = await eventually(
          () async => (await bob.call('messages', args: {'room': room}) as List)
              .where((m) => m['body'] == body && m['event'] != null)
              .firstOrNull,
        );
        require(
          row['thread_root'] == event,
          'Durable thread reply escaped its thread.',
        );
      }
      final media = await eventually(
        () async => (await bob.call('messages', args: {'room': room}) as List)
            .where(
              (m) =>
                  m['attachment']?['name'] == 'durable-thread.bin' &&
                  m['event'] != null,
            )
            .firstOrNull,
      );
      require(
        media['thread_root'] == event &&
            media['attachment']['encrypted'] == true,
        'Durable thread attachment lost encryption or scope.',
      );
      final bytes = await bob.call(
        'download',
        args: {'room': room, 'row': media['id']},
      ) as List;
      require(
        bytes.length == 256 * 1024 + 1 &&
            bytes.indexed.every((v) => v.$2 == v.$1 % 256),
        'Durable encrypted bytes changed.',
      );
      await bob.call('open', args: {'room': room});
      await eventually(
        () async => (await bob.call('messages', args: {'room': room}) as List)
            .any((m) => m['body'] == 'Room send queue remains active'),
      );
      stdout.writeln(
        'PASS concurrent encrypted room/thread streams, scoped edits, thread receipts, paused stream cancellation, offline queue survival, parent cancellation and isolate teardown',
      );
    } finally {
      await proxy.setOnline(true);
      await proxy.close();
    }
  }),
);
void require(bool value, String message) {
  if (!value) throw ToolFailure(message);
}
