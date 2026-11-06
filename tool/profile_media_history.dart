/// Measure encrypted gallery metadata through the verified public native ABI.
library;

import 'dart:io';

import 'package:args/args.dart';

import 'lib/tool_runtime.dart';

Future<void> main(List<String> arguments) => toolMain(() async {
  final parser = ArgParser()
    ..addOption(
      'output',
      defaultsTo: '.tools/media-history-profile/report.json',
    )
    ..addFlag('help', abbr: 'h', negatable: false);
  final options = parser.parse(arguments);
  if (options['help'] as bool) {
    stdout.writeln(
      'Usage: dart tool/profile_media_history.dart [--output FILE]',
    );
    stdout.writeln(parser.usage);
    return;
  }
  if (options.rest.isNotEmpty) {
    throw const ToolFailure('Only --output is accepted.');
  }
  final output = File(options['output'] as String).absolute;
  await runChecked([
    'dart',
    'run',
    'tool/media_history_profile.dart',
    '--output',
    output.path,
  ], cwd: Directory('${repoRoot.path}/packages/bloat_matrix'));
});
