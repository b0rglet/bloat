// Real Linux notification acceptance for the whole application. A disposable
// Tuwunel server and trusted peer clients send encrypted messages; the real
// app runs on an isolated X11 display with Openbox, in a private session bus
// with a disposable keyring. The bus starts the recording notification server
// fixture on demand (as a desktop starts dunst or mako), so the test sees
// exactly what Bloat sent: private cards, named sounds, coalescing, quiet
// rooms, a click that reveals the minimized window in the right conversation,
// withdrawal on read, preview opt-in/out, sign-out, and a server that exits
// and is started again. Nothing reaches the user's desktop or keyring.
//
//   dart tool/test_linux_native.dart --nix   # builds the server fixture
//   dart tool/test_linux_app_notifications.dart
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'matrix_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/managed_process.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/tool_runtime.dart';

Future<void> main(List<String> arguments) => cli(() async {
  if (!Platform.isLinux) {
    throw const ToolFailure('This acceptance check runs on Linux.');
  }
  if (arguments.isEmpty) {
    await runChecked([
      'xvfb-run',
      '-a',
      '--server-args=-screen 0 1600x1000x24',
      Platform.resolvedExecutable,
      Platform.script.toFilePath(),
      '--on-test-display',
    ]);
    return;
  }
  if (arguments.length != 1 ||
      arguments.single != '--on-test-display' ||
      Platform.environment['DISPLAY'] == null) {
    throw const ToolFailure(
      'Run dart tool/test_linux_app_notifications.dart without arguments.',
    );
  }
  final server = atRoot(
    '.tools/linux-native-${Abi.current()}/desktop-services/linux_notification_daemon_fixture',
  );
  requireTool(
    File(server).existsSync(),
    'Build the notification server fixture first: '
    'dart tool/test_linux_native.dart --nix',
  );
  final windowManager = await ManagedProcess.start(
    ['openbox'],
    directory: rootPath,
    groupWrapper: atRoot('tool/lib/process_group.dart'),
    newSession: false,
    environment: {...Platform.environment, 'GDK_BACKEND': 'x11'},
  );
  unawaited(windowManager.process.stdout.drain<void>());
  unawaited(windowManager.process.stderr.drain<void>());
  try {
    await withMatrixAcceptance('bloat-linux-notifications-', (fixture) async {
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
      // The main room requests a sound through Matrix push rules; the other
      // room notifies quietly.
      final record = object(await alice.call('record'));
      final token =
          object(
                object(readJsonString(record['session'] as String))['session'],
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
      final proxy = await FaultProxy.create(
        fixture.server.url,
        controlSecret: randomHex(32),
        setupRoom: (value) async {
          if (value['kind'] != 'send') {
            throw const ToolFailure('Unknown notification control');
          }
          final room = value['other'] == true ? other : clients.room,
              n = ((value['count'] as num?)?.toInt() ?? 1).clamp(1, 5);
          for (var i = 0; i < n; i++) {
            await bob.call(
              'send',
              args: {'room': room, 'body': 'Notification fixture ${++count}'},
            );
          }
          return {'count': count};
        },
      );
      try {
        final calls = '${fixture.root}/notification-server.jsonl';
        final service = File(
          '${fixture.root}/org.freedesktop.Notifications.service',
        );
        await service.writeAsString(
          '[D-BUS Service]\nName=org.freedesktop.Notifications\n'
          'Exec=$server --record $calls\n',
        );
        String? result;
        await fixtureRun(
          [
            Platform.resolvedExecutable,
            atRoot('tool/linux_private_session.dart'),
            '--service',
            service.path,
            '--',
            'flutter',
            'test',
            'integration_test/linux_notifications_test.dart',
            '-d',
            'linux',
          ],
          environment: fixture.environment({
            'BLOAT_TEST_SERVER': proxy.url,
            'BLOAT_TEST_OTHER_ROOM': other,
            'BLOAT_TEST_CONTROL': proxy.controlSecret!,
            'BLOAT_NOTIFICATION_RECORD': calls,
            'BLOAT_LINUX_NOTIFICATION_ACCEPTANCE': '1',
            'GDK_BACKEND': 'x11',
          }),
          directory: atRoot('apps/bloat'),
          timeout: const Duration(minutes: 20),
          requireFlutterCompletion: true,
          onLine: (line) {
            const marker = 'BLOAT_LINUX_NOTIFICATIONS_RESULT ';
            final index = line.indexOf(marker);
            if (index >= 0) result = line.substring(index + marker.length);
          },
        );
        stdout.writeln(result ?? '{"completed":false}');
        // A skipped or interrupted test leaves no completed report.
        if (result?.contains('"completed":true') != true) {
          throw const ToolFailure(
            'Linux notification acceptance did not complete.',
          );
        }
      } finally {
        await proxy.close();
      }
    });
  } finally {
    await windowManager.stop();
  }
});
