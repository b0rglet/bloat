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
    final bin = await Directory('${root.path}/bin').create();
    final child = File('${bin.path}/dart');
    await child.writeAsString(r'''#!/bin/sh
printf '%s\n' "$*" >> "$BLOAT_CAMPAIGN_CALLS"
exit "$BLOAT_CAMPAIGN_EXIT"
''');
    PosixTools.instance.chmod(child.path, 0x1c0);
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
        '${repoRoot.path}/tool/run_reliability_campaign.dart',
        '--seconds',
        '1',
        '--output',
        root.path,
      ],
      workingDirectory: repoRoot.path,
      environment: {
        ...Platform.environment,
        'PATH': '${root.path}/bin:${Platform.environment['PATH'] ?? ''}',
        'BLOAT_CAMPAIGN_CALLS': calls.path,
        'BLOAT_CAMPAIGN_EXIT': '$childCode',
      },
      includeParentEnvironment: false,
    );
    final output = process.stdout.transform(utf8.decoder).join(),
        errors = process.stderr.transform(utf8.decoder).join();
    try {
      final code = await process.exitCode.timeout(const Duration(seconds: 20));
      return (code: code, output: await output, errors: await errors);
    } finally {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }

  Future<Map<String, dynamic>> report() async =>
      jsonDecode(await checkpoint.readAsString()) as Map<String, dynamic>;

  for (final timedOut in [false, true]) {
    test(
      'resuming an over-budget ${timedOut ? 'timed-out' : 'failed'} tail retries that same real child command',
      () async {
        await seed(code: timedOut ? 0 : 1, timedOut: timedOut);
        final result = await resume();
        expect(result.code, 0, reason: result.errors);
        expect(await calls.readAsLines(), ['tool/test_media_history.dart']);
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
    expect(await calls.readAsLines(), ['tool/test_media_history.dart']);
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
