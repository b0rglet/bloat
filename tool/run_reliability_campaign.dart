/// Private resumable wall-time campaign. A failed case stops the campaign.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/managed_process.dart';
import 'lib/tool_runtime.dart';
import 'lib/desktop_acceptance.dart' show OwnedProcess;

const campaignCases =
    <({String name, List<String> arguments, Map<String, String> environment})>[
      (
        name: 'strict_limited_history',
        arguments: ['test', 'tool/test_limited_sync_history.dart'],
        environment: {},
      ),
      (
        name: 'limited_media_live',
        arguments: [
          'test',
          'tool/test_matrix_conditions.dart',
          '--name',
          'RealisticConditionsTests.test_sustained_encrypted_media_and_network_switch_recovery',
        ],
        environment: {'BLOAT_CONDITIONS_SYNC_LIMIT': '3'},
      ),
      (
        name: 'process_recovery',
        arguments: ['test', 'tool/matrix_process_tests.dart'],
        environment: {},
      ),
      (
        name: 'concurrent_threads',
        arguments: ['tool/test_matrix_threads.dart'],
        environment: {},
      ),
      (
        name: 'historical_media',
        arguments: ['tool/test_media_history.dart'],
        environment: {},
      ),
      (
        name: 'dendrite',
        arguments: ['test', 'tool/test_dendrite_compatibility.dart'],
        environment: {},
      ),
      (
        name: 'network_media_conditions',
        arguments: ['test', 'tool/test_matrix_conditions.dart'],
        environment: {},
      ),
    ];
Future<T> _withCampaignLock<T>(File file, Future<T> Function() action) async {
  if (!Platform.isWindows) return withFileLock(file, action);
  final guard = await file.open(mode: FileMode.append);
  try {
    try {
      await guard.lock(FileLock.exclusive);
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 33) rethrow; // ERROR_LOCK_VIOLATION
      throw const ToolFailure('Another reliability campaign owns this output.');
    }
    return await withManagedProcesses(action);
  } finally {
    await guard.close();
  }
}

Future<void> main(List<String> arguments) => toolMain(() async {
  final parser = ArgParser()
    ..addOption('seconds', defaultsTo: '7200')
    ..addOption('output', mandatory: true);
  final args = parser.parse(arguments);
  final seconds = int.parse(args['seconds'] as String);
  if (seconds < 1 || seconds > 24 * 3600) {
    throw const ToolFailure('Choose a bounded campaign of at most 24 hours.');
  }
  final output = await privateDirectory(
    Directory(args['output'] as String).absolute,
  );
  await _withCampaignLock(File('${output.path}/campaign.lock'), () async {
    final checkpoint = File('${output.path}/report.json');
    final report = await checkpoint.exists()
        ? Map<String, dynamic>.from(
            jsonDecode(await checkpoint.readAsString()) as Map,
          )
        : <String, dynamic>{
            'started': DateTime.now().toUtc().toIso8601String(),
            'test_seconds': 0.0,
            'runs': <dynamic>[],
            'completed': false,
          };
    Future<void> save() async {
      final temporary = File('${output.path}/report.json.tmp');
      await writePrivate(
        temporary,
        '${const JsonEncoder.withIndent('  ').convert(report)}\n',
      );
      await temporary.rename(checkpoint.path);
    }

    bool hasFailedTail() {
      final runs = report['runs'] as List;
      if (runs.isEmpty) return false;
      final last = runs.last as Map;
      return last['exit_code'] != 0 || last['timed_out'] != false;
    }

    // Wall time includes failed attempts. A failed final attempt must still be
    // retried when resuming after that attempt exhausted the requested budget.
    while ((report['test_seconds'] as num) < seconds || hasFailedTail()) {
      final runs = report['runs'] as List;
      var selected = 0;
      if (runs.isNotEmpty) {
        final last = runs.last as Map;
        selected = campaignCases.indexWhere((c) => c.name == last['case']);
        if (selected < 0) {
          throw const ToolFailure(
            'Campaign checkpoint contains an unknown case.',
          );
        }
        if (last['exit_code'] == 0 && last['timed_out'] == false) {
          selected = (selected + 1) % campaignCases.length;
        }
      }
      final test = campaignCases[selected],
          index = runs.length,
          log = File(
            '${output.path}/${runs.length.toString().padLeft(4, '0')}-${campaignCases[selected].name}.log',
          );
      final watch = Stopwatch()..start();
      var timedOut = false;
      final stream = log.openWrite();
      final process = await OwnedProcess.start(
        ['dart', ...test.arguments],
        environment: {
          ...Platform.environment,
          'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
          ...test.environment,
        },
        newSession: true,
      );
      final lines = process.lines.forEach(stream.writeln);
      int code;
      try {
        code = await process.exitCode.timeout(const Duration(seconds: 1800));
      } on TimeoutException {
        timedOut = true;
        process.kill(ProcessSignal.sigint);
        try {
          code = await process.exitCode.timeout(const Duration(seconds: 60));
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
          code = await process.exitCode.timeout(const Duration(seconds: 10));
        }
      } finally {
        await process.stop();
        await lines;
        await stream.close();
      }
      final elapsed = watch.elapsedMicroseconds / 1000000;
      runs.add({
        'case': test.name,
        'elapsed_seconds': elapsed,
        'exit_code': code,
        'timed_out': timedOut,
        'log': log.uri.pathSegments.last,
        'native_lock': jsonDecode(
          await File('${repoRoot.path}/packages/bloat_matrix/dnix.lock')
              .readAsString(),
        ),
      });
      report['test_seconds'] = (report['test_seconds'] as num) + elapsed;
      report['updated'] = DateTime.now().toUtc().toIso8601String();
      report['completed'] = false;
      await save();
      stdout.writeln(
        jsonEncode({
          'campaign_run': index,
          'case': test.name,
          'exit': code,
          'test_seconds': (report['test_seconds'] as num).round(),
          'passed': code == 0 && !timedOut,
        }),
      );
      if (code != 0 || timedOut) {
        throw const ToolFailure(
          'Reliability campaign stopped on a failing case.',
        );
      }
    }
    report['completed'] = true;
    await save();
    stdout.writeln('Reliability campaign completed: ${checkpoint.path}');
  });
});
