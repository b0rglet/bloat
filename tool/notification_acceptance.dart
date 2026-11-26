// Real macOS notification acceptance with disposable accounts and a focus app.
import 'dart:async';
import 'dart:io';

import 'matrix_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/tool_runtime.dart';

String get helper => notificationHelper;
Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    requireTool(
      File(helper).existsSync(),
      'Build the local notification automation helper first.',
    );
    final output = await evidenceDirectory('notification-acceptance'),
        original = await commandJson([helper, '--capabilities']);
    requireTool(
      original['desktopAvailable'] != false,
      'Unlock the Mac before running real notification UI acceptance.',
    );
    bool? originalDnd, originalAuthorization;
    if (original['accessibility'] == true) {
      originalDnd =
          (await commandJson([
                helper,
                '--dnd-state',
              ], timeout: const Duration(seconds: 20)))['enabled']
              as bool;
      original['dnd'] = originalDnd;
      final permission = await command(
        [helper, '--notification-authorization', 'get', profileDisplayName],
        checked: false,
        timeout: const Duration(seconds: 25),
      );
      // A fresh fixture has no entry in System Settings until its first launch.
      if (permission.exitCode == 0) {
        originalAuthorization =
            readJsonString(permission.stdout as String)['enabled'] as bool;
      }
    }
    writeJson('$output/automation.json', original);
    final focus = await OwnedProcess.start([helper], credentials: false),
        awake = await OwnedProcess.start([
          '/usr/bin/caffeinate',
          '-d',
          '-u',
          '-t',
          '900',
        ], credentials: false);
    final environment = profileEnvironment({
          'BLOAT_NOTIFICATION_ACCEPTANCE': '1',
          'DESKTOP_SERVICES_ACCEPTANCE': '1',
        }),
        lockScreen =
            Platform.environment['BLOAT_NOTIFICATION_LOCK_SCREEN'] == '1',
        capture = atRoot(
          '.tools/notification-automation/capture-fixture-window',
        );
    try {
      await command(
        [
          'xcrun',
          'swiftc',
          atRoot('tool/capture_fixture_window.swift'),
          '-o',
          capture,
        ],
        environment: environment,
        timeout: const Duration(minutes: 10),
      );
      await withMatrixAcceptance('bloat-native-notification-', (fixture) async {
        final clients = fixture.clients,
            alice = clients.workers['alice']!,
            bob = clients.workers['bob']!;
        final other = await bob.call(
          'create_room',
          args: {
            'name': 'Notification click target',
            'invite': '@alice:${fixture.server.name}',
          },
        ) as String;
        await alice.call('join', args: {'room': other});
        final record = object(await alice.call('record'));
        final token =
            object(
                  object(
                    readJsonString(record['session'] as String),
                  )['session'],
                )['access_token']
                as String;
        for (final (room, actions) in [
          (
            clients.room,
            <Object>[
              'notify',
              {'set_tweak': 'sound', 'value': 'default'},
            ],
          ),
          (other, <Object>['notify']),
        ]) {
          await matrixRequest(
            fixture.server.url,
            '/_matrix/client/v3/pushrules/global/room/${Uri.encodeComponent(room)}',
            body: {'actions': actions},
            token: token,
            method: 'PUT',
          );
        }
        var count = 0;
        int? fixturePid;
        final proxy = await FaultProxy.create(
          fixture.server.url,
          controlSecret: randomHex(32),
          setupRoom: (value) async {
            switch (value['kind']) {
              case 'focus':
                fixturePid = value['pid'] as int;
                requireTool(focus.alive, 'The focus fixture was closed');
                final target = value['helper'] == true
                    ? focus.pid
                    : fixturePid!;
                final result = await commandJson([
                  helper,
                  '--activate',
                  '$target',
                ]);
                final current = await commandJson([helper, '--capabilities']);
                if (current['frontmostPid'] != target) {
                  await command([
                    '/usr/bin/osascript',
                    '-e',
                    'tell application "System Events" to set frontmost of first application process whose unix id is $target to true',
                  ], timeout: const Duration(seconds: 10));
                }
                return result;
              case 'authorization':
                return commandJson([
                  helper,
                  '--notification-authorization',
                  value['enabled'] == true ? '1' : '0',
                  profileDisplayName,
                ], timeout: const Duration(seconds: 25));
              case 'capabilities':
                return commandJson([helper, '--capabilities']);
              case 'lock_screen':
                requireTool(
                  lockScreen,
                  'Lock-screen testing must be explicitly selected.',
                );
                stdout.writeln(
                  'HOST_LOCK_SCREEN_STARTING: authenticated unlock will be required.',
                );
                await command([
                  '/usr/bin/osascript',
                  '-e',
                  'tell application "System Events" to keystroke "q" using {control down, command down}',
                ], timeout: const Duration(seconds: 10));
                final watch = Stopwatch()..start();
                while (watch.elapsed < const Duration(seconds: 10)) {
                  if ((await commandJson(
                        [helper, '--capabilities'],
                        timeout: const Duration(seconds: 5),
                      ))['desktopAvailable'] ==
                      false) {
                    return {'locked': true};
                  }
                  await Future<void>.delayed(const Duration(milliseconds: 200));
                }
                throw ToolFailure('The OS did not enter the lock screen.');
              case 'inspect_lock_screen':
                requireTool(
                  lockScreen,
                  'Lock-screen testing must be explicitly selected.',
                );
                requireTool(
                  (await commandJson(
                        [helper, '--capabilities'],
                        timeout: const Duration(seconds: 5),
                      ))['desktopAvailable'] ==
                      false,
                  'The desktop unlocked before lock-screen inspection.',
                );
                await Future<void>.delayed(const Duration(seconds: 3));
                if ((await commandJson(
                      [helper, '--capabilities'],
                      timeout: const Duration(seconds: 5),
                    ))['desktopAvailable'] !=
                    false) {
                  stdout.writeln('HOST_LOCK_SCREEN_UNLOCKED_BEFORE_CAPTURE');
                  return {
                    'desktop_locked': false,
                    'screenshot_captured': false,
                    'unlocked_before_inspection': true,
                  };
                }
                final shot = await command(
                  [
                    '/usr/sbin/screencapture',
                    '-x',
                    '$output/locked-screen.png',
                  ],
                  checked: false,
                  timeout: const Duration(seconds: 10),
                );
                final evidence = {
                  'desktop_locked': true,
                  'screenshot_captured': shot.exitCode == 0,
                  'notification_accessibility': await commandJson([
                    helper,
                    '--notification-visible',
                    profileDisplayName,
                  ]),
                };
                writeJson('$output/lock-screen-observation.json', evidence);
                stdout.writeln(
                  'HOST_LOCK_SCREEN_UNLOCK_REQUIRED: notification delivered; unlock the Mac to finish.',
                );
                return evidence;
              case 'activate_notification':
                return commandJson([
                  helper,
                  '--press-notification',
                  profileDisplayName,
                ]);
              case 'notification_visible':
                return commandJson([
                  helper,
                  '--notification-visible',
                  profileDisplayName,
                ]);
              case 'dnd':
                return commandJson([
                  helper,
                  '--set-dnd',
                  value['enabled'] == true ? '1' : '0',
                ], timeout: const Duration(seconds: 20));
              case 'capture':
                final name = value['name'];
                requireTool(
                  [
                    'background-private',
                    'coalesced',
                    'focus-on',
                    'click-target',
                    'preview',
                    'closed-window',
                  ].contains(name),
                  'Unknown screenshot',
                );
                requireTool(
                  fixturePid != null,
                  'No owned window is available to capture.',
                );
                final result = await command(
                  [capture, '$fixturePid', '$output/$name-app-window.png'],
                  checked: false,
                  timeout: const Duration(seconds: 10),
                );
                return {'app_window_captured': result.exitCode == 0};
              case 'send':
                final room = value['other'] == true ? other : clients.room,
                    n = ((value['count'] as num?)?.toInt() ?? 1).clamp(1, 5);
                for (var i = 0; i < n; i++) {
                  await bob.call(
                    'send',
                    args: {
                      'room': room,
                      'body': 'Notification fixture ${++count}',
                    },
                  );
                }
                return {'count': count};
              case 'report':
                writeJson('$output/report.json', value['report']);
                return {};
              default:
                throw ToolFailure('Unknown notification control');
            }
          },
        );
        try {
          environment.addAll(
            fixture.environment({
              'BLOAT_TEST_SERVER': proxy.url,
              'BLOAT_TEST_OTHER_ROOM': other,
              'BLOAT_TEST_CONTROL': proxy.controlSecret!,
            }),
          );
          stdout.writeln('Notification evidence: $output');
          await fixtureRun(
            [
              'flutter',
              'test',
              'integration_test/notification_acceptance_test.dart',
              '-d',
              'macos',
            ],
            environment: environment,
            directory: atRoot('apps/bloat'),
            requireFlutterCompletion: true,
          );
        } finally {
          await proxy.close();
        }
      });
    } finally {
      try {
        try {
          if (originalAuthorization != null) {
            await command([
              helper,
              '--notification-authorization',
              originalAuthorization ? '1' : '0',
              profileDisplayName,
            ], timeout: const Duration(seconds: 25));
          }
        } finally {
          if (originalDnd != null) {
            await command([
              helper,
              '--set-dnd',
              originalDnd ? '1' : '0',
            ], timeout: const Duration(seconds: 20));
          }
        }
      } finally {
        await focus.stop();
        await awake.stop();
        if (original['frontmostPid'] != null) {
          await command(
            [helper, '--activate', '${original['frontmostPid']}'],
            checked: false,
            timeout: const Duration(seconds: 10),
          );
        }
        await restoreNormalBuilds(environment, 'debug', debug: false);
      }
    }
  }),
);
