@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';

void main() {
  late Directory root;
  late File calls, checkpoint;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-campaign-cli-');
    calls = File('${root.path}/calls');
    checkpoint = File('${root.path}/report.json');
    await Directory('${root.path}/tool/lib').create(recursive: true);
    await File('${repoRoot.path}/tool/lib/process_group.dart')
        .copy('${root.path}/tool/lib/process_group.dart');
    await Directory('${root.path}/packages/bloat_matrix')
        .create(recursive: true);
    await File('${root.path}/AGENTS.md').writeAsString('Disposable campaign.');
    await File('${repoRoot.path}/packages/bloat_matrix/dnix.lock')
        .copy('${root.path}/packages/bloat_matrix/dnix.lock');
    final campaign = repoRoot.uri.resolve('tool/run_reliability_campaign.dart');
    await File('${root.path}/tool/campaign.dart').writeAsString(
      'import ${jsonEncode(campaign.toString())} as campaign;\n'
      'Future<void> main(List<String> args) => campaign.main(args);',
    );
    await File('${root.path}/tool/test_media_history.dart').writeAsString(r'''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  final invocation = ['tool/${Platform.script.pathSegments.last}', ...args];
  await File(Platform.environment['BLOAT_CAMPAIGN_CALLS']!).writeAsString(
    '${jsonEncode(invocation)}\n', mode: FileMode.append);
  exitCode = int.parse(Platform.environment['BLOAT_CAMPAIGN_EXIT']!);
}
''');
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> seed({
    required int code,
    required bool timedOut,
    bool completed = false,
  }) => checkpoint.writeAsString(
    jsonEncode({
      'started': '2026-11-03T00:00:00Z',
      'test_seconds': 2.0,
      'runs': [
        {
          'case': 'historical_media',
          'elapsed_seconds': 2.0,
          'exit_code': code,
          'timed_out': timedOut,
        },
      ],
      'completed': completed,
    }),
  );

  Future<({int code, String output, String errors})> resume({
    int childCode = 0,
  }) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      [
        '--packages=${repoRoot.path}/.dart_tool/package_config.json',
        '${root.path}/tool/campaign.dart',
        '--seconds',
        '1',
        '--output',
        root.path,
      ],
      workingDirectory: root.path,
      environment: {
        ...Platform.environment,
        'PATH': [
          File(Platform.resolvedExecutable).parent.path,
          Platform.environment['PATH'] ?? '',
        ].join(Platform.isWindows ? ';' : ':'),
        'BLOAT_CAMPAIGN_CALLS': calls.path,
        'BLOAT_CAMPAIGN_EXIT': '$childCode',
      },
      includeParentEnvironment: false,
    );
    final output = process.stdout.transform(utf8.decoder).join(),
        errors = process.stderr.transform(utf8.decoder).join();
    try {
      // Includes starting both Dart processes. The campaign's own budget is
      // supplied separately by --seconds.
      final code = await process.exitCode.timeout(const Duration(seconds: 90));
      return (code: code, output: await output, errors: await errors);
    } finally {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }

  Future<Map<String, dynamic>> report() async =>
      jsonDecode(await checkpoint.readAsString()) as Map<String, dynamic>;

  Future<List<Object?>> invocations() async =>
      (await calls.readAsLines()).map(jsonDecode).toList();

  const expectedRetry = [
    ['tool/test_media_history.dart'],
  ];

  test('a competing Windows campaign cannot change the checkpoint', () async {
    await seed(code: 1, timedOut: false);
    final before = await checkpoint.readAsString();
    final lock = await File('${root.path}/campaign.lock')
        .open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      final result = await resume();
      expect(result.code, isNot(0));
      expect(result.errors, contains('Another reliability campaign'));
      expect(await checkpoint.readAsString(), before);
      expect(await calls.exists(), isFalse);
    } finally {
      await lock.close();
    }
  }, skip: !Platform.isWindows);

  for (final timedOut in [false, true]) {
    test(
      'resuming an over-budget ${timedOut ? 'timed-out' : 'failed'} tail retries that same real child command',
      () async {
        await seed(code: timedOut ? 0 : 1, timedOut: timedOut);
        final result = await resume();
        expect(result.code, 0, reason: result.errors);
        expect(await invocations(), expectedRetry);
        final saved = await report(), runs = saved['runs'] as List;
        expect(runs, hasLength(2));
        expect(runs.last['case'], 'historical_media');
        expect(runs.last['exit_code'], 0);
        expect(runs.last['timed_out'], false);
        expect(saved['test_seconds'] as num, greaterThan(2));
        expect(saved['completed'], true);
      },
    );
  }

  test('a failed retry remains incomplete and exits unsuccessfully', () async {
    await seed(code: 1, timedOut: false);
    final result = await resume(childCode: 17);
    expect(result.code, isNot(0));
    expect(await invocations(), expectedRetry);
    final saved = await report(), runs = saved['runs'] as List;
    expect(runs, hasLength(2));
    expect(runs.last['exit_code'], 17);
    expect(saved['completed'], false);
    expect(result.output, isNot(contains('Reliability campaign completed:')));
  });

  test(
    'a successful completed checkpoint returns without another child run',
    () async {
      await seed(code: 0, timedOut: false, completed: true);
      final result = await resume(childCode: 17);
      expect(result.code, 0, reason: result.errors);
      expect(await calls.exists(), false);
      final saved = await report();
      expect(saved['runs'], hasLength(1));
      expect(saved['completed'], true);
      expect(saved['test_seconds'], 2.0);
    },
  );
}
