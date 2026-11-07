// Restore a minimized window, or cold-launch a session, through a real OS card.
import 'dart:async';
import 'dart:io';

import 'native_desktop_fixture.dart' show launchServicesRegister;
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

const fixtureId = 'dev.slopbot.bloat.notification-lifecycle';
Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final minimized =
        Platform.environment['BLOAT_NOTIFICATION_MINIMIZED'] == '1';
    final output = await evidenceDirectory(
      minimized ? 'notification-minimized' : 'notification-lifecycle',
    );
    // A fresh destination prevents ditto from retaining resources that existed
    // in a previous fixture but are absent from the new signed framework.
    final app = '$output/Bloat Notification Lifecycle.app';
    final environment = desktopEnvironment({
          'BLOAT_NOTIFICATION_ACCEPTANCE': '1',
          'DESKTOP_SERVICES_ACCEPTANCE': '1',
        }),
        original = await commandJson([notificationHelper, '--capabilities']);
    requireTool(
      original['desktopAvailable'] != false,
      'Unlock the Mac before running real notification acceptance.',
    );
    requireTool(
      original['accessibility'] == true,
      'The real system notification action requires Accessibility access.',
    );
    requireTool(
      array((await commandJson([notificationHelper, '--fixture-pids']))['pids'])
          .isEmpty,
      'Another notification lifecycle fixture is already running.',
    );
    final focus = await OwnedProcess.start([
          notificationHelper,
        ], credentials: false),
        awake = await OwnedProcess.start([
          '/usr/bin/caffeinate',
          '-d',
          '-u',
          '-t',
          '900',
        ], credentials: false);
    OwnedProcess? process;
    int? coldPid;
    final report = <String, dynamic>{
      'completed': false,
      'mode': minimized ? 'minimized' : 'cold',
    };
    Future<void> pressNotification() async {
      requireTool(
        (await commandJson([
              notificationHelper,
              '--capabilities',
            ]))['desktopAvailable'] ==
            true,
        'The desktop locked before the real notification action.',
      );
      final pressed = await command(
        [
          notificationHelper,
          '--press-notification',
          'Bloat Notification Lifecycle',
        ],
        checked: false,
        timeout: const Duration(seconds: 15),
      );
      final action = readJsonString(pressed.stdout as String);
      writeJson('$output/card-action.json', action);
      requireTool(
        pressed.exitCode == 0 && action['pressed'] == true,
        'The real notification card was not pressable; see card-action.json.',
      );
    }

    Future<void> clean() async {
      final child = await OwnedProcess.start(
        ['$app/Contents/MacOS/Bloat'],
        environment: {...environment, 'BLOAT_NOTIFICATION_CLEANUP': '1'},
        bundleIdentifier: fixtureId,
      );
      final drain = child.lines.drain<void>();
      try {
        final code = await child.exitCode.timeout(const Duration(seconds: 30));
        requireTool(
          [0, 2].contains(code),
          'Could not clean a prior private lifecycle fixture.',
        );
      } finally {
        await child.stop();
        await drain;
      }
    }

    try {
      final built = await buildFixtureMacos(
        'debug',
        target: 'lib/dev/notification_lifecycle_probe.dart',
        environment: environment,
      );
      await command(['/usr/bin/ditto', built, app]);
      final info = File('$app/Contents/Info.plist'),
          metadata = await readPlist(File('$app/Contents/Info.plist'));
      metadata.addAll({
        'CFBundleIdentifier': fixtureId,
        'CFBundleName': 'Bloat Notification Lifecycle',
        'CFBundleDisplayName': 'Bloat Notification Lifecycle',
        'DesktopServicesTesting': true,
      });
      metadata.remove('CFBundleURLTypes');
      await writePlist(info, metadata);
      await command([
        '/usr/bin/codesign',
        '--force',
        '--sign',
        '-',
        '--identifier',
        fixtureId,
        '--preserve-metadata=entitlements,flags,runtime',
        '--timestamp=none',
        app,
      ]);
      await command([
        '/usr/bin/codesign',
        '--verify',
        '--deep',
        '--strict',
        app,
      ]);
      await command([launchServicesRegister, '-f', app]);
      await clean();
      await withMatrixAcceptance('bloat-notification-cold-', (fixture) async {
        final clients = fixture.clients,
            bob = clients.workers['bob']!,
            alice = clients.workers['alice']!;
        final target = await bob.call(
          'create_room',
          args: {
            'name': 'Cold notification target',
            'invite': '@alice:${fixture.server.name}',
          },
        ) as String;
        await alice.call('join', args: {'room': target});
        var ready = false, done = false;
        final observations = <String, dynamic>{};
        final proxy = await FaultProxy.create(
          fixture.server.url,
          controlSecret: randomHex(32),
          setupRoom: (value) async {
            switch (value['kind']) {
              case 'stage':
                report['stage'] = value['stage'];
                if (value['permission'] != null) {
                  report['permission'] = value['permission'];
                }
                writeJson('$output/report.json', report);
              case 'focus':
                await command([
                  notificationHelper,
                  '--activate',
                  '${focus.pid}',
                ], timeout: const Duration(seconds: 10));
              case 'authorize':
                requireTool(
                  !minimized,
                  'Minimized acceptance requires existing notification permission.',
                );
                await command([
                  notificationHelper,
                  '--notification-authorization',
                  '1',
                  'Bloat Notification Lifecycle',
                ], timeout: const Duration(seconds: 25));
              case 'minimize':
                requireTool(minimized, 'Unexpected minimization control.');
                final result = await command([
                  notificationHelper,
                  '--minimize-fixture',
                  '${value['pid']}',
                ], checked: false);
                final state = readJsonString(result.stdout as String);
                report['minimize_result'] = state;
                writeJson('$output/report.json', report);
                requireTool(
                  result.exitCode == 0 && state['requested'] == true,
                  'OS window minimization request failed.',
                );
              case 'send':
                await bob.call(
                  'send',
                  args: {'room': target, 'body': 'Cold notification fixture'},
                );
              case 'ready':
                requireTool(
                  value['private_single_notification'] == true,
                  'OS notification privacy/deduplication was not verified.',
                );
                observations['first_pid'] = value['pid'];
                if (minimized) {
                  final before = object(value['native_before']);
                  requireTool(
                    before['miniaturized'] == true &&
                        before['visible'] == false &&
                        before['focused'] == false,
                    'The notification target window was not minimized and unfocused.',
                  );
                  report['native_before'] = before;
                  writeJson('$output/report.json', report);
                  // Read AppKit state immediately before pressing the actual OS
                  // card. AXWindows omits minimized windows on some macOS versions.
                  await pressNotification();
                }
                ready = true;
              case 'restored':
                requireTool(
                  minimized && value['pid'] == observations['first_pid'],
                  'Minimized notification must restore the same process.',
                );
                final state = await commandJson([
                  notificationHelper,
                  '--capabilities',
                ]);
                final after = object(value['native_after']);
                requireTool(
                  after['miniaturized'] == false &&
                      after['visible'] == true &&
                      after['focused'] == true &&
                      state['frontmostPid'] == value['pid'],
                  'The real notification click did not restore and foreground the window.',
                );
                report['restored_frontmost_pid'] = state['frontmostPid'];
                report['native_after'] = after;
              case 'done':
                coldPid = value['pid'] as int;
                observations.addAll(value);
                if (value['passed'] != true) {
                  report['failure'] = {
                    'stage': value['stage'],
                    'error_type': value['error'],
                    if (value['permission'] != null)
                      'permission': value['permission'],
                  };
                }
                done = true;
              default:
                throw ToolFailure('Unknown lifecycle control');
            }
            return {};
          },
        );
        try {
          final initial = {
            ...environment,
            ...fixture.environment({
              'BLOAT_NOTIFICATION_LIFECYCLE': '1',
              if (minimized) 'BLOAT_NOTIFICATION_MINIMIZED': '1',
              'BLOAT_TEST_SERVER': proxy.url,
              'BLOAT_TEST_CONTROL': proxy.controlSecret!,
              'BLOAT_TEST_OTHER_ROOM': target,
            }),
          };
          process = await OwnedProcess.start(
            ['$app/Contents/MacOS/Bloat'],
            environment: initial,
            bundleIdentifier: fixtureId,
          );
          final log = File('$output/application.log').openWrite();
          final reader = process!.lines.listen(log.writeln);
          try {
            requireTool(
              await process!.exitCode.timeout(const Duration(seconds: 120)) ==
                  0,
              'Secure lifecycle account preparation failed.',
            );
            await command([
              '/usr/bin/open',
              '-n',
              '-a',
              app,
              '--stdout',
              '$output/activation-stdout.log',
              '--stderr',
              '$output/activation-stderr.log',
            ], timeout: const Duration(seconds: 10));
            final watch = Stopwatch()..start();
            while (!ready) {
              requireTool(
                !done && watch.elapsed < const Duration(seconds: 120),
                'The encrypted notification preparation failed.',
              );
              await Future<void>.delayed(const Duration(milliseconds: 200));
            }
            final firstPid = observations['first_pid'] as int;
            if (!minimized) {
              await command([
                notificationHelper,
                '--quit',
                '$firstPid',
              ], timeout: const Duration(seconds: 10));
              watch.reset();
              while (watch.elapsed < const Duration(seconds: 45)) {
                final running = await command([
                  '/bin/ps',
                  '-p',
                  '$firstPid',
                  '-o',
                  'pid=',
                ], checked: false);
                if (running.stdout.toString().trim().isEmpty) break;
                await Future<void>.delayed(const Duration(milliseconds: 100));
              }
              requireTool(
                watch.elapsed < const Duration(seconds: 45),
                'The fixture did not exit after macOS Quit.',
              );
              report['quit_process_exited'] = true;
              await Future<void>.delayed(const Duration(seconds: 8));
              report['retained_card_after_banner_expiry'] = true;
              await pressNotification();
            }
            watch.reset();
            while (!done && watch.elapsed < const Duration(seconds: 120)) {
              await Future<void>.delayed(const Duration(milliseconds: 200));
            }
            requireTool(
              done && observations['passed'] == true,
              'OS notification activation did not restore its target.',
            );
            requireTool(
              minimized ? coldPid == firstPid : coldPid != firstPid,
              'Notification activation used the wrong process.',
            );
            report.addAll({
              'completed': true,
              'actual_os_action': true,
              'fresh_process': !minimized,
              if (minimized) 'same_process': true,
              if (minimized) 'minimized_window_restored': true,
              'restored_same_account': true,
              'correct_room_and_event': true,
              'private_single_os_notification': true,
              'secure_fixture_cleaned': true,
            });
          } finally {
            await process?.stop();
            await reader.cancel();
            await log.close();
          }
        } finally {
          await proxy.close();
        }
      });
    } finally {
      try {
        try {
          await process?.stop();
          final pids = array(
            (await commandJson([notificationHelper, '--fixture-pids']))['pids'],
          );
          for (final pid in pids) {
            await command(
              [notificationHelper, '--quit', '$pid'],
              checked: false,
              timeout: const Duration(seconds: 10),
            );
          }
          if (pids.isNotEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 500));
            for (final pid in array(
              (await commandJson([
                notificationHelper,
                '--fixture-pids',
              ]))['pids'],
            )) {
              await command(
                [notificationHelper, '--force-quit-fixture', '$pid'],
                checked: false,
                timeout: const Duration(seconds: 10),
              );
            }
          }
          if (Directory(app).existsSync()) await clean();
        } finally {
          await focus.stop();
          await awake.stop();
          if (original['frontmostPid'] != null) {
            await command(
              [notificationHelper, '--activate', '${original['frontmostPid']}'],
              checked: false,
              timeout: const Duration(seconds: 10),
            );
          }
          if (Directory(app).existsSync()) {
            await command([launchServicesRegister, '-u', app], checked: false);
          }
        }
      } finally {
        try {
          writeJson('$output/report.json', report);
        } finally {
          await restoreNormalBuilds(environment, 'debug', debug: false);
          stdout.writeln(
            'Notification ${minimized ? 'minimized-window' : 'cold-activation'} evidence: $output',
          );
        }
      }
    }
  }),
);
