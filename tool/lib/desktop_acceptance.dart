// Shared mechanics for explicit local desktop acceptance and diagnostic tools.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../fixture_credentials.dart';
import 'build_tools.dart';
import 'managed_process.dart';
import 'macos_artifact.dart';
import 'native_windows.dart';
import 'tool_runtime.dart';

String get rootPath => repoRoot.path;
String atRoot(String value) => '$rootPath/$value';
String get notificationHelper => atRoot(
  '.tools/notification-automation/Bloat Notification Automation.app/Contents/MacOS/BloatNotificationAutomation',
);
const profileBundle = 'dev.slopbot.bloat.profile-fixture';
const profileDisplayName = 'Bloat Profile Fixture';
const fixtureNameSetting = 'FLUTTER_XCODE_BLOAT_DISPLAY_NAME';
const fixtureBundleSetting = 'FLUTTER_XCODE_PRODUCT_BUNDLE_IDENTIFIER';
Map<String, String> profileEnvironment([
  Map<String, String> extra = const {},
]) => desktopEnvironment({
  ...extra,
  fixtureBundleSetting: profileBundle,
  fixtureNameSetting: profileDisplayName,
});

Map<String, String> desktopEnvironment([
  Map<String, String> extra = const {},
]) => {
  ...Platform.environment,
  'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
  'FLUTTER_MACOS_ARM64_ONLY': 'true',
  ...extra,
};
void privateToolFiles() {
  ensurePrivateUmask();
}

String randomHex(int bytes) => secureHex(bytes);
String timestamp() =>
    '${DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[-:]'), '').split('.').first}Z';
void requireTool(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

Map<String, dynamic> object(Object? value) =>
    Map<String, dynamic>.from(value as Map);
List<dynamic> array(Object? value) => value as List<dynamic>;
Map<String, dynamic> readJson(String path) =>
    object(jsonDecode(File(path).readAsStringSync()));
Map<String, dynamic> readJsonString(String value) => object(jsonDecode(value));
void writeJson(String path, Object? value, {bool pretty = true}) {
  File(path).parent.createSync(recursive: true);
  File(path).writeAsStringSync(
    '${(pretty ? const JsonEncoder.withIndent('  ') : const JsonEncoder()).convert(value)}\n',
  );
}

Future<String> evidenceDirectory(String category, [String suffix = '']) async {
  final directory = Directory(atRoot('.tools/$category/${timestamp()}$suffix'));
  requireTool(
    !await directory.exists(),
    'An evidence directory already exists for this timestamp.',
  );
  await directory.create(recursive: true);
  return directory.path;
}

Future<T> withTemporaryDirectory<T>(
  String prefix,
  Future<T> Function(String) action,
) async {
  final directory = await Directory.systemTemp.createTemp(prefix);
  try {
    return await action(directory.path);
  } finally {
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

Future<ProcessResult> command(
  List<String> arguments, {
  Map<String, String>? environment,
  String? directory,
  String? input,
  Duration timeout = const Duration(seconds: 60),
  bool checked = true,
  String? output,
}) => withManagedProcesses(() async {
  if (arguments.isEmpty) throw const ToolFailure('A command is required.');
  RandomAccessFile? file;
  if (output != null) {
    try {
      file = await File(output).open(mode: FileMode.write);
    } catch (_) {
      throw ToolFailure(
        'Could not open local command output: ${arguments.first}',
      );
    }
  }
  var failed = false;
  try {
    ManagedProcess owned;
    final startup = Platform.isWindows ? (Stopwatch()..start()) : null;
    try {
      owned = await ManagedProcess.start(
        arguments,
        directory: directory ?? rootPath,
        groupWrapper: atRoot('tool/lib/process_group.dart'),
        environment: environment,
        // ProcessResult.pid identifies this command itself, as with Process.run.
        newSession: false,
        windowsStartupTimeout: timeout,
      );
    } on TimeoutException {
      throw ToolFailure('Local command timed out: ${arguments.first}');
    } on ProcessInterrupted {
      rethrow;
    } catch (_) {
      throw ToolFailure('Could not execute local command: ${arguments.first}');
    }
    final process = owned.process;
    final stdoutBytes = <int>[], stderrBytes = <int>[];
    final stdoutIterator = StreamIterator(process.stdout);
    final stderrIterator = StreamIterator(process.stderr);
    var pendingWrite = Future<void>.value();
    Future<void> pipe(
      StreamIterator<List<int>> source,
      List<int> captured,
    ) async {
      while (await source.moveNext()) {
        final bytes = source.current;
        if (file == null) {
          captured.addAll(bytes);
        } else {
          final write = pendingWrite.then((_) async {
            await file!.writeFrom(bytes);
          });
          pendingWrite = write;
          await write;
        }
      }
    }

    Future<void> sendInput() async {
      if (input != null) process.stdin.write(input);
      await process.stdin.close();
    }

    final a = pipe(stdoutIterator, stdoutBytes);
    final b = pipe(stderrIterator, stderrBytes);
    final sent = sendInput();
    try {
      // The deadline starts before waiting for the child to read stdin or close
      // inherited stdout/stderr. All I/O futures have error handlers immediately.
      await owned.wait(
        Future.wait(
          [a, b, sent, owned.exitCode.then<void>((_) {})],
          eagerError: true,
        ).timeout(timeout - (startup?.elapsed ?? Duration.zero)),
      );
    } catch (error) {
      await owned.stop(grace: Duration.zero);
      await Future.wait([stdoutIterator.cancel(), stderrIterator.cancel()]);
      try {
        await Future.wait([a, b, sent]);
      } catch (_) {
        // Broken pipes after cancellation must not replace the original error.
      }
      if (error is ProcessInterrupted) rethrow;
      throw ToolFailure(
        error is TimeoutException
            ? 'Local command timed out: ${arguments.first}'
            : 'Local command I/O failed: ${arguments.first}',
      );
    }
    await owned.stop();
    final code = await owned.exitCode;
    final result = ProcessResult(
      process.pid,
      code,
      utf8.decode(stdoutBytes, allowMalformed: true),
      utf8.decode(stderrBytes, allowMalformed: true),
    );
    if (checked && code != 0) {
      throw ToolFailure(
        'Local command failed: ${arguments.first} (exit $code).',
      );
    }
    return result;
  } catch (_) {
    failed = true;
    rethrow;
  } finally {
    try {
      await file?.close();
    } catch (_) {
      if (!failed) {
        throw ToolFailure(
          'Could not close local command output: ${arguments.first}',
        );
      }
    }
  }
});

Future<Map<String, dynamic>> commandJson(
  List<String> args, {
  Map<String, String>? environment,
  String? input,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final result = await command(
    args,
    environment: environment,
    input: input,
    timeout: timeout,
  );
  try {
    return object(jsonDecode(result.stdout as String));
  } on FormatException {
    throw ToolFailure(
      'Local command did not return valid JSON: ${args.first}.',
    );
  }
}

Future<void> fixtureRun(
  List<String> args, {
  Map<String, String>? environment,
  String? directory,
  Duration? timeout,
  FutureOr<void> Function(String)? onLine,
  String? logPath,
  bool requireFlutterCompletion = false,
}) async {
  final process = await OwnedProcess.start(
    args,
    environment: environment,
    directory: directory,
    newSession: args.first == 'flutter',
  );
  final watchdog = timeout == null
      ? null
      : Timer(timeout, () => process.kill(ProcessSignal.sigkill));
  final log = logPath == null ? null : File(logPath).openWrite();
  var complete = false;
  try {
    await for (final line in process.lines) {
      stdout.writeln(line);
      log?.writeln(line);
      if (line.contains('All tests passed!')) complete = true;
      await onLine?.call(line);
    }
    final code = await process.exitCode;
    requireTool(
      code == 0 && (!requireFlutterCompletion || complete),
      'Local fixture failed or did not complete.',
    );
  } finally {
    watchdog?.cancel();
    await log?.close();
    await process.stop();
  }
}

class OwnedProcess {
  OwnedProcess._(this._owned, this.newSession) : process = _owned.process {
    final finished = _owned.exitCode.then((value) {
      code = value;
      return value;
    });
    exitCode = _owned.wait(finished);
    // Callers may consume lines before awaiting exitCode. Keep the cancellation
    // error handled until they reach that await.
    unawaited(
      exitCode.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    var remaining = 2;
    void done() {
      if (--remaining == 0) _lines.close();
    }

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_lines.add, onError: _lines.addError, onDone: done);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_lines.add, onError: _lines.addError, onDone: done);
  }
  static Future<OwnedProcess> start(
    List<String> args, {
    Map<String, String>? environment,
    String? directory,
    bool credentials = true,
    String? bundleIdentifier,
    bool newSession = false,
  }) async {
    final values =
        nativeWindowBuildEnvironment(args, environment) ??
        Map<String, String>.of(Platform.environment);
    final safe = credentials
        ? await secureEnvironment(
            values,
            bundleIdentifier:
                bundleIdentifier ??
                values[fixtureBundleSetting] ??
                'dev.slopbot.bloat',
          )
        : values;
    return OwnedProcess._(
      await ManagedProcess.start(
        args,
        directory: directory ?? rootPath,
        groupWrapper: atRoot('tool/lib/process_group.dart'),
        environment: safe,
        newSession: newSession,
      ),
      newSession,
    );
  }

  final ManagedProcess _owned;
  final Process process;
  final bool newSession;
  final _lines = StreamController<String>();
  late final Future<int> exitCode;
  int? code;
  int get pid => process.pid;
  bool get alive => code == null;
  Stream<String> get lines => _lines.stream;
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _owned.kill(signal);

  Future<void> stop({Duration timeout = const Duration(seconds: 10)}) =>
      _owned.stop(grace: timeout);
}

Future<void> assertFramework(
  String mode,
  String marker, {
  bool kernel = false,
}) async {
  final directory = atRoot(
    'apps/bloat/build/macos/Build/Products/${mode[0].toUpperCase()}${mode.substring(1)}/Bloat.app/Contents/Frameworks/App.framework/Versions/A',
  );
  final paths = [
    '$directory/App',
    if (kernel) '$directory/Resources/flutter_assets/kernel_blob.bin',
  ];
  requireTool(
    paths.any(
      (path) =>
          File(path).existsSync() &&
          latin1.decode(File(path).readAsBytesSync()).contains(marker),
    ),
    'Expected the isolated $marker fixture framework.',
  );
}

String appBinary(String mode) => atRoot(
  'apps/bloat/build/macos/Build/Products/${mode[0].toUpperCase()}${mode.substring(1)}/Bloat.app/Contents/MacOS/Bloat',
);

// Preserve private credential pipes and owned Flutter process groups when the
// shared artifact operation is used by desktop acceptance fixtures.
class _FixtureBuildTools extends BuildTools {
  @override
  Future<ProcessResult> run(
    List<String> arguments, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async {
    if (arguments.first == 'flutter') {
      await fixtureRun(
        arguments,
        directory: (cwd ?? root).path,
        environment: environment,
      );
      return ProcessResult(0, 0, '', '');
    }
    return command(
      arguments,
      directory: (cwd ?? root).path,
      environment: await secureEnvironment(
        environment ?? Platform.environment,
        bundleIdentifier:
            environment?[fixtureBundleSetting] ?? 'dev.slopbot.bloat',
      ),
    );
  }
}

Future<String> buildFixtureMacos(
  String mode, {
  required String target,
  List<String> arguments = const [],
  Map<String, String>? environment,
  Directory? sourceRoot,
}) => buildMacosArtifact(
  _FixtureBuildTools(),
  mode: mode,
  kind: MacosArtifactKind.fixture,
  arguments: [...arguments, '--target=$target'],
  environment: environment,
  sourceRoot: sourceRoot,
);

Future<void> restoreNormalBuilds(
  Map<String, String> environment,
  String mode, {
  bool debug = true,
  BuildTools? tools,
}) => withManagedProcessCleanup(() async {
  final context = tools ?? _FixtureBuildTools();
  Future<String> restore(String mode) => buildMacosArtifact(
    context,
    mode: mode,
    kind: MacosArtifactKind.application,
    arguments: const ['--target=lib/main.dart'],
    environment: environment[fixtureBundleSetting] == profileBundle
        ? (Map<String, String>.of(environment)
            ..remove(fixtureBundleSetting)
            ..remove(fixtureNameSetting))
        : environment,
  );
  try {
    await restore(mode);
  } finally {
    if (debug) {
      await restore('debug');
    }
  }
});

Future<void> foregroundProbe(int pid, String output) async {
  final observations = <String, dynamic>{'pid': pid, 'attempts': <Object?>[]};
  Future<bool> inspect() async {
    final state = await commandJson([
      notificationHelper,
      '--capabilities',
    ], timeout: const Duration(seconds: 5));
    (observations['attempts'] as List).add({
      'desktop_available': state['desktopAvailable'],
      'frontmost_pid': state['frontmostPid'],
    });
    return state['desktopAvailable'] == true && state['frontmostPid'] == pid;
  }

  await command([
    notificationHelper,
    '--activate',
    '$pid',
  ], timeout: const Duration(seconds: 5));
  await Future<void>.delayed(const Duration(milliseconds: 200));
  if (!await inspect()) {
    await command([
      '/usr/bin/osascript',
      '-e',
      'tell application "System Events" to set frontmost of (first application process whose unix id is $pid) to true',
    ], timeout: const Duration(seconds: 10));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    if (!await inspect()) {
      writeJson('$output/startup-focus.json', observations);
      throw ToolFailure('Could not foreground the owned profile app.');
    }
  }
  writeJson('$output/startup-focus.json', observations);
}

Map<String, Object>? parseResourceSample(String text, int pid, DateTime time) {
  final values = text.trim().split(RegExp(r'\s+'));
  if (values.length != 3) return null;
  var cpuSeconds = 0.0;
  for (final part in values[2].split(':')) {
    cpuSeconds = cpuSeconds * 60 + double.parse(part);
  }
  return {
    'time': time.toUtc().toIso8601String(),
    'rss_kib': int.parse(values[0]),
    'cpu_percent': double.parse(values[1]),
    'cpu_seconds': cpuSeconds,
    'pid': pid,
  };
}

List<Map<String, dynamic>> measuredSamples(
  List<Map<String, dynamic>> samples,
  Map<String, dynamic> start,
  Map<String, dynamic> end,
) => samples.where((sample) {
  final time = DateTime.parse(sample['time'] as String);
  return !time.isBefore(DateTime.parse(start['start'] as String)) &&
      !time.isAfter(DateTime.parse(end['end'] as String));
}).toList();
Map<String, dynamic> resourceSummary(
  List<Map<String, dynamic>> samples, {
  bool retention = false,
  int seconds = 0,
}) {
  requireTool(samples.length >= 2, 'Insufficient resource samples.');
  final rss = samples
      .map((sample) => (sample['rss_kib'] as num).toDouble())
      .toList();
  final elapsed =
      DateTime.parse(samples.last['time'] as String)
          .difference(DateTime.parse(samples.first['time'] as String))
          .inMicroseconds /
      1e6;
  requireTool(elapsed > 0, 'Resource samples do not span time.');
  final summary = <String, dynamic>{
    'sample_count': samples.length,
    'rss_start_mib': rss.first / 1024,
    'rss_end_mib': rss.last / 1024,
    'rss_peak_mib': rss.reduce(max) / 1024,
    'cpu_percent_from_accumulated_time':
        100 *
        ((samples.last['cpu_seconds'] as num) -
            (samples.first['cpu_seconds'] as num)) /
        elapsed,
  };
  if (retention) {
    double mean(Iterable<double> values) =>
        values.reduce((a, b) => a + b) / values.length;
    summary.addAll({
      'rss_min_mib': rss.reduce(min) / 1024,
      'rss_first_5min_mean_mib': mean(rss.take(300)) / 1024,
      'rss_last_5min_mean_mib': mean(rss.skip(max(0, rss.length - 300))) / 1024,
    });
    summary['rss_5min_windows'] = [
      for (var interval = 0; interval < seconds; interval += 300)
        ...(() {
          final group = <double>[];
          for (final sample in samples) {
            final age =
                DateTime.parse(sample['time'] as String)
                    .difference(DateTime.parse(samples.first['time'] as String))
                    .inMicroseconds /
                1e6;
            if (age >= interval && age < interval + 300) {
              group.add((sample['rss_kib'] as num) / 1024);
            }
          }
          return group.isEmpty
              ? <Object>[]
              : <Object>[
                  {
                    'start_seconds': interval,
                    'mean_mib': mean(group),
                    'min_mib': group.reduce(min),
                    'max_mib': group.reduce(max),
                  },
                ];
        })(),
    ];
  }
  return summary;
}

Future<void> diagnosticCommand(
  List<String> arguments,
  String output, {
  int seconds = 30,
}) => command(
  arguments,
  output: output,
  timeout: Duration(seconds: seconds),
).then((_) {});
Future<Map<String, dynamic>> waitLogMarker(
  String path,
  String marker,
  Duration timeout, {
  bool abort = true,
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < timeout) {
    for (final line
        in File(path).existsSync()
            ? File(path).readAsLinesSync()
            : <String>[]) {
      if (abort && line.contains('BLOAT_RETENTION_ABORTED ')) {
        throw ToolFailure('The owned diagnostic aborted.');
      }
      if (line.contains(marker)) {
        return object(
          jsonDecode(line.substring(line.indexOf(marker) + marker.length)),
        );
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  throw ToolFailure('The owned diagnostic did not complete.');
}

Future<void> cli(FutureOr<void> Function() action) => toolMain(action);
