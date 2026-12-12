/// Runs the native MatrixRTC tests in `bloat_core` against a disposable
/// loopback stack (Tuwunel, LiveKit and the authorization service; see
/// rtc_fixture.dart). Disposable accounts share one password, which only
/// reaches the Rust test through its standard input. Nothing here uses the OS
/// Keychain or shows a prompt.
///
///   dart tool/run_native_call_tests.dart [--ios-simulator UDID] [FILTER]
///
/// With `--ios-simulator`, the tests are built for the iOS simulator and run
/// in that booted simulator, which shares this Mac's loopback network. The
/// matrix-js-sdk test stays on macOS: its Node client is a macOS program.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart' show fixtureSecret;
import 'rtc_fixture.dart';

const users = [
  'call_alice',
  'call_bob',
  'call_carol',
  'call_dave',
  'call_erin',
  'call_frank',
  'call_gina',
  'call_hank',
  'call_ivy',
  'call_jack',
  'call_kim',
  'call_leo',
];

Future<String> nodeDirectory() async {
  final path = File('${repoRoot.path}/.tools/matrix-js-interop/node.path');
  if (!await path.exists()) {
    throw const ToolFailure(
      'Set up matrix-js-sdk first: dart tool/setup_matrix_interop.dart',
    );
  }
  return (await path.readAsString()).trim();
}

/// Builds the library's tests for the iOS simulator and returns the test
/// program. Its own target directory, with line tables only, keeps it from
/// rebuilding the macOS artifacts and from growing by gigabytes of debug info.
Future<String> iosTestExecutable() async {
  final build = await Process.run(
    'cargo',
    [
      'test',
      '--manifest-path',
      'packages/bloat_matrix/rust/Cargo.toml',
      '--locked',
      '--lib',
      '--no-run',
      '--target',
      'aarch64-apple-ios-sim',
      '--message-format',
      'json-render-diagnostics',
    ],
    workingDirectory: repoRoot.path,
    environment: {
      ...Platform.environment,
      'CARGO_TARGET_DIR': '${repoRoot.path}/.tools/call-tests-ios-sim-target',
      'CARGO_PROFILE_DEV_DEBUG': 'line-tables-only',
    },
  );
  stderr.write(build.stderr);
  if (build.exitCode != 0) {
    throw ToolFailure(
      'Building the iOS simulator tests failed (exit ${build.exitCode}).',
    );
  }
  final executables = [
    for (final line in const LineSplitter().convert(build.stdout as String))
      if (line.startsWith('{'))
        if (jsonDecode(line) case {
          'reason': 'compiler-artifact',
          'executable': final String executable,
        })
          executable,
  ];
  if (executables.length != 1) {
    throw ToolFailure(
      'Expected one iOS simulator test program, found ${executables.length}.',
    );
  }
  return executables.single;
}

Future<void> main(List<String> arguments) async {
  final arguments_ = [...arguments];
  String? simulator;
  final flag = arguments_.indexOf('--ios-simulator');
  if (flag != -1) {
    if (flag + 1 >= arguments_.length) {
      throw const ToolFailure('--ios-simulator needs a simulator UDID.');
    }
    simulator = arguments_[flag + 1];
    arguments_.removeRange(flag, flag + 2);
  }
  if (arguments_.length > 1) {
    throw const ToolFailure(
      'Usage: dart tool/run_native_call_tests.dart [--ios-simulator UDID] [FILTER]',
    );
  }
  final filter = arguments_.isEmpty ? 'calls_fixture_' : arguments_.single;
  final executable = simulator == null ? null : await iosTestExecutable();
  final stack = await LocalRtcStack.start();
  try {
    final password = fixtureSecret(24);
    for (final user in users) {
      await stack.homeserver.register(user, password);
    }
    final environment = {
      'BLOAT_TEST_SERVER': stack.homeserverUrl,
      'BLOAT_TEST_LIVEKIT_URL': stack.livekitUrl,
      // Debug builds of the SDK's crypto futures need more than the default.
      'RUST_MIN_STACK': '8388608',
    };
    final testArguments = [filter, '--ignored', '--test-threads', '1'];
    final process = simulator == null
        ? await Process.start(
            'cargo',
            [
              'test',
              '--manifest-path',
              'packages/bloat_matrix/rust/Cargo.toml',
              '--lib',
              '--',
              ...testArguments,
            ],
            workingDirectory: repoRoot.path,
            environment: {
              ...Platform.environment,
              ...environment,
              // matrix-js-sdk as an independent participant
              // (setup_matrix_interop.dart).
              'BLOAT_TEST_JS_NODE': '${await nodeDirectory()}/bin/node',
              'BLOAT_TEST_JS_CLIENT':
                  '${repoRoot.path}/tool/matrix_js_client.mjs',
            },
          )
        : await Process.start(
            'xcrun',
            [
              'simctl',
              'spawn',
              simulator,
              executable!,
              ...testArguments,
              '--skip',
              'calls_fixture_matrix_js',
            ],
            workingDirectory: repoRoot.path,
            environment: {
              ...Platform.environment,
              for (final entry in environment.entries)
                'SIMCTL_CHILD_${entry.key}': entry.value,
            },
          );
    process.stdin.writeln(jsonEncode({'password': password}));
    await process.stdin.close();
    var passed = 0;
    final output = [
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            stdout.writeln(line);
            final match = RegExp(r'test result: ok\. (\d+) passed')
                .firstMatch(line);
            if (match != null) passed += int.parse(match.group(1)!);
          })
          .asFuture<void>(),
      process.stderr.listen(stderr.add).asFuture<void>(),
    ];
    final code = await process.exitCode.timeout(
      const Duration(minutes: 20),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    await Future.wait(output);
    if (code != 0 || passed == 0) {
      throw ToolFailure(
        'Native call tests failed (exit $code, $passed passed).',
      );
    }
  } finally {
    await stack.stop();
  }
}
