/// Real encrypted multi-account backends in the existing headless Release host.
/// Restore timings start before concurrent backend acquisition. Cached restore
/// observes an expected decrypted history message in every account without an
/// online gate; full restore also waits for every account's first successful
/// sync. These describe backend readiness, not visible Flutter startup.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/matrix_worker.dart';
import 'lib/quit_fixture.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

Future<void> main() => toolMain(() async {
  if (!Platform.isMacOS) {
    throw const ToolFailure('Run the headless Release host on macOS.');
  }
  final tools = BuildTools();
  await tools.locked(
    () => runQuitHost(
      tools,
      target: 'integration_test/multi_account_probe.dart',
      outputName: 'multi-account',
      exercise: (executable, environment, output) async {
        final samples = <Map<String, dynamic>>[];
        // Duplicate-login checks consume the server's successful-login budget.
        // Fresh servers keep account-count samples independent of that quota.
        for (final count in [1, 2, 3, 4]) {
          await withPeerFixture('bloat-multi-account-', (fixture) async {
            // Additional trusted peers use the existing owned worker lifecycle.
            for (final user in ['charlie', 'dana']) {
              await fixture.server.register(user, fixture.password);
              final worker = await Worker.start(await buildWorker());
              fixture.clients.workers[user] = worker;
              await worker.call(
                'login',
                args: {
                  'server': fixture.server.url,
                  'user': user,
                  'password': fixture.password,
                  'path': '${fixture.root.path}/clients/$user',
                  'secret': fixtureSecret(32),
                },
              );
              await worker.call('start_sync');
              await eventually(
                () async => (await worker.call('state'))['state'] == 'Online',
              );
              await worker.call(
                'bootstrap',
                args: {'password': fixture.password},
              );
              await eventually(
                () async => (await worker.call('security'))['verified'] == true,
              );
              fixture.clients.recovery[user] =
                  await worker.call('enable_recovery') as String;
              await fixture.clients.workers['alice']!.call(
                'invite_member',
                args: {
                  'room': fixture.room,
                  'user': '@$user:${fixture.server.name}',
                },
              );
              await worker.call('join', args: {'room': fixture.room});
              await eventually(
                () async => ((await worker.call('state'))['rooms'] as List).any(
                  (room) => room['id'] == fixture.room,
                ),
              );
              await worker.call('open', args: {'room': fixture.room});
            }
            final host = QuitProbeHost(
              await Process.start(
                executable,
                [],
                environment: environment,
                includeParentEnvironment: false,
              ),
            );
            try {
              await host.send({
                'server': fixture.server.url,
                'password': fixture.password,
                'recovery': fixture.clients.recovery,
                'path': '${fixture.root.path}/app-$count',
                'room': fixture.room,
                'count': count,
              });
              final result = Map<String, dynamic>.from(
                (await host.next(
                      'finished',
                      timeout: const Duration(seconds: 120),
                    ))['record']
                    as Map,
              );
              final code = await host.process.exitCode;
              if (code != 0 ||
                  result['passed'] != true ||
                  result['accounts'] != count ||
                  result['duplicate_rejected'] != true ||
                  result['same_device_restore'] != true ||
                  result['unpersisted_device_revoked'] != true ||
                  result['journal_failure_restored'] != true ||
                  count >= 2 && result['logout_isolated'] != true) {
                throw const ToolFailure(
                  'Multi-account native acceptance failed.',
                );
              }
              final body = count >= 2
                  ? 'multi-account-$count-survivor'
                  : 'multi-account-1-sample-5';
              final message = await eventually(
                () async =>
                    (await fixture.bob.call(
                          'messages',
                          args: {'room': fixture.room},
                        ) as List)
                        .where(
                          (message) =>
                              message['body'] == body &&
                              message['event'] is String,
                        )
                        .firstOrNull,
              ) as Map;
              final record = await fixture.bob.call('record') as Map;
              final token =
                  (jsonDecode(record['session'] as String)['session']
                          as Map)['access_token']
                      as String;
              final event = await matrixRequest(
                fixture.server.url,
                '/_matrix/client/v3/rooms/${Uri.encodeComponent(fixture.room)}'
                '/event/${Uri.encodeComponent(message['event'] as String)}',
                token: token,
              ) as Map;
              if (event['type'] != 'm.room.encrypted' ||
                  (event['content'] as Map).containsKey('body')) {
                throw const ToolFailure(
                  'Multi-account send was not encrypted on the homeserver.',
                );
              }
              samples.add(result);
              stdout.writeln(
                '$count accounts: encrypted delivery, duplicate rejection, credential-failure recovery and same-device restore passed; '
                'send p50=${(result['send_p50_ms'] as num).toStringAsFixed(2)} ms, '
                'cached restore=${(result['cached_restore_ms'] as num).toStringAsFixed(2)} ms, '
                'restore including online=${(result['restore_ms'] as num).toStringAsFixed(2)} ms, '
                'RSS=${((result['rss_bytes'] as num) / (1024 * 1024)).toStringAsFixed(1)} MiB.',
              );
            } finally {
              await host.close();
            }
          });
        }
        await File('${output.path}/results.json').writeAsString(
          prettyJson({
            'passed': true,
            'samples': samples,
            'scope': 'One through four concurrent production native backends, real encrypted loopback Matrix, RAM-only injected credential vault, scoped drafts, duplicate rejection, same-device restore, journal-write failure recovery, unpersisted-device revocation and logout isolation. RSS and timings are descriptive, not performance limits.',
            'timing_scope': 'startup_ms includes sequential acquisition, recovery and history. cached_restore_ms starts before concurrent backend restoration and ends when every account exposes the expected decrypted history message, without waiting for Online. Sync runs concurrently, so this is not an offline-only measurement. restore_ms uses the same start and also requires all accounts Online. Neither restore metric measures visible Flutter load time.',
          }),
        );
      },
    ),
  );
});
