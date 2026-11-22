// Linux browser sign-in through the real application, the desktop's handler
// lookup and a real Matrix OAuth issuer (Tuwunel with MAS upstream identity).
//
// Everything runs in a private D-Bus session with a disposable keyring. A
// private desktop (XDG_CONFIG_HOME/XDG_DATA_DIRS) maps http/https to
// tool/linux_test_browser.dart and Bloat's callback scheme to a desktop entry
// for the test build, laid out like the installed one (D-Bus activation and
// Exec), so neither the user's browser nor their desktop entries are
// involved. Run on any display; the app window is shown.
//
//   --opener gio       the browser opens the callback through GIO, like
//                      Firefox (default); the session bus delivers it
//   --opener xdg-open  through xdg-open, like Chromium-family browsers
//   --desktop generic  hide the current desktop from xdg-open, as on Openbox,
//                      i3 or sway: it runs the entry's Exec, and the second
//                      Bloat process forwards the callback
//   --gvfs             a private GVfs daemon, as on GNOME (rewrites the
//                      callback URI before Bloat receives it)
import 'dart:ffi';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/desktop_acceptance.dart';
import 'lib/tool_runtime.dart';
import 'matrix_oauth_fixture.dart';

Future<void> main(List<String> arguments) => cli(() async {
  if (!Platform.isLinux) {
    throw const ToolFailure('This acceptance check runs on Linux.');
  }
  final parser = ArgParser()
    ..addOption('opener', allowed: ['gio', 'xdg-open'], defaultsTo: 'gio')
    ..addOption(
      'desktop',
      allowed: ['current', 'generic'],
      defaultsTo: 'current',
    )
    ..addFlag('gvfs', negatable: false);
  final ArgResults options;
  try {
    options = parser.parse(arguments);
  } on FormatException catch (error) {
    throw ToolFailure('${error.message}\n${parser.usage}', exitCode: 2);
  }
  final opener = options['opener'] as String;
  final generic = options['desktop'] == 'generic';
  final gvfs = options['gvfs'] as bool;
  final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';
  final bundle = atRoot('apps/bloat/build/linux/$arch/debug/bundle/bloat');
  await withTemporaryDirectory('bloat-linux-oauth-', (directory) async {
    final provider = await DelegatedAuthServer.create(
      Directory('$directory/provider'),
    );
    try {
      await provider.start();
      await provider.register();
      final state = await privateDirectory(Directory('$directory/browser'));
      await writePrivate(File('${state.path}/password'), provider.password);
      final applications = Directory('$directory/share/applications');
      await applications.create(recursive: true);
      final config = await privateDirectory(Directory('$directory/config'));
      await File(
        '${applications.path}/dev.slopbot.bloat.desktop',
      ).writeAsString(
        '[Desktop Entry]\nType=Application\nName=Bloat\nExec=$bundle %u\n'
        'DBusActivatable=true\nMimeType=x-scheme-handler/dev.slopbot.bloat;\n',
      );
      // Record at spawn time whether the UI was ready; Dart starts slowly.
      final launcher = File('${state.path}/browser.sh');
      await launcher.writeAsString(
        '#!/bin/sh\n'
        'phase=before\n'
        '[ -e "\$BLOAT_TEST_BROWSER_STATE/ready" ] && phase=after\n'
        'exec "${Platform.resolvedExecutable}" '
        '"${atRoot('tool/linux_test_browser.dart')}" "\$phase" "\$1"\n',
      );
      await Process.run('chmod', ['700', launcher.path]);
      await File('${applications.path}/bloat-test-browser.desktop')
          .writeAsString(
            '[Desktop Entry]\nType=Application\nName=Bloat test browser\n'
            'Exec=${launcher.path} %u\n'
            'MimeType=x-scheme-handler/http;x-scheme-handler/https;\n',
          );
      await File('${config.path}/mimeapps.list').writeAsString(
        '[Default Applications]\n'
        'x-scheme-handler/http=bloat-test-browser.desktop\n'
        'x-scheme-handler/https=bloat-test-browser.desktop\n'
        'x-scheme-handler/dev.slopbot.bloat=dev.slopbot.bloat.desktop\n',
      );
      final systemData =
          Platform.environment['XDG_DATA_DIRS'] ??
          '/usr/local/share:/usr/share';
      void report() {
        for (final name in ['opened', 'closed', 'completed', 'failed']) {
          final file = File('${state.path}/$name');
          if (file.existsSync()) {
            stdout.writeln(
              'Test browser $name: ${file.readAsStringSync().trim()}',
            );
          }
        }
      }

      try {
        await fixtureRun(
          [
            Platform.resolvedExecutable,
            atRoot('tool/linux_private_session.dart'),
            if (gvfs) '--gvfs',
            '--',
            'flutter',
            'test',
            'integration_test/browser_login_test.dart',
            '-d',
            'linux',
          ],
          directory: atRoot('apps/bloat'),
          environment: {
            ...Platform.environment,
            if (generic) ...{
              // Not a desktop xdg-open recognizes, and no session variables.
              'XDG_CURRENT_DESKTOP': 'Openbox',
              'XDG_SESSION_DESKTOP': '',
              'DESKTOP_SESSION': '',
              'GNOME_DESKTOP_SESSION_ID': '',
              'KDE_FULL_SESSION': '',
            },
            'BLOAT_TEST_BROWSER_OPENER': opener,
            'XDG_CONFIG_HOME': config.path,
            'XDG_DATA_DIRS': '$directory/share:$systemData',
            'BLOAT_TEST_BROWSER_STATE': state.path,
            'BLOAT_OAUTH_SERVER': provider.server.url,
            'BLOAT_OAUTH_CLIENT': provider.clientId,
            'BLOAT_OAUTH_RUN': randomHex(8),
          },
          timeout: const Duration(minutes: 15),
          requireFlutterCompletion: true,
          onLine: (line) async {
            if (line.contains('BLOAT_BROWSER_UI_READY')) {
              await File('${state.path}/ready').writeAsString('ready\n');
            }
          },
        );
      } finally {
        report();
      }
      String lines(String name) {
        final file = File('${state.path}/$name');
        return file.existsSync() ? file.readAsStringSync() : '';
      }

      // The cancelled attempt may end before it opens the browser.
      final launches = '\n'.allMatches(lines('opened')).length;
      requireTool(
        '\n'.allMatches(lines('completed')).length == 1 &&
            lines('failed').isEmpty,
        'The test browser did not complete exactly one provider sign-in.',
      );
      stdout.writeln(
        '{"passed":true,"browser_launches":$launches,"cancel":true,'
        '"desktop_handler":true,"opener":"$opener","desktop":'
        '"${generic ? 'generic' : 'current'}","gvfs":$gvfs,'
        '"private_keyring":true}',
      );
    } finally {
      await provider.close();
    }
  });
});
