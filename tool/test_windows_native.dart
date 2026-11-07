// Portable tests on every host; adds DPAPI/ACL/process handoff fixtures on Windows.
// OS toast/COM, crash recovery and application acceptance remain separate.
import 'dart:ffi';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('output')
            ..addOption('report'))
          .parse(arguments);
  if (args.rest.isNotEmpty ||
      (Platform.isWindows &&
          Abi.current() != Abi.windowsX64 &&
          Abi.current() != Abi.windowsArm64)) {
    stderr.writeln(
      'Use native Windows x64/ARM64 Dart and optional --output/--report paths.',
    );
    exitCode = 2;
    return;
  }
  final root = Directory.fromUri(Platform.script.resolve('../'));
  final output =
      args['output'] as String? ??
      '${root.path}/.tools/windows-native-${Abi.current()}';
  final commands = [
    [
      'cmake',
      '-S',
      '${root.path}/packages/desktop_services/windows/test',
      '-B',
      output,
      if (Platform.isWindows) ...[
        '-A',
        Abi.current() == Abi.windowsArm64 ? 'ARM64' : 'x64',
        '-DBLOAT_FLUTTER_SOURCE=${Platform.environment['BLOAT_FLUTTER_SOURCE'] ?? p.normalize(p.join(p.dirname(Platform.resolvedExecutable), '../../../..'))}',
      ],
    ],
    ['cmake', '--build', output, '--config', 'Release'],
    [
      'ctest',
      '--test-dir',
      output,
      '-C',
      'Release',
      '--output-on-failure',
      '--no-tests=error',
      if (args['report'] != null) ...[
        '--output-junit',
        args['report'] as String,
      ],
    ],
  ];
  for (final command in commands) {
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
    );
    await Future.wait([
      process.stdout.forEach(stdout.add),
      process.stderr.forEach(stderr.add),
    ]);
    final code = await process.exitCode;
    if (code != 0) {
      exitCode = code;
      return;
    }
  }
}
