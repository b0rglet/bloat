// Room switching and thread opening on a busy encrypted account, against a
// disposable local Tuwunel server with request latency, measured in a fresh
// profile-mode application process. Never uses development accounts.
import 'dart:io';

import 'matrix_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';

const _rooms = 8;
// Rooms 0 to 3 hold more than the 500-message window, with formatted
// messages among plain ones; the others hold a short history.
const _heavyRooms = 4;
const _heavyHistory = 500, _formatted = 60, _lightHistory = 150;

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final output = await evidenceDirectory('navigation');
    // Keep the stable local signing identity, so the Keychain recognises the
    // fixture across rebuilds, but build without the hardened runtime: the
    // profile entitlements do not disable library validation, which then
    // rejects the separately signed Flutter framework at launch. This
    // applies to this fixture build only; the restored builds keep it.
    final environment = profileEnvironment({
      'BLOAT_PROFILE_OUTPUT': output,
      'FLUTTER_XCODE_ENABLE_HARDENED_RUNTIME': 'NO',
    });
    {
      await withMatrixAcceptance('bloat-navigation-', (fixture) async {
        final bob = fixture.clients.workers['bob']!;
        final alice = fixture.clients.workers['alice']!;
        final rooms = <String>[fixture.clients.room];
        for (var index = 1; index < _rooms; index++) {
          final room = await bob.call(
            'create_room',
            args: {
              'name': 'Navigation room $index',
              'invite': '@alice:${fixture.server.name}',
            },
          );
          await alice.call('join', args: {'room': room});
          rooms.add(room as String);
        }
        for (final (index, room) in rooms.indexed) {
          final heavy = index < _heavyRooms;
          await bob.call(
            'seed',
            args: {
              'room': room,
              'count': heavy ? _heavyHistory : _lightHistory,
            },
          );
          if (!heavy) continue;
          for (var n = 0; n < _formatted; n++) {
            await bob.call(
              'send',
              args: {
                'room': room,
                'body':
                    '**Status $n**: build `nav-$n` passed. See '
                    '[the log](https://example.org/builds/$n) 🎉\n'
                    '- first item with *emphasis*\n'
                    '- second item with `code`',
              },
            );
          }
        }
        await bob.call(
          'send',
          args: {'room': rooms.first, 'body': 'Navigation thread root'},
        );
        await bob.call('open', args: {'room': rooms.first});
        final root = await eventually<String?>(
          () async =>
              (await bob.call('messages', args: {'room': rooms.first}) as List)
                  .where(
                    (m) =>
                        m['body'] == 'Navigation thread root' &&
                        m['event'] != null,
                  )
                  .map((m) => m['event'] as String)
                  .firstOrNull,
          description: 'the thread root',
        );
        final counts = <String, int>{};
        var replies = 0, traffic = 0;
        final peer = SerialOperations();
        late FaultProxy proxy;
        Future<Map<String, dynamic>> navigationAction(
          Map<String, dynamic> value,
        ) async {
          switch (value['action']) {
            // Replies arrive in the application's sync a few at a time,
            // as in a conversation, rather than as one stored page.
            case 'thread_replies':
              // Sending into a thread requires it to be the peer's
              // selected thread.
              if (replies == 0) {
                await bob.call(
                  'open',
                  args: {'room': rooms.first, 'root': root!},
                );
              }
              final count = ((value['count'] as num?)?.toInt() ?? 1).clamp(
                1,
                20,
              );
              for (var index = 0; index < count; index++) {
                await bob.call(
                  'thread_send',
                  args: {
                    'room': rooms.first,
                    'root': root!,
                    'body': 'Navigation thread reply ${replies++}',
                  },
                );
              }
              return {'replies': replies};
            // Reactions on every third reply and edits on every tenth,
            // which back-pagination of a thread also returns.
            case 'thread_decorations':
              await bob.call('open', args: {'room': rooms.first, 'root': root});
              final rows = await eventually(
                () async =>
                    (await bob.call('messages', args: {'room': rooms.first})
                            as List)
                        .where(
                          (m) => '${m['body']}'.startsWith(
                            'Navigation thread reply',
                          ),
                        )
                        .toList(),
                description: 'the thread replies',
              );
              var decorated = 0;
              for (final row in rows) {
                final index = int.parse('${row['body']}'.split(' ').last);
                if (index % 3 == 0) {
                  await bob.call(
                    'react',
                    args: {'room': rooms.first, 'row': row['id'], 'key': '👍'},
                  );
                  decorated++;
                }
                if (index % 10 == 0) {
                  await bob.call(
                    'edit',
                    args: {
                      'room': rooms.first,
                      'row': row['id'],
                      'body': 'Navigation thread reply $index (edited)',
                    },
                  );
                  decorated++;
                }
              }
              return {'decorated': decorated};
            case 'traffic':
              final count = ((value['count'] as num?)?.toInt() ?? 1).clamp(
                1,
                20,
              );
              for (var index = 0; index < count; index++) {
                await bob.call(
                  'send',
                  args: {
                    'room': rooms[1 + traffic % (rooms.length - 1)],
                    'body': 'Navigation traffic ${traffic++}',
                  },
                );
              }
              return {'traffic': traffic};
            case 'latency':
              proxy.latencySeconds =
                  ((value['ms'] as num?)?.toDouble() ?? 0).clamp(0, 500) / 1000;
              return {'latency_ms': proxy.latencySeconds * 1000};
            case 'counters':
              final snapshot = Map<String, int>.of(counts);
              if (value['reset'] == true) counts.clear();
              return snapshot;
            default:
              throw StateError('Unknown navigation fixture action.');
          }
        }

        proxy = await FaultProxy.create(
          fixture.server.url,
          controlSecret: randomHex(32),
          onRequest: (kind) => counts[kind] = (counts[kind] ?? 0) + 1,
          setupRoom: (value) => peer.run(() async {
            try {
              stderr.writeln('Navigation action ${value['action']}');
              final result = await navigationAction(value);
              stderr.writeln('Navigation action ${value['action']} done');
              return result;
            } catch (error) {
              stderr.writeln('Navigation fixture action failed: $error');
              rethrow;
            }
          }),
        );
        try {
          environment.addAll(
            fixture.environment({
              'BLOAT_TEST_SERVER': proxy.url,
              'BLOAT_TEST_ROOM': rooms.first,
              'BLOAT_TEST_CONTROL': proxy.controlSecret!,
              'BLOAT_TEST_NAV_ROOMS': '${rooms.length}',
              'BLOAT_TEST_NAV_HEAVY_ROOMS': '$_heavyRooms',
              'BLOAT_TEST_NAV_THREAD_ROOT': root!,
            }),
          );
          const args = [
            'flutter',
            'drive',
            '-d',
            'macos',
            '--profile',
            '--driver=test_driver/performance.dart',
            '--target=integration_test/matrix_navigation_test.dart',
          ];
          final prepare = '$output/prepare';
          Directory(prepare).createSync();
          await fixtureRun(
            args,
            directory: atRoot('apps/bloat'),
            environment: {
              ...environment,
              'BLOAT_PROFILE_STAGE': 'prepare',
              'BLOAT_PROFILE_OUTPUT': prepare,
            },
          );
          final prepared = readJson('$prepare/report.json');
          requireTool(
            prepared['completed'] == true && prepared['stage'] == 'prepare',
            'Could not prepare the navigation account',
          );
          await fixtureRun(
            args,
            directory: atRoot('apps/bloat'),
            environment: {...environment, 'BLOAT_PROFILE_STAGE': 'measure'},
          );
          final report = readJson('$output/report.json');
          requireTool(
            report['workload'] == 'navigation' &&
                report['completed'] == true &&
                report['stage'] == 'measure',
            'The navigation profile did not finish',
          );
          report['native_lock'] = readJson(
            atRoot('packages/bloat_matrix/dnix.lock'),
          );
          writeJson('$output/report.json', report);
          stdout.writeln('Navigation report: $output/report.json');
        } finally {
          await proxy.close();
          // The drives replaced the shared Profile product with this fixture.
          await restoreNormalBuilds(desktopEnvironment(), 'profile');
        }
      });
    }
  }),
);
