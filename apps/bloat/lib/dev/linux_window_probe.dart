// Run only in an isolated Linux X11 session using the runner test fixture.
// Flutter-only: no Bloat account, Matrix or credential-storage dependencies.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _desktop = MethodChannel('dev.slopbot.desktop_services/methods');
const _quit = MethodChannel('dev.slopbot.bloat/quit');
const _deadline = Duration(seconds: 30);
final _children = <Process>{};
final _checks = <String, Object?>{};
final _frameworkErrors = <String>[];
String _stage = 'startup';

void _check(String name, bool value) {
  _stage = name;
  _checks[name] = value;
  if (!value) throw StateError(name);
}

Future<void> _stop(Process child) async {
  child.kill();
  try {
    await child.exitCode.timeout(const Duration(seconds: 2));
  } on TimeoutException {
    child.kill(ProcessSignal.sigkill);
    await child.exitCode.timeout(const Duration(seconds: 2));
  }
}

Future<String> _output(Stream<List<int>> stream) async {
  final bytes = <int>[];
  await for (final chunk in stream) {
    if (bytes.length + chunk.length > 64 * 1024) {
      throw StateError('Probe child output exceeded its limit');
    }
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes, allowMalformed: true).trim();
}

Future<ProcessResult> _run(String executable, List<String> arguments) async {
  final child = await Process.start(executable, arguments);
  _children.add(child);
  try {
    final result = await Future.wait<Object>([
      child.exitCode,
      _output(child.stdout),
      _output(child.stderr),
    ], eagerError: true).timeout(_deadline);
    return ProcessResult(child.pid, result[0] as int, result[1], result[2]);
  } catch (_) {
    await _stop(child);
    rethrow;
  } finally {
    _children.remove(child);
  }
}

Future<String> _bus(
  String destination,
  String path,
  String method,
  List<String> arguments,
) async {
  final result = await _run('gdbus', [
    'call',
    '--session',
    '--dest',
    destination,
    '--object-path',
    path,
    '--method',
    method,
    ...arguments,
  ]);
  if (result.exitCode != 0) {
    throw StateError('D-Bus probe call failed: $method');
  }
  return result.stdout as String;
}

Future<String> _owner() => _bus(
  'org.freedesktop.DBus',
  '/org/freedesktop/DBus',
  'org.freedesktop.DBus.GetNameOwner',
  ['dev.slopbot.bloat'],
);

Future<void> _activate() async {
  // The secondary executable only flushes its asynchronous activation request.
  // This reply acknowledges that the primary's real GTK handler has run.
  await _bus(
    'dev.slopbot.bloat',
    '/dev/slopbot/bloat',
    'org.gtk.Application.Activate',
    ['{}'],
  );
}

Future<List<String>> _windows({bool visible = false, bool wait = false}) async {
  final result = await _run('xdotool', [
    'search',
    '--all',
    if (wait) '--sync',
    if (visible) '--onlyvisible',
    '--pid',
    '$pid',
    '--name',
    '^Bloat\$',
  ]);
  if (result.exitCode != 0 && !(result.exitCode == 1 && !wait)) {
    throw StateError('X11 window lookup failed');
  }
  final output = result.stdout as String;
  return output.isEmpty ? [] : output.split('\n');
}

Future<bool> _visible() async =>
    (await _desktop
        .invokeMapMethod<String, Object?>('window.state')
        .timeout(_deadline))!['visible'] ==
    true;

Future<void> _hidden(String stage) async {
  _check('${stage}_gtk_hidden', !await _visible());
  _check('${stage}_x_unmapped', (await _windows(visible: true)).isEmpty);
}

Future<String> _shown() async {
  final mapped = await _windows(visible: true, wait: true);
  _check('one_mapped_window', mapped.length == 1);
  _check('gtk_visible', await _visible());
  return mapped.single;
}

// The runner reveals a window that never draws after ten seconds. Hold the
// first frame indefinitely and require the original window to map anyway.
Future<void> _probeNoFrame(WidgetsBinding binding) async {
  final started = Stopwatch()..start();
  final initial = await _windows();
  _checks['initial_owned_windows'] = initial;
  _check('initial_windows_exist', initial.isNotEmpty);
  await _hidden('initial');
  _stage = 'reveal_fallback';
  final window = await _shown();
  _checks['revealed_after_ms'] = started.elapsedMilliseconds;
  _check('main_window_existed_before_reveal', initial.contains(window));
  _check('revealed_without_frame', !binding.firstFrameRasterized);
  // Dart starts after GTK activation, so this lower bound is conservative.
  _check('revealed_by_fallback', started.elapsed >= const Duration(seconds: 5));
  _check('no_framework_errors', _frameworkErrors.isEmpty);
}

// Shows the window, then never completes Flutter's app-exit request, like a
// quit waiting on a save or network request that does not finish. The harness
// sends Ctrl+Q or a window-manager close: the runner hides the window and its
// watchdog must end the process. (Flutter 3.47 runs Dart on the GTK thread on
// Linux, so an isolate that blocks its thread also blocks the close request.)
class _StalledExit with WidgetsBindingObserver {
  @override
  Future<AppExitResponse> didRequestAppExit() =>
      Completer<AppExitResponse>().future;
}

Future<void> _probeStalledQuit(WidgetsBinding binding) async {
  binding.addObserver(_StalledExit());
  binding.allowFirstFrame();
  await binding.waitUntilFirstFrameRasterized.timeout(_deadline);
  final window = await _shown();
  stdout.writeln('BLOAT_LINUX_WINDOWS_STALLED $window');
  await stdout.flush();
  await Future<void>.delayed(const Duration(minutes: 2));
  throw StateError('The quit watchdog did not end the process.');
}

Future<void> _probe(WidgetsBinding binding, String mode) async {
  if (mode == 'noframe') return _probeNoFrame(binding);
  if (mode == 'stalledquit') return _probeStalledQuit(binding);
  final reopened = Completer<void>();
  Object? reopenError;
  _quit.setMethodCallHandler((call) async {
    if (call.method == 'reopen') {
      try {
        await _quit.invokeMethod<void>('finish').timeout(_deadline);
      } catch (error) {
        reopenError = error;
      }
      if (!reopened.isCompleted) reopened.complete();
    }
    return null;
  });

  await binding.endOfFrame.timeout(_deadline);
  final owner = await _owner();
  final initial = await _windows();
  // GTK also owns hidden helper windows. Keep their full identity set stable,
  // then identify the actual main window by its mapping after the first frame.
  _checks['initial_owned_windows'] = initial;
  _check('initial_windows_exist', initial.isNotEmpty);
  await _hidden('initial');
  if (mode == 'normal') {
    final second = await _run(Platform.resolvedExecutable, []);
    _check('secondary_exited', second.exitCode == 0 && second.pid != pid);
    await _activate();
    _check('same_primary_owner', await _owner() == owner);
    final windows = await _windows();
    _check(
      'same_owned_windows',
      windows.length == initial.length && windows.every(initial.contains),
    );
    await _hidden('after_activation');
  } else {
    await _quit.invokeMethod<void>('begin').timeout(_deadline);
    _check(
      'quit_is_unarmed',
      await _quit.invokeMethod<bool>('userInitiated').timeout(_deadline) ==
          false,
    );
  }

  _stage = 'first_frame';
  binding.allowFirstFrame();
  await binding.waitUntilFirstFrameRasterized.timeout(_deadline);
  _checks['first_frame_rasterized'] = true;
  if (mode == 'withdrawn') {
    await _hidden('rendered_while_withdrawn');
    await _activate();
    await reopened.future.timeout(_deadline);
    _check('reopen_acknowledged', reopenError == null);
  }
  final window = await _shown();
  _check('main_window_existed_before_frame', initial.contains(window));
  _checks['main_window'] = window;
  _stage = 'minimize';
  final minimized = await _run('xdotool', ['windowminimize', '--sync', window]);
  _check(
    'minimized',
    minimized.exitCode == 0 && (await _windows(visible: true)).isEmpty,
  );
  await _activate();
  _check('same_window_after_restore', await _shown() == window);
  _check('same_owner_after_restore', await _owner() == owner);
  _check('no_framework_errors', _frameworkErrors.isEmpty);
}

Future<void> main() async {
  final mode =
      Platform.environment['BLOAT_LINUX_WINDOW_PROBE_MODE'] ?? 'normal';
  if (!Platform.isLinux ||
      !{'normal', 'withdrawn', 'noframe', 'stalledquit'}.contains(mode)) {
    stderr.writeln(
      'Use normal, withdrawn, noframe or stalledquit mode in an isolated Linux X11 session.',
    );
    exit(2);
  }
  final binding = WidgetsFlutterBinding.ensureInitialized();
  binding.deferFirstFrame();
  FlutterError.onError = (details) {
    _frameworkErrors.add(details.exceptionAsString());
    FlutterError.presentError(details);
  };
  runApp(const ColoredBox(color: Color(0xff202020)));
  Object? failure;
  try {
    await _probe(binding, mode);
  } catch (error) {
    failure = error;
  } finally {
    for (final child in _children.toList()) {
      await _stop(child);
    }
  }
  stdout.writeln(
    'BLOAT_LINUX_WINDOWS_RESULT ${jsonEncode({'mode': mode, 'passed': failure == null, 'stage': _stage, 'checks': _checks, if (failure != null) 'error': '$failure'})}',
  );
  await stdout.flush();
  if (failure != null) exit(2);
  await SystemNavigator.pop();
}
