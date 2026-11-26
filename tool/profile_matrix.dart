import 'dart:io';

import 'matrix_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final output = await evidenceDirectory('performance');
    final environment = profileEnvironment({'BLOAT_PROFILE_OUTPUT': output});
    await command(
      ['flutter', '--version', '--machine'],
      environment: environment,
      output: '$output/flutter.json',
    );
    try {
      await withMatrixAcceptance('bloat-real-profile-', (fixture) async {
        final clients = fixture.clients, rooms = <String>[fixture.clients.room];
        for (var index = 0; index < 2; index++) {
          final room = await clients.workers['bob']!.call(
            'create_room',
            args: {
              'name': 'Profile room $index',
              'invite': '@alice:${fixture.server.name}',
            },
          );
          await clients.workers['alice']!.call('join', args: {'room': room});
          rooms.add(room as String);
        }
        for (var index = 0; index < 600; index++) {
          await clients.workers['bob']!.call(
            'send',
            args: {
              'room': rooms[index % rooms.length],
              'body': 'Encrypted fixture history $index',
            },
          );
        }
        final peer = SerialOperations();
        var counter = 0;
        final proxy = await FaultProxy.create(
          fixture.server.url,
          controlSecret: randomHex(32),
          setupRoom: (value) => peer.run(() async {
            final count = ((value['count'] as num?)?.toInt() ?? 1).clamp(
                  1,
                  100,
                ),
                room = value['room'] ?? rooms.first;
            requireTool(rooms.contains(room), 'Unknown fixture room');
            for (var index = 0; index < count; index++) {
              await clients.workers['bob']!.call(
                'send',
                args: {
                  'room': room,
                  'body': 'Encrypted fixture traffic ${counter++}',
                },
              );
            }
            return {'queued': count};
          }),
        );
        try {
          environment.addAll(
            fixture.environment({
              'BLOAT_TEST_SERVER': proxy.url,
              'BLOAT_TEST_ROOM': rooms.first,
              'BLOAT_TEST_CONTROL': proxy.controlSecret!,
            }),
          );
          final args = [
            'flutter',
            'drive',
            '-d',
            'macos',
            '--profile',
            '--driver=test_driver/performance.dart',
            '--target=integration_test/matrix_performance_test.dart',
            '--dart-define=BLOAT_PROFILE_SOAK_SECONDS=${Platform.environment['BLOAT_PROFILE_SOAK_SECONDS'] ?? '1800'}',
            '--dart-define=BLOAT_PROFILE_IDLE_SECONDS=${Platform.environment['BLOAT_PROFILE_IDLE_SECONDS'] ?? '300'}',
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
            'Could not prepare the isolated cached account',
          );
          await fixtureRun(
            args,
            directory: atRoot('apps/bloat'),
            environment: {...environment, 'BLOAT_PROFILE_STAGE': 'measure'},
          );
          final report = readJson('$output/report.json');
          requireTool(
            report['workload'] == 'real_encrypted_matrix' &&
                report['completed'] == true &&
                report['stage'] == 'measure',
            'The encrypted profile did not finish successfully',
          );
          requireTool(
            report['pid'] != prepared['pid'],
            'Cached startup must use a fresh application process',
          );
          report['native_lock'] = readJson(
            atRoot('packages/bloat_matrix/dnix.lock'),
          );
          writeJson('$output/report.json', report);
          stdout.writeln('Encrypted profile report: $output');
        } finally {
          await proxy.close();
        }
      });
    } finally {
      await restoreNormalBuilds(environment, 'profile');
    }
  }),
);
