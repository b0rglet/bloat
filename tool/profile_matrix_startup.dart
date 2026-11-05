import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final output = await evidenceDirectory('performance', '-startup'),
        environment = desktopEnvironment();
    final roomCount = int.parse(
      Platform.environment['BLOAT_STARTUP_ROOM_COUNT'] ?? '1000',
    );
    requireTool(
      roomCount >= 1 && roomCount <= 1000,
      'Startup room count must be 1–1000.',
    );
    final wake = await OwnedProcess.start([
      'caffeinate',
      '-d',
      '-u',
      '-t',
      '1800',
    ], credentials: false);
    try {
      await withMatrixAcceptance('bloat-cached-startup-', (fixture) async {
        final clients = fixture.clients;
        for (var index = 0; index < roomCount - 1; index++) {
          await clients.workers['alice']!.call(
            'create_room',
            args: {
              'name': 'Startup room ${index.toString().padLeft(4, '0')}',
              'encrypted': false,
            },
          );
        }
        await eventually(
          () async =>
              array(
                object(await clients.workers['alice']!.call('state'))['rooms'],
              ).length >=
              roomCount,
          timeout: const Duration(seconds: 180),
        );
        final proxy = await FaultProxy.create(fixture.server.url);
        environment.addAll({
          'BLOAT_STARTUP_PROBE': '1',
          'BLOAT_TEST_SERVER': proxy.url,
          'BLOAT_TEST_RUN': randomHex(8),
          'BLOAT_STARTUP_ROOM_COUNT': '$roomCount',
          'BLOAT_TEST_ROOM': clients.room,
        });
        Future<Map<String, dynamic>> launch(String mode) async {
          final config = {
            ...environment,
            'BLOAT_STARTUP_MODE': mode,
            if (mode == 'prepare') ...{
              'BLOAT_TEST_PASSWORD': fixture.password,
              'BLOAT_TEST_ALICE_RECOVERY': clients.recovery['alice']!,
            },
          };
          final watch = Stopwatch()..start(),
              process = await OwnedProcess.start([
                appBinary('release'),
              ], environment: config);
          final watchdog = Timer(
            const Duration(seconds: 180),
            () => process.kill(ProcessSignal.sigkill),
          );
          Map<String, dynamic>? marker;
          double? readyMs;
          final log = File(
            '$output/$mode-${DateTime.now().microsecondsSinceEpoch}.log',
          ).openWrite();
          try {
            await for (final line in process.lines) {
              log.writeln(line);
              if (line.contains('BLOAT_STARTUP_READY ')) {
                readyMs = watch.elapsedMicroseconds / 1000;
                marker = object(
                  jsonDecode(line.split('BLOAT_STARTUP_READY ').last),
                );
              }
            }
            final code = await process.exitCode;
            requireTool(
              code == 0 && (mode == 'cleanup' || marker != null),
              'Isolated cached startup did not complete; see private fixture log.',
            );
            return {...?marker, 'process_launch_to_room_list_ms': readyMs};
          } finally {
            watchdog.cancel();
            await log.close();
            await process.stop();
          }
        }

        var built = false;
        try {
          await fixtureRun(
            [
              'flutter',
              'build',
              'macos',
              '--release',
              '--target=lib/dev/startup_probe.dart',
            ],
            environment: environment,
            directory: atRoot('apps/bloat'),
          );
          await assertFramework('release', 'BLOAT_STARTUP_READY');
          built = true;
          await launch('prepare');
          await proxy.setOnline(false);
          final samples = <Object>[];
          for (var index = 0; index < 5; index++) {
            samples.add(await launch('restore'));
          }
          writeJson('$output/report.json', {
            'completed': true,
            'binding': 'WidgetsFlutterBinding',
            'mode': 'release',
            'workload':
                'fresh process, SDK protected cached rooms, homeserver offline',
            'room_count': roomCount,
            'samples': samples,
            'native_lock': readJson(atRoot('packages/bloat_matrix/dnix.lock')),
          });
          stdout.writeln('Cached startup report: $output');
        } finally {
          await proxy.setOnline(true);
          try {
            if (built) await launch('cleanup');
          } finally {
            await proxy.close();
          }
        }
      });
    } finally {
      await wake.stop(timeout: const Duration(seconds: 5));
      await restoreNormalBuilds(environment, 'release');
    }
  }),
);
