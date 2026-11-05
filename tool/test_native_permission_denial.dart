import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'native_desktop_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final run = randomHex(6);
    final host = await NativeHost.start(
      await buildHost(),
      'Bloat Denial $run',
      'dev.slopbot.bloat.notification-denial.$run',
    );
    try {
      requireTool(
        object(await host.call('notifications.settings'))['permission'] ==
            'notDetermined',
        'The disposable identity is not a fresh permission request.',
      );
      final pending = host.begin('notifications.requestAuthorization');
      stdout.writeln('Fresh notification authorization requested.');
      final watch = Stopwatch()..start();
      var pressed = false, centerOpened = false;
      Map<String, dynamic> action = {};
      while (!pending.completed &&
          watch.elapsed < const Duration(seconds: 45)) {
        action = await host.ui(
          arguments: {
            'mode': 'notification',
            'allow': false,
            'openCenter': !centerOpened,
          },
        );
        centerOpened = action['opened_center'] == true || centerOpened;
        pressed = action['acted'] == true || pressed;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      final response = pending.completed ? await pending.future : null;
      if (response == null ||
          object(response['value'] ?? {})['permission'] != 'denied') {
        stdout.writeln(jsonEncode({'last_permission_action': action}));
      }
      requireTool(
        response != null &&
            object(response['value'] ?? {})['permission'] == 'denied',
        'First OS denial did not complete.',
      );
      requireTool(pressed, 'No real OS denial control was pressed.');
      watch.reset();
      requireTool(
        object(
              await host.call('notifications.requestAuthorization'),
            )['permission'] ==
            'denied',
        'Repeat authorization did not preserve denial.',
      );
      requireTool(
        watch.elapsed < const Duration(seconds: 3),
        'Repeat authorization unexpectedly waited for another prompt.',
      );
      await host.call('notifications.openSettings');
      watch.reset();
      Map<String, dynamic> settings = {};
      while (watch.elapsed < const Duration(seconds: 10)) {
        settings = await host.ui(arguments: {'mode': 'settings'});
        if (settings['fixture_settings'] == true) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      requireTool(
        settings['fixture_settings'] == true && settings['enabled'] == false,
        'The native Settings link did not open this denied app.',
      );
      requireTool(
        (await host.ui(
              arguments: {'mode': 'settings', 'close': true},
            ))['closed'] ==
            true,
        'Could not close the fixture Settings window.',
      );
      stdout.writeln(
        jsonEncode({
          'passed': true,
          'fresh_identity': true,
          'real_os_deny': true,
          'repeat_request_does_not_prompt': true,
          'correct_os_settings': true,
          'fixture_settings_closed': true,
        }),
      );
    } finally {
      await host.close();
    }
  }),
);
