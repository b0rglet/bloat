// Test the native notification backend against a private synthetic D-Bus.
// This runs on Darwin too; it does not establish Linux desktop GUI acceptance.
import 'dart:ffi';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

String _quote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.length == 1 && arguments.single == '--help') {
    stdout.writeln('Usage: dart tool/test_linux_notifications.dart [--nix]');
    return;
  }
  if ((!Platform.isMacOS && !Platform.isLinux) ||
      arguments.length > 1 ||
      arguments.any((value) => value != '--nix')) {
    throw const ToolFailure(
      'Run on macOS or Linux with an optional --nix argument.',
    );
  }
  final tools = BuildTools();
  if (arguments.contains('--nix')) {
    await tools.run([
      'nix-shell',
      '--extra-experimental-features',
      'nix-command flakes',
      '--option',
      'builders',
      '',
      '${tools.root.path}/tool/linux_native.nix',
      '--run',
      [
        Platform.resolvedExecutable,
        Platform.script.toFilePath(),
      ].map(_quote).join(' '),
    ]);
    return;
  }
  final output =
      '${tools.root.path}/.tools/linux-notifications-${Abi.current()}';
  await tools.run([
    'cmake',
    '-S',
    '${tools.root.path}/packages/desktop_services/linux/test',
    '-B',
    output,
    '-G',
    'Ninja',
    '-DCMAKE_BUILD_TYPE=Debug',
  ]);
  await tools.run([
    'cmake',
    '--build',
    output,
    '--target',
    'linux_notifications_test',
    'notification_gate_test',
  ]);
  await tools.run([
    'ctest',
    '--test-dir',
    output,
    '--output-on-failure',
    '--no-tests=error',
    '-R',
    '^(linux_notifications_test|notification_gate_test)\$',
  ]);
});
