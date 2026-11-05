/// Repeat strict encrypted live-history audits on fresh stores; stop on failure.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/tool_runtime.dart';

Future<void> main(List<String> arguments) => toolMain(() async {
  final parser = ArgParser()
    ..addOption('iterations', defaultsTo: '20')
    ..addOption('report', mandatory: true);
  final args = parser.parse(arguments),
      iterations = int.parse(parser.parse(arguments)['iterations'] as String);
  if (iterations < 1 || iterations > 100) {
    throw const ToolFailure('Choose 1–100 bounded iterations.');
  }
  final file = File(args['report'] as String);
  final report = <String, dynamic>{
    'started': DateTime.now().toUtc().toIso8601String(),
    'runs': <dynamic>[],
    'completed': false,
  };
  for (var index = 0; index < iterations; index++) {
    final limited = index.isOdd, watch = Stopwatch()..start();
    final process = await Process.start(
      'dart',
      [
        'test',
        'tool/test_matrix_conditions.dart',
        '--name',
        'RealisticConditionsTests.test_sustained_encrypted_media_and_network_switch_recovery',
        '--reporter',
        'expanded',
      ],
      workingDirectory: repoRoot.path,
      environment: {
        ...Platform.environment,
        'BLOAT_CONDITIONS_SYNC_LIMIT': limited ? '3' : '0',
      },
    );
    final out = stdout.addStream(process.stdout),
        err = stderr.addStream(process.stderr);
    await process.stdin.close();
    final code = await process.exitCode;
    await Future.wait([out, err]);
    (report['runs'] as List).add({
      'limited': limited,
      'passed': code == 0,
      'seconds': watch.elapsedMicroseconds / 1000000,
    });
    report['updated'] = DateTime.now().toUtc().toIso8601String();
    report['completed'] = index + 1 == iterations && code == 0;
    await writePrivate(
      file,
      '${const JsonEncoder.withIndent('  ').convert(report)}\n',
    );
    if (code != 0) throw const ToolFailure('Strict history repetition failed.');
  }
});
