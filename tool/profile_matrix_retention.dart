import 'dart:io';
import 'dart:convert';
import 'dart:math';

import 'growing_matrix_fixture.dart';
import 'matrix_process_tests.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/profile_measurement.dart';
import 'lib/retention_image.dart';
import 'lib/retention_report.dart';
import 'lib/tool_runtime.dart';
export 'lib/desktop_acceptance.dart' show foregroundProbe;
export 'lib/retention_image.dart' show retentionImage;
export 'lib/retention_report.dart' show retentionReport;

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final mode =
        Platform.environment['BLOAT_RETENTION_BUILD_MODE'] ?? 'profile';
    requireTool(
      ['profile', 'release'].contains(mode),
      'Retention build mode must be profile or release.',
    );
    final output = await evidenceDirectory('performance', '-retention');
    requireTool(
      (await commandJson([
            notificationHelper,
            '--capabilities',
          ], timeout: const Duration(seconds: 5)))['desktopAvailable'] ==
          true,
      'Unlock the Mac before a foreground retention measurement.',
    );
    final environment = desktopEnvironment();
    final diagnostic =
        Platform.environment['BLOAT_RETENTION_MALLOC_STACKS'] == '1';
    if (diagnostic) {
      environment['BLOAT_RETENTION_DIAGNOSTIC_HOLD_SECONDS'] = '90';
    }
    GrowingMatrixFixture? growth;
    try {
      await withMatrixAcceptance('bloat-fixed-retention-', (fixture) async {
        try {
          final clients = fixture.clients,
              alice = clients.workers['alice']!,
              bob = clients.workers['bob']!,
              rooms = <String>[clients.room],
              targets = <String, String>{},
              targetBodies = <String, String>{};
          for (var index = 0; index < 2; index++) {
            final room = await bob.call(
              'create_room',
              args: {
                'name': 'Fixed retention room $index',
                'invite': '@alice:${fixture.server.name}',
              },
            ) as String;
            await alice.call('join', args: {'room': room});
            rooms.add(room);
          }
          final summaryCount = int.parse(
            Platform.environment['BLOAT_RETENTION_ROOM_COUNT'] ?? '3',
          );
          requireTool(
            summaryCount >= 3 && summaryCount <= 1000,
            'Retention room count must be 3–1000.',
          );
          for (var index = 0; index < summaryCount - rooms.length; index++) {
            await alice.call(
              'create_room',
              args: {
                'name': 'Scale room ${index.toString().padLeft(4, '0')}',
                'encrypted': false,
              },
            );
            if ((index + 1) % 100 == 0) {
              stdout.writeln(
                'Scale fixture: ${index + 1 + rooms.length} joined rooms prepared',
              );
            }
          }
          await eventually(
            () async =>
                array(object(await alice.call('state'))['rooms'] ?? [])
                    .length >=
                summaryCount,
            timeout: const Duration(seconds: 180),
            description: 'all joined scale room summaries',
          );
          final history = int.parse(
                Platform.environment['BLOAT_RETENTION_HISTORY_COUNT'] ?? '200',
              ),
              media = Platform.environment['BLOAT_RETENTION_MEDIA'] == '1';
          requireTool(
            history >= 180 && history <= 5000,
            'Retention history count must be 180–5000.',
          );
          for (final room in rooms) {
            for (final worker in clients.workers.values) {
              await eventually(
                () async =>
                    array(object(await worker.call('state'))['rooms'] ?? [])
                        .map(object)
                        .any((entry) => entry['id'] == room),
              );
              await worker.call('open', args: {'room': room});
            }
            if (media) {
              final picture = retentionImage();
              for (var index = 0; index < 2; index++) {
                await bob.call(
                  'attachment',
                  args: {
                    'room': room,
                    'name': 'Retention image $index.png',
                    'mime': 'image/png',
                    'bytes': picture,
                  },
                );
                await bob.call(
                  'attachment',
                  args: {
                    'room': room,
                    'name': 'Retention file $index.bin',
                    'mime': 'application/octet-stream',
                    'bytes': List.generate(262144, (i) => i % 256),
                  },
                );
              }
            }
            for (var start = 0; start < history; start += 1000) {
              await bob.call(
                'seed',
                args: {'room': room, 'count': min(1000, history - start)},
                timeout: const Duration(seconds: 180),
              );
            }
            final rows = await eventually<List<dynamic>?>(() async {
              final rows = array(
                await alice.call('messages', args: {'room': room}),
              );
              if (rows.length >= min(history, 500)) return rows;
              await alice.call('paginate', args: {'room': room});
              return null;
            }, timeout: const Duration(seconds: 180));
            targets[room] = object(rows![40])['event'] as String;
            targetBodies[room] = object(rows[40])['body'] as String;
          }
          if (Platform.environment['BLOAT_RETENTION_GROWING'] == '1') {
            growth = await GrowingMatrixFixture.create(clients, rooms, targets);
          }
          environment.addAll(
            fixture.environment({
              'BLOAT_RETENTION_PROBE': '1',
              'BLOAT_RETENTION_CANCEL_FILE': '${fixture.root}/cancel-retention',
              'BLOAT_RETENTION_ROOMS': jsonEncode(rooms),
              'BLOAT_RETENTION_TARGETS': jsonEncode(targets),
              'BLOAT_RETENTION_SECONDS':
                  Platform.environment['BLOAT_RETENTION_SECONDS'] ?? '1800',
              'BLOAT_RETENTION_ROOM_COUNT': '$summaryCount',
              'BLOAT_RETENTION_MEDIA': media ? '1' : '0',
            }),
          );
          if (growth != null) {
            environment.putIfAbsent(
              'BLOAT_RETENTION_LOADED_MESSAGES',
              () => '${min(500, history)}',
            );
            environment.addAll({
              'BLOAT_TEST_SERVER': growth!.proxy.url,
              'BLOAT_TEST_CONTROL': growth!.proxy.controlSecret!,
              'BLOAT_RETENTION_GROWING': '1',
              'BLOAT_RETENTION_TARGET_BODIES': jsonEncode(targetBodies),
            });
          }
          writeJson('$output/fixture.json', {
            'run': environment['BLOAT_TEST_RUN'],
            'joined_room_count': summaryCount,
            'active_encrypted_room_count': rooms.length,
            'seeded_history_per_room': history,
            'historical_attachments_per_room': media ? 4 : 0,
            'growing_dataset': growth != null,
            'loaded_messages_target': int.parse(
              environment['BLOAT_RETENTION_LOADED_MESSAGES'] ?? '180',
            ),
            'credential_namespace':
                'bloat.retention.${environment['BLOAT_TEST_RUN']}',
            'malloc_stack_diagnostic': diagnostic,
          });
          final seconds = int.parse(environment['BLOAT_RETENTION_SECONDS']!),
              wake = await OwnedProcess.start([
                'caffeinate',
                '-d',
                '-u',
                '-t',
                '${int.parse(environment['BLOAT_RETENTION_SECONDS']!) + 900}',
              ], credentials: false);
          File(atRoot('apps/bloat/lib/dev/retention_probe.dart'))
              .copySync('$output/harness.dart');
          if (growth != null) {
            File(atRoot('apps/bloat/lib/dev/growth_workload.dart'))
                .copySync('$output/growth_workload.dart');
          }
          var args = [
                'flutter',
                'run',
                '-d',
                'macos',
                '--$mode',
                '--target=lib/dev/retention_probe.dart',
              ],
              launchEnvironment = environment;
          try {
            if (mode == 'release' || diagnostic) {
              await fixtureRun(
                [
                  'flutter',
                  'build',
                  'macos',
                  '--$mode',
                  '--target=lib/dev/retention_probe.dart',
                ],
                environment: environment,
                directory: atRoot('apps/bloat'),
              );
              final app = File(appBinary(mode)).parent.parent.parent.path;
              await fixtureRun([
                'bash',
                'tool/finalize_macos_app.sh',
                app,
              ], directory: rootPath);
              args = [appBinary(mode)];
              launchEnvironment = {
                ...environment,
                if (diagnostic) 'MallocStackLogging': '1',
              };
            }
            final result = await measureProfile(
              commandArguments: args,
              environment: launchEnvironment,
              prefix: 'BLOAT_RETENTION_',
              output: output,
              seconds: seconds,
              inspectForeground: true,
            );
            if (result.code != 0 ||
                !result.markers.containsKey('start') ||
                !result.markers.containsKey('end')) {
              writeJson('$output/partial-report.json', {
                'completed': false,
                'mode': mode,
                'exit_code': result.code,
                'markers': result.markers,
                'resources': result.samples,
                'foreground_inspections': result.inspections,
                'native_lock': readJson(
                  atRoot('packages/bloat_matrix/dnix.lock'),
                ),
              });
              throw ToolFailure(
                'The normal-binding retention probe did not complete.',
              );
            }
            final report = retentionReport(
              result: result,
              mode: mode,
              seconds: seconds,
              media: media,
              counts: growth?.counts,
              outageInterval: int.parse(
                environment['BLOAT_RETENTION_OUTAGE_INTERVAL'] ?? '300',
              ),
            );
            writeJson('$output/report.json', report);
            requireTool(
              report['passed'] == true,
              'The retention correctness, focus or frame-budget gate failed; see report.json.',
            );
            stdout.writeln('Normal-binding retention report: $output');
          } finally {
            await wake.stop(timeout: const Duration(seconds: 5));
          }
        } finally {
          await growth?.close();
          growth = null;
        }
      });
    } finally {
      try {
        await growth?.close();
      } finally {
        await restoreNormalBuilds(environment, mode);
      }
    }
  }),
);
