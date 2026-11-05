// Prepare a user-coordinated physical sleep/wake run. This tool never requests sleep.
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
    final output = await evidenceDirectory('sleep-wake'),
        environment = desktopEnvironment();
    await fixtureRun(
      [
        'swiftc',
        'tool/sleep_observer.swift',
        '-o',
        atRoot('.tools/sleep-observer'),
      ],
      environment: environment,
      directory: rootPath,
    );
    try {
      await withMatrixAcceptance('bloat-sleep-host-', (fixture) async {
        var willSleep = false, woke = false, aborted = false;
        final observations = <Map<String, dynamic>>[];
        final proxy = await FaultProxy.create(
          fixture.server.url,
          controlSecret: randomHex(32),
          setupRoom: (value) {
            requireTool(value['kind'] == 'state', 'Unknown sleep command');
            return {'woke': woke, 'aborted': aborted};
          },
        );
        OwnedProcess? observer, process;
        Future<void>? observing, activation;
        StreamSubscription<ProcessSignal>? interrupt;
        try {
          environment.addAll(
            fixture.environment({
              'BLOAT_SLEEP_PROBE': '1',
              'BLOAT_TEST_SERVER': proxy.url,
              'BLOAT_TEST_CONTROL': proxy.controlSecret!,
            }),
          );
          await fixtureRun(
            [
              'flutter',
              'build',
              'macos',
              '--profile',
              '--target=lib/dev/sleep_probe.dart',
            ],
            environment: environment,
            directory: atRoot('apps/bloat'),
          );
          await assertFramework('profile', 'BLOAT_SLEEP_READY');
          observer = await OwnedProcess.start([
            atRoot('.tools/sleep-observer'),
          ], credentials: false);
          final observerReady = Completer<void>();
          observing = (() async {
            await for (final line in observer!.lines) {
              final marker = line.trim();
              if (marker == 'BLOAT_SLEEP_OBSERVER_READY' &&
                  !observerReady.isCompleted) {
                observerReady.complete();
              } else if (marker == 'BLOAT_SYSTEM_WILL_SLEEP') {
                willSleep = true;
              } else if (marker == 'BLOAT_SYSTEM_DID_WAKE' && willSleep) {
                observations.add({
                  'event': 'did_wake',
                  'time': DateTime.now().toUtc().toIso8601String(),
                });
                await proxy.setOnline(true);
                await fixture.clients.workers['bob']!.call(
                  'send',
                  args: {
                    'room': fixture.clients.room,
                    'body': 'Received after physical wake',
                  },
                );
                woke = true;
              }
              if ([
                'BLOAT_SYSTEM_WILL_SLEEP',
                'BLOAT_SYSTEM_DID_WAKE',
              ].contains(marker)) {
                observations.add({
                  'event': marker,
                  'time': DateTime.now().toUtc().toIso8601String(),
                });
                stdout.writeln(marker);
              }
            }
          })();
          observing = observing.catchError((Object _, StackTrace _) {
            aborted = true;
            if (!observerReady.isCompleted) {
              observerReady.completeError(
                const ToolFailure('Sleep observer did not start.'),
              );
            }
          });
          await observerReady.future.timeout(const Duration(seconds: 10));
          process = await OwnedProcess.start(
            [appBinary('profile')],
            environment: environment,
            directory: atRoot('apps/bloat'),
          );
          interrupt = ProcessSignal.sigint.watch().listen((_) {
            aborted = true;
          });
          final owned = process,
              watchdog = Timer(
                const Duration(seconds: 1200),
                () => owned.kill(ProcessSignal.sigkill),
              );
          Map<String, dynamic>? passed;
          int code;
          try {
            await for (final line in owned.lines) {
              if (!line.contains('BLOAT_SLEEP_')) continue;
              stdout.writeln(line.trim());
              if (line.contains('BLOAT_SLEEP_READY ')) {
                final app = object(
                  jsonDecode(line.split('BLOAT_SLEEP_READY ').last),
                );
                stdout.writeln(
                  'HOST_SLEEP_READY ${jsonEncode({'pid': app['pid'], 'observer_ready': true})}',
                );
                activation = (() async {
                  while (owned.alive && !woke) {
                    await Future<void>.delayed(
                      const Duration(milliseconds: 200),
                    );
                  }
                  while (owned.alive) {
                    try {
                      final status = await commandJson([
                        notificationHelper,
                        '--capabilities',
                      ], timeout: const Duration(seconds: 5));
                      if (status['desktopAvailable'] == true) {
                        await command(
                          [notificationHelper, '--activate', '${app['pid']}'],
                          timeout: const Duration(seconds: 5),
                          checked: false,
                        );
                        return;
                      }
                    } catch (_) {
                      /* The owner unlocks the desktop before activation is retried. */
                    }
                    await Future<void>.delayed(const Duration(seconds: 1));
                  }
                })();
              }
              if (line.contains('BLOAT_SLEEP_PASSED ')) {
                passed = object(
                  jsonDecode(line.split('BLOAT_SLEEP_PASSED ').last),
                );
              }
            }
            code = await owned.exitCode;
          } finally {
            await interrupt.cancel();
            interrupt = null;
            watchdog.cancel();
          }
          if (aborted) {
            writeJson('$output/report.json', {
              'passed': false,
              'status': 'cancelled',
              'physical_sleep_observed': willSleep,
              'physical_wake_observed': woke,
            });
            stdout.writeln(
              'Sleep/wake cancelled; fixture credentials and store removed by the app.',
            );
            exitCode = 2;
            return;
          }
          requireTool(
            code == 0 && passed != null && willSleep && woke,
            'Physical sleep/wake was not completed and verified.',
          );
          final bob = fixture.clients.workers['bob']!,
              room = fixture.clients.room;
          final messages = await eventually<List<dynamic>>(
            () async => array(await bob.call('messages', args: {'room': room})),
          );
          requireTool(
            messages
                    .map(object)
                    .where(
                      (row) => row['body'] == 'Queued across physical sleep',
                    )
                    .length ==
                1,
            'Queued text missing or duplicated.',
          );
          final media = await eventually<Map<String, dynamic>?>(() async {
            final rows = array(await bob.call('messages', args: {'room': room}))
                .map(object)
                .where(
                  (row) =>
                      row['body'] == 'Sleep queued file.bin' &&
                      row['attachment'] != null,
                )
                .toList();
            return rows.isEmpty ? null : rows.first;
          });
          requireTool(
            object(media!['attachment'])['encrypted'] == true,
            'Queued file was not encrypted.',
          );
          final bytes = array(
            await bob.call(
              'download',
              args: {'room': room, 'row': media['id']},
            ),
          );
          requireTool(
            bytes.length == 262144 &&
                List.generate(
                  bytes.length,
                  (i) => i,
                ).every((i) => bytes[i] == i % 251),
            'Queued file contents changed.',
          );
          writeJson('$output/report.json', {
            'passed': true,
            'normal_binding': true,
            'physical_sleep_observed': true,
            'physical_wake_observed': true,
            'observations': observations,
            'app': passed,
            'queued_text_exactly_once': true,
            'encrypted_media_bytes_verified': true,
            'native_lock': readJson(atRoot('packages/bloat_matrix/dnix.lock')),
          });
          stdout.writeln('Sleep/wake report: $output/report.json');
        } finally {
          await proxy.setOnline(true);
          await interrupt?.cancel();
          await process?.stop(timeout: const Duration(seconds: 15));
          await observer?.stop(timeout: const Duration(seconds: 5));
          await observing;
          await activation;
          await proxy.close();
        }
      });
    } finally {
      await restoreNormalBuilds(environment, 'profile');
    }
  }),
);
