// Real private-D-Bus protocol and app policy tests; no host notification bus.
// Linux desktop GUI/packaging acceptance remains a separate runtime check.
import 'dart:ffi';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

final _root = Directory.fromUri(Platform.script.resolve('../'));

String _quote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

Future<int> _run(String command, List<String> arguments) async {
  final process = await Process.start(
    command,
    arguments,
    workingDirectory: _root.path,
  );
  await Future.wait([
    process.stdout.forEach(stdout.add),
    process.stderr.forEach(stderr.add),
  ]);
  return process.exitCode;
}

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addFlag(
      'nix',
      negatable: false,
      help: 'Use the repository-pinned GIO/GTK/D-Bus/CMake toolchain.',
    )
    ..addOption(
      'output',
      help: 'Build directory (default: .tools/linux-native-ABI).',
    )
    ..addOption(
      'report',
      help: 'Directory for desktop-services.xml and runner.xml.',
    )
    ..addOption(
      'flutter-source',
      help:
          'Flutter source checkout for the optional real channel/codec suite.',
    )
    ..addFlag('help', negatable: false, abbr: 'h');
  try {
    final args = parser.parse(arguments);
    if (args['help'] as bool) {
      stdout.writeln(
        'dart tool/test_linux_native.dart [options]\n${parser.usage}',
      );
      return;
    }
    if (args.rest.isNotEmpty || (!Platform.isLinux && !Platform.isMacOS)) {
      throw const FormatException('Run on Linux or macOS with named options.');
    }
    final output = p.absolute(
      args['output'] as String? ??
          '${_root.path}/.tools/linux-native-${Abi.current()}',
    );
    final report = args['report'] as String?;
    final reportDirectory = report == null ? null : p.absolute(report);
    final installedSource = p.normalize(
      p.join(p.dirname(Platform.resolvedExecutable), '../../../..'),
    );
    final flutterSource =
        args['flutter-source'] as String? ??
        Platform.environment['BLOAT_FLUTTER_SOURCE'] ??
        (File(
              p.join(
                installedSource,
                'engine/src/flutter/shell/platform/linux/fl_value.cc',
              ),
            ).existsSync()
            ? installedSource
            : null);
    final source = flutterSource == null ? null : p.absolute(flutterSource);

    if (args['nix'] as bool) {
      final inner = [
        Platform.resolvedExecutable,
        Platform.script.toFilePath(),
        '--output',
        output,
        if (reportDirectory != null) ...['--report', reportDirectory],
        if (source != null) ...['--flutter-source', source],
      ];
      exitCode = await _run('nix-shell', [
        '--extra-experimental-features',
        'nix-command flakes',
        '--option',
        'builders',
        '',
        '${_root.path}/tool/linux_native.nix',
        '--run',
        inner.map(_quote).join(' '),
      ]);
      return;
    }

    if (reportDirectory != null) {
      await Directory(reportDirectory).create(recursive: true);
    }
    if (source == null) {
      stdout.writeln(
        'Running notification protocol and runner policy suites. '
        'Add --flutter-source for production channel/codec tests.',
      );
    }
    final suites = {
      'desktop-services': 'packages/desktop_services/linux/test',
      'runner': 'apps/bloat/linux/runner/test',
    };
    for (final suite in suites.entries) {
      final build = p.join(output, suite.key);
      final commands = [
        [
          'cmake',
          '-S',
          p.join(_root.path, suite.value),
          '-B',
          build,
          '-G',
          'Ninja',
          '-DCMAKE_BUILD_TYPE=Debug',
          if (suite.key == 'desktop-services')
            '-DBLOAT_FLUTTER_SOURCE=${source ?? ''}',
        ],
        ['cmake', '--build', build],
        [
          'ctest',
          '--test-dir',
          build,
          '--output-on-failure',
          '--no-tests=error',
          if (reportDirectory != null) ...[
            '--output-junit',
            p.join(reportDirectory, '${suite.key}.xml'),
          ],
        ],
      ];
      for (final command in commands) {
        final code = await _run(command.first, command.skip(1).toList());
        if (code != 0) {
          exitCode = code;
          return;
        }
      }
    }
  } on FormatException catch (error) {
    stderr.writeln('${error.message}\n${parser.usage}');
    exitCode = 2;
  } on ProcessException catch (error) {
    stderr.writeln('Native Linux checks could not run: ${error.message}');
    exitCode = 1;
  }
}
