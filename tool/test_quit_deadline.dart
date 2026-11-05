// Production AppKit watchdog through actual child-process exit; no app build,
// Flutter engine, account, OS vault, visible window or physical keyboard input.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

Future<Map<String, Object>> exercise(
  String executable,
  String scenario,
  String route,
) async {
  final process = await Process.start(executable, [scenario, route]);
  var finished = false;
  final exited = process.exitCode.then((code) {
    finished = true;
    return code;
  });
  Future<void> stop() async {
    if (!finished) process.kill(ProcessSignal.sigkill);
    await exited;
  }

  registerToolCleanup(stop);
  final ready = Completer<void>();
  final records = <Map<String, dynamic>>[];
  final output = process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .forEach((line) {
        final record = jsonDecode(line) as Map<String, dynamic>;
        records.add(record);
        if (record['kind'] == 'ready') ready.complete();
      });
  final errors = process.stderr.transform(utf8.decoder).join();
  try {
    await Future.any([
      ready.future,
      exited.then<void>((_) {
        if (!ready.isCompleted) {
          throw const ToolFailure('Quit deadline fixture exited before ready.');
        }
      }),
    ]).timeout(const Duration(seconds: 10));
    final clock = Stopwatch()..start();
    process.stdin.writeln('start');
    await process.stdin.flush();
    final code = await exited.timeout(const Duration(seconds: 3));
    final milliseconds = clock.elapsedMicroseconds / 1000;
    await output;
    final diagnostics = await errors;
    void require(bool condition, String reason) {
      if (!condition) {
        throw ToolFailure(
          '$scenario/$route: $reason (${milliseconds.toStringAsFixed(2)} ms, exit $code). $diagnostics',
        );
      }
    }

    require(code == 0, 'child process failed');
    require(
      records.first['deadline_ms'] == 200,
      'unexpected production deadline',
    );
    final terminations = records.where((row) => row['kind'] == 'termination');
    if (scenario == 'pending-system') {
      require(
        terminations.isEmpty,
        'user quit reentered a pending termination',
      );
      require(
        records.any(
          (row) => row['kind'] == 'pending-user' && row['withdrawn'] == true,
        ),
        'pending system dialog was not withdrawn',
      );
    } else {
      require(
        terminations.length == 1,
        'expected one AppKit termination attempt',
      );
      require(
        terminations.single['user_initiated'] == (scenario != 'system'),
        'quit origin was misclassified',
      );
    }
    if (scenario == 'system' || scenario == 'reopen') {
      require(
        records.any((row) => row['kind'] == 'survived'),
        'checked/cancelled quit was forcibly terminated',
      );
      require(milliseconds >= 400, 'survival observation finished too early');
      if (scenario == 'reopen') {
        require(
          records.any((row) => row['kind'] == 'reopened'),
          'explicit reopen was not exercised',
        );
      }
    } else {
      // The 200 ms in-process deadline leaves 50 ms for IPC, scheduling and
      // observing actual process death in this independent parent.
      require(milliseconds < 250, 'actual process exit exceeded 250 ms');
      if (scenario == 'approved') {
        require(
          records.any((row) => row['kind'] == 'approved'),
          'checked exit was not exercised',
        );
      } else {
        require(
          milliseconds >= 150,
          'process exited before the watchdog window',
        );
      }
      if (scenario == 'repeated') {
        require(
          records.where((row) => row['kind'] == 'request').length == 3,
          'repeat requests were not exercised',
        );
      }
      if (scenario == 'restore') {
        require(
          records.any(
            (row) => row['kind'] == 'restored' && row['withdrawn'] == true,
          ),
          'automatic restore reopened the app during forced quit',
        );
      }
      if (scenario == 'finish') {
        require(
          records.any(
            (row) =>
                row['kind'] == 'finished' &&
                row['withdrawn'] == true &&
                row['user_initiated'] == true,
          ),
          'automatic finish cancelled the pending user quit',
        );
      }
    }
    stdout.writeln(
      '$scenario/$route: ${milliseconds.toStringAsFixed(2)} ms through actual process exit.',
    );
    return {
      'scenario': scenario,
      'route': route,
      'exit_ms': milliseconds,
      'exit_code': code,
    };
  } finally {
    await stop();
    await output;
    await errors;
    await process.stdin.close();
  }
}

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(
      'Usage: dart tool/test_quit_deadline.dart (account-free, offscreen macOS process tests)',
    );
    return;
  }
  if (arguments.isNotEmpty || !Platform.isMacOS) {
    throw const ToolFailure('Run on macOS with no arguments.');
  }
  final tools = BuildTools();
  final flutter = File(
    (await tools.output(['/usr/bin/which', 'flutter'])).trim(),
  ).resolveSymbolicLinksSync();
  final framework =
      '${File(flutter).parent.parent.path}/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64';
  final output = Directory('${tools.root.path}/.tools/quit-deadline');
  await output.create(recursive: true);
  final temporary = await output.createTemp('host-');
  registerToolCleanup(() => temporary.delete(recursive: true));
  final executable = '${temporary.path}/quit-deadline';
  await tools.run(
    [
      'xcrun',
      'swiftc',
      '-swift-version',
      '5',
      '-parse-as-library',
      '-F',
      framework,
      '-Xlinker',
      '-rpath',
      '-Xlinker',
      framework,
      'apps/bloat/macos/Runner/AppQuitPresentation.swift',
      'tool/native_quit_deadline.swift',
      '-o',
      executable,
    ],
    environment: {
      ...Platform.environment,
      'DEVELOPER_DIR':
          Platform.environment['DEVELOPER_DIR'] ??
          '/Applications/Xcode.app/Contents/Developer',
    },
  );
  final samples = <Map<String, Object>>[];
  for (final scenario in [
    'stalled',
    'blocked',
    'repeated',
    'reopen',
    'restore',
    'finish',
    'approved',
    'pending-system',
  ]) {
    for (final route in ['keyboard', 'menu']) {
      samples.add(await exercise(executable, scenario, route));
    }
  }
  samples.add(await exercise(executable, 'system', 'system'));
  await File('${output.path}/results.json').writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'passed': true,
      'native_deadline_ms': 200,
      'observed_exit_budget_ms': 250,
      'samples': samples,
      'scope': 'Production AppQuitPresentation, AppKit Cmd+Q key equivalent/menu, delayed termination reply and blocked main thread; independent parent measures actual child-process death.',
      'limitations': [
        'No Flutter engine, account, OS Keychain, visible window or physical input.',
        'Finite scheduling samples do not establish an OS hard real-time guarantee.',
      ],
    }),
  );
});
