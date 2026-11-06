// Portable tests on every host; adds DPAPI/ACL/process handoff fixtures on Windows.
// OS toast/COM, crash recovery and application acceptance remain separate.
import 'dart:ffi';
import 'dart:io';

Future<void> main() async {
  final root = Directory.fromUri(Platform.script.resolve('../'));
  final output = '${root.path}/.tools/windows-native-${Abi.current()}';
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
      ],
    ],
    ['cmake', '--build', output, '--config', 'Release'],
    ['ctest', '--test-dir', output, '-C', 'Release', '--output-on-failure'],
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
