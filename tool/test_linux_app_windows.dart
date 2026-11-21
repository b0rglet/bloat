// Settings in its own window in the real Linux release app: Ctrl+, opens it,
// a second request reuses it, the window manager's close and the in-window
// Done button close it, it reopens as the same window, and Ctrl+Q inside it
// quits the whole app. Run on a disposable X11 display with a window manager
// and xdotool (for example Xvfb with Openbox): it sends keys and clicks. The
// app runs in a private session with a disposable keyring.
//
//   flutter build linux --release   # in apps/bloat
//   DISPLAY=:N dart tool/test_linux_app_windows.dart
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/tool_runtime.dart';

const _settings = 'Bloat Settings';

Future<String> _xdotool(List<String> arguments) async {
  final result = await Process.run('xdotool', arguments);
  return (result.stdout as String).trim();
}

Future<List<String>> _visible(String title, {int? pid}) async {
  final output = await _xdotool([
    'search',
    '--onlyvisible',
    if (pid != null) ...['--pid', '$pid'],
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

Future<void> main() => cli(() async {
  if (!Platform.isLinux || Platform.environment['DISPLAY'] == null) {
    throw const ToolFailure(
      'Run on Linux with DISPLAY set to a disposable X11 display.',
    );
  }
  final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';
  final app = atRoot('apps/bloat/build/linux/$arch/release/bundle/bloat');
  requireTool(File(app).existsSync(), 'Build the Linux release app first.');
  final session = await Process.start(
    Platform.resolvedExecutable,
    [atRoot('tool/linux_private_session.dart'), '--', app],
    environment: {...Platform.environment, 'GDK_BACKEND': 'x11'},
  );
  final output = StringBuffer();
  session.stdout.listen((data) => output.write(String.fromCharCodes(data)));
  session.stderr.listen((data) => output.write(String.fromCharCodes(data)));
  int? pid;
  try {
    final main = await _until(
      () async {
        final found = (await _xdotool(['search', '--name', '^Bloat\$']))
            .split('\n');
        for (final window in found.where((w) => w.isNotEmpty)) {
          final owner = int.tryParse(await _xdotool(['getwindowpid', window]));
          if (owner != null &&
              (await _visible('Bloat', pid: owner)).contains(window)) {
            pid = owner;
            return window;
          }
        }
        return null;
      },
      'The main window did not appear.',
      timeout: const Duration(seconds: 60),
    );
    await Future<void>.delayed(const Duration(seconds: 3));
    Future<String> open() async {
      await _keys(main, 'ctrl', 'comma');
      return _until(
        () async => (await _visible(_settings)).firstOrNull,
        'Ctrl+, did not open Settings in its own window.',
      );
    }

    Future<void> closed(String how) async {
      await _until(
        () async => (await _visible(_settings)).isEmpty ? true : null,
        '$how did not close Settings.',
      );
      requireTool(
        Process.killPid(pid!, ProcessSignal.sigcont),
        '$how ended Bloat.',
      );
    }

    final settings = await open();
    requireTool(settings != main, 'Settings opened in the main window.');
    await Future<void>.delayed(const Duration(seconds: 1));
    await _keys(main, 'ctrl', 'comma');
    await Future<void>.delayed(const Duration(seconds: 1));
    requireTool(
      (await _visible(_settings)).length == 1,
      'A second request opened another Settings window.',
    );
    await _keys(settings, 'alt', 'F4');
    await closed('The window manager close');
    requireTool(
      await open() == settings,
      'Settings did not reopen as the same window.',
    );
    await Future<void>.delayed(const Duration(seconds: 1));
    await _xdotool(['windowactivate', '--sync', settings]);
    // Done sits at the bottom right of the 620x740 Settings window.
    await _xdotool([
      'mousemove',
      '--window',
      settings,
      '565',
      '705',
      'click',
      '1',
    ]);
    await closed('The Done button');
    final reopened = await open();
    await Future<void>.delayed(const Duration(seconds: 1));
    final started = DateTime.now();
    await _keys(reopened, 'ctrl', 'q');
    await _until(
      () async => Process.killPid(pid!, ProcessSignal.sigcont) ? null : true,
      'Ctrl+Q in Settings did not quit Bloat.',
      timeout: const Duration(seconds: 5),
    );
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
          .where((line) => line.contains('CRITICAL') || line.contains('rror'))
          .take(10)
          .join('\n'),
    );
    if (pid != null) Process.killPid(pid!, ProcessSignal.sigkill);
    rethrow;
  } finally {
    await session.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        session.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }
});
