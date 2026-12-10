/// Runs the native MatrixRTC tests in `bloat_core` against a disposable
/// loopback stack (Tuwunel, LiveKit and the authorization service; see
/// rtc_fixture.dart). Disposable accounts share one password, which only
/// reaches the Rust test through its standard input. Nothing here uses the OS
/// Keychain or shows a prompt.
///
///   dart tool/run_native_call_tests.dart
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

Future<void> main(List<String> arguments) async {
  final filter = arguments.isEmpty ? 'calls_fixture_' : arguments.first;
  final stack = await LocalRtcStack.start();
  try {
    final password = fixtureSecret(24);
    for (final user in users) {
      await stack.homeserver.register(user, password);
    }
    final process = await Process.start(
      'cargo',
      [
        'test',
        '--manifest-path',
        'packages/bloat_matrix/rust/Cargo.toml',
        '--lib',
        filter,
        '--',
        '--ignored',
        '--test-threads',
        '1',
      ],
      workingDirectory: repoRoot.path,
      environment: {
        ...Platform.environment,
        'BLOAT_TEST_SERVER': stack.homeserverUrl,
        'BLOAT_TEST_LIVEKIT_URL': stack.livekitUrl,
        // matrix-js-sdk as an independent participant (setup_matrix_interop.dart).
        'BLOAT_TEST_JS_NODE': '${await nodeDirectory()}/bin/node',
        'BLOAT_TEST_JS_CLIENT': '${repoRoot.path}/tool/matrix_js_client.mjs',
        // Debug builds of the SDK's crypto futures need more than the default.
        'RUST_MIN_STACK': '8388608',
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
            final match = RegExp(r'test result: ok\. (\d+) passed').firstMatch(line);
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
      throw ToolFailure('Native call tests failed (exit $code, $passed passed).');
    }
  } finally {
    await stack.stop();
  }
}
