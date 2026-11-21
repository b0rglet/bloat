// Settings in its own window in the real Linux release app: Ctrl+, opens it,
// a second request reuses it, the window manager's close and the in-window
// Done button close it, it reopens as the same window, and Ctrl+Q inside it
// quits the whole app. The test starts Xvfb and Openbox for its own input events.
// The app runs on a private session bus with a disposable keyring.
//
//   flutter build linux --release   # in apps/bloat
//   dart tool/test_linux_app_windows.dart
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/tool_runtime.dart';
import 'lib/managed_process.dart';
import 'linux_private_session.dart' show withPrivateLinuxSession;

const _settings = 'Bloat Settings';

Future<String> _xdotool(List<String> arguments) async {
  final result = await Process.run('xdotool', arguments);
  if (result.exitCode != 0 &&
      !(arguments.first == 'search' && result.exitCode == 1)) {
    throw ToolFailure('xdotool failed during ${arguments.first}.');
  }
  return (result.stdout as String).trim();
}

Future<List<String>> _visible(String title, int pid) async {
  final output = await _xdotool([
    'search',
    '--onlyvisible',
    '--all',
    '--pid',
    '$pid',
    '--name',
    '^$title\$',
  ]);
  return output.isEmpty ? [] : output.split('\n');
}

Future<T> _until<T>(
  Future<T?> Function() value,
  String failure, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final result = await value();
    if (result != null) return result;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw ToolFailure(failure);
}

Future<void> _keys(String window, String modifier, String key) async {
  await _xdotool(['windowactivate', '--sync', window]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await _xdotool([
    'keydown',
    '--delay',
    '60',
    modifier,
    'key',
    '--delay',
    '60',
    key,
    'keyup',
    modifier,
  ]);
}

Future<void> main(List<String> arguments) => cli(() async {
  if (!Platform.isLinux) {
    throw const ToolFailure('This window test requires Linux.');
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
      'Run dart tool/test_linux_app_windows.dart without arguments.',
    );
  }
  final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';
  final app = atRoot('apps/bloat/build/linux/$arch/release/bundle/bloat');
  requireTool(File(app).existsSync(), 'Build the Linux release app first.');
  await withPrivateLinuxSession((environment) async {
    final desktop = {
      ...environment,
      'GDK_BACKEND': 'x11',
      'GDK_SCALE': '1',
      'GDK_DPI_SCALE': '1',
      'XDG_CONFIG_HOME': '${environment['XDG_DATA_HOME']}/config',
      'XDG_CACHE_HOME': '${environment['XDG_DATA_HOME']}/cache',
    };
    final windowManager = await ManagedProcess.start(
      ['openbox'],
      directory: rootPath,
      groupWrapper: atRoot('tool/lib/process_group.dart'),
      newSession: false,
      environment: desktop,
    );
    unawaited(windowManager.process.stdout.drain<void>());
    unawaited(windowManager.process.stderr.drain<void>());
    final owner = await ManagedProcess.start(
      [app],
      directory: rootPath,
      groupWrapper: atRoot('tool/lib/process_group.dart'),
      newSession: false,
      environment: desktop,
    );
    final pid = owner.process.pid;
    final output = StringBuffer();
    owner.process.stdout.listen(
      (data) => output.write(String.fromCharCodes(data)),
    );
    owner.process.stderr.listen(
      (data) => output.write(String.fromCharCodes(data)),
    );
    try {
      final main = await _until(
        () async => (await _visible('Bloat', pid)).firstOrNull,
        'The main window did not appear.',
        timeout: const Duration(seconds: 60),
      );
      Future<String> open() async {
        // The GTK runner can reveal its window before Flutter's first frame.
        // Retry the idempotent shortcut until the Settings window is mapped.
        var nextShortcut = DateTime.now();
        return _until(
          () async {
            final settings = (await _visible(_settings, pid)).firstOrNull;
            if (settings != null) return settings;
            if (!DateTime.now().isBefore(nextShortcut)) {
              await _keys(main, 'ctrl', 'comma');
              nextShortcut = DateTime.now().add(const Duration(seconds: 10));
            }
            return null;
          },
          'Ctrl+, did not open Settings in its own window.',
          timeout: const Duration(seconds: 90),
        );
      }

      Future<void> closed(String how, {Future<void> Function()? click}) async {
        var nextClick = DateTime.now();
        await _until(
          () async {
            if ((await _visible(_settings, pid)).isEmpty) return true;
            // Software rendering may map the window before Done can take
            // input. Stop sending clicks as soon as the owned window hides.
            if (click != null && !DateTime.now().isBefore(nextClick)) {
              await click();
              nextClick = DateTime.now().add(const Duration(seconds: 5));
            }
            return null;
          },
          '$how did not close Settings.',
          timeout: Duration(seconds: click == null ? 15 : 90),
        );
        requireTool(owner.code == null, '$how ended Bloat.');
      }

      final settings = await open();
      requireTool(settings != main, 'Settings opened in the main window.');
      await Future<void>.delayed(const Duration(seconds: 1));
      await _keys(main, 'ctrl', 'comma');
      await Future<void>.delayed(const Duration(seconds: 1));
      requireTool(
        (await _visible(_settings, pid)).length == 1,
        'A second request opened another Settings window.',
      );
      await _keys(settings, 'alt', 'F4');
      await closed('The window manager close');
      requireTool(
        await open() == settings,
        'Settings did not reopen as the same window.',
      );
      await _xdotool(['windowactivate', '--sync', settings]);
      // Done sits at the bottom right of the 620x740 Settings window.
      await closed(
        'The Done button',
        click: () async {
          await _xdotool([
            'mousemove',
            '--window',
            settings,
            '565',
            '705',
            'click',
            '1',
          ]);
        },
      );
      final reopened = await open();
      await Future<void>.delayed(const Duration(seconds: 1));
      final started = DateTime.now();
      await _keys(reopened, 'ctrl', 'q');
      final code = await owner.exitCode.timeout(const Duration(seconds: 5));
      requireTool(code == 0, 'Ctrl+Q did not quit the fixture cleanly.');
      final quit = DateTime.now().difference(started).inMilliseconds;
      stdout.writeln(
        '{"passed":true,"separate_window":true,"reused":true,"wm_close":true,'
        '"done_button":true,"reopened_same_window":true,"ctrl_q_quit_ms":$quit}',
      );
    } catch (_) {
      stderr.writeln(
        output
            .toString()
            .split('\n')
            .where(
              (line) =>
                  line.contains('FATAL') ||
                  line.contains('CRITICAL') ||
                  line.contains('rror'),
            )
            .take(10)
            .join('\n'),
      );
      rethrow;
    } finally {
      await owner.stop();
      await windowManager.stop();
    }
  });
});
