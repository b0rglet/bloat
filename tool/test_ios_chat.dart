import 'dart:io';

import 'lib/tool_runtime.dart' show repoRoot;
import 'matrix_fixture.dart';

/// Runs the app against a disposable homeserver reachable by the iOS simulator.
/// Only a loopback port enters the build. The test creates its credentials in RAM.
Future<void> main(List<String> args) async {
  if (args.length != 1 || !Platform.isMacOS) {
    stderr.writeln('Usage on macOS: dart tool/test_ios_chat.dart SIMULATOR_ID');
    exitCode = 2;
    return;
  }
  final scratch = await Directory.systemTemp.createTemp('bloat-ios-chat-');
  final server = await LocalMatrixServer.create(scratch);
  try {
    await server.start();
    final test = await Process.start(
      '${repoRoot.path}/.fvm/flutter_sdk/bin/flutter',
      [
        'test',
        '--no-pub',
        '-d',
        args.single,
        '--reporter=expanded',
        '--dart-define=BLOAT_IOS_FIXTURE_PORT=${server.port}',
        'integration_test/ios_chat_test.dart',
      ],
      workingDirectory: '${repoRoot.path}/apps/bloat',
      mode: ProcessStartMode.inheritStdio,
    );
    exitCode = await test.exitCode;
  } finally {
    await server.stop();
    await scratch.delete(recursive: true);
  }
}
