import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

/// Native signing/Keychain regression test; no production credential accesses.
Future<void> main(List<String> arguments) async {
  exitCode = await reportTool(() async {
    if (arguments.isNotEmpty || !Platform.isMacOS) {
      throw const ToolFailure(
        'Run dart tool/test_macos_signing_identity.dart on macOS.',
      );
    }
    final tools = BuildTools();
    await tools.locked(() async {
      final parent = await privateDirectory(
        Directory('${tools.root.path}/.tools/local-signing-tests'),
      );
      final scratch = await parent.createTemp('run-');
      final log = File('${parent.path}/latest.log');
      final environment = {
        ...Platform.environment,
        'DEVELOPER_DIR':
            Platform.environment['DEVELOPER_DIR'] ??
            '/Applications/Xcode.app/Contents/Developer',
      };
      try {
        for (final entry in {
          'tool/macos_local_signing.swift': 'setup',
          'tool/native_macos_signing_identity_test.swift': 'test',
        }.entries) {
          await tools.run(
            [
              'xcrun',
              'swiftc',
              entry.key,
              '-o',
              '${scratch.path}/${entry.value}',
            ],
            environment: environment,
            quiet: true,
          );
        }
        await tools.logged(
          ['${scratch.path}/test', scratch.path],
          log,
          environment: environment,
        );
        stdout.writeln(
          'Local signing identity tests passed. '
          'Disposable Keychains removed; log: ${log.path}',
        );
      } finally {
        await scratch.delete(recursive: true);
      }
    });
  });
}
