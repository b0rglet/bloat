/// Compare bounded native timeline retention using disposable encrypted rooms.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';

Future<void> main(List<String> arguments) => toolMain(() async {
  final options =
      (ArgParser()
            ..addOption(
              'output',
              defaultsTo: '.tools/timeline-cache/report.json',
            )
            ..addOption('history', defaultsTo: '500'))
          .parse(arguments);
  final history = int.parse(options['history'] as String);
  if (history < 100 || history > 500) {
    throw const ToolFailure('History must be 100–500 rows per encrypted room.');
  }
  final output = File(options['output'] as String);
  await fixturePrivateDirectory(output.parent);
  final results = <Map<String, dynamic>>[];
  Map<String, dynamic>? cancellation;
  await withPeerFixture('bloat-timeline-cache-', (fixture) async {
    final alice = fixture.clients.workers['alice']!;
    final bob = fixture.clients.workers['bob']!;
    final rooms = [fixture.room];
    for (var index = 1; index < 5; index++) {
      final room = await bob.call(
        'create_room',
        args: {
          'name': 'Timeline retention fixture $index',
          'invite': '@alice:${fixture.server.name}',
        },
      ) as String;
      await alice.call('join', args: {'room': room});
      rooms.add(room);
    }
    for (var index = 0; index < rooms.length; index++) {
      final room = rooms[index];
      await eventually(
        () async => ((await alice.call('state'))['rooms'] as List).any(
          (entry) => entry['id'] == room,
        ),
      );
      await alice.call('open', args: {'room': room});
      await bob.call(
        'seed',
        args: {'room': room, 'count': history, 'body_bytes': 2048},
        timeout: const Duration(seconds: 180),
      );
      var checks = 0;
      await eventually(() async {
        final rows = await alice.call('messages', args: {'room': room}) as List;
        final received = rows
            .where(
              (row) =>
                  row['kind'] == 'Text' &&
                  (row['body'] as String).startsWith('Navigation fixture '),
            )
            .length;
        if (received >= history) return true;
        if (++checks % 50 == 0) {
          stdout.writeln(
            'History ${index + 1}/5: $received/$history decrypted rows.',
          );
        }
        await alice.call('paginate', args: {'room': room});
        return false;
      }, timeout: const Duration(seconds: 90));
      stdout.writeln('Prepared encrypted history ${index + 1}/5.');
    }
    final executable = await buildWorker();
    for (final (capacity, cancellationOnly) in [
      (2, false),
      (3, false),
      (5, false),
      (3, true),
    ]) {
      final requests = <String, int>{};
      final proxy = await FaultProxy.create(
        fixture.server.url,
        onRequest: (category) =>
            requests.update(category, (count) => count + 1, ifAbsent: () => 1),
      );
      final worker = await Worker.start(
        executable,
        singleThread: cancellationOnly,
      );
      try {
        await worker.call(
          'login',
          args: {
            'server': proxy.url,
            'user': 'alice',
            'password': fixture.password,
            'path':
                '${fixture.root.path}/${cancellationOnly ? 'cancellation' : 'capacity-$capacity'}',
            'secret': fixtureSecret(32),
          },
        );
        await worker.call('start_sync');
        await eventually(
          () async => (await worker.call('state'))['state'] == 'Online',
        );
        await worker.call(
          'recover',
          args: {'key': fixture.clients.recovery['alice']},
          timeout: const Duration(seconds: 90),
        );
        await eventually(
          () async =>
              ((await worker.call('state'))['rooms'] as List).length >=
              rooms.length,
        );
        final configuration = {
          'capacity': capacity,
          'rooms': rooms,
          'history_count': history,
        };
        if (cancellationOnly) {
          cancellation = Map<String, dynamic>.from(
            await worker.call(
              'profile_timelines',
              args: {...configuration, 'stage': 'cancellation'},
              timeout: const Duration(seconds: 90),
            ) as Map,
          );
          stdout.writeln(
            'Verified unfinished initial-load cancellation and reuse.',
          );
          continue;
        }
        await worker.call(
          'profile_timelines',
          args: {...configuration, 'stage': 'prepare'},
          timeout: const Duration(minutes: 8),
        );
        requests.clear();
        final measurement = Stopwatch()..start();
        final measured = Map<String, dynamic>.from(
          await worker.call(
            'profile_timelines',
            args: {...configuration, 'stage': 'measure'},
            timeout: const Duration(minutes: 3),
          ) as Map,
        );
        measured['elapsed_ms'] = measurement.elapsedMilliseconds;
        measured['http_requests'] = Map<String, int>.of(requests);
        for (final phase in measured['phases'] as List) {
          final values =
              (phase['samples'] as List)
                  .map((sample) => sample['open_and_project_us'] as int)
                  .toList()
                ..sort();
          phase['median_open_and_project_us'] = values[values.length ~/ 2];
          phase['p95_open_and_project_us'] =
              values[((values.length - 1) * .95).ceil()];
          phase['max_open_and_project_us'] = values.last;
        }
        results.add(measured);
        stdout.writeln('Measured timeline capacity $capacity.');
      } finally {
        await worker.close();
        await proxy.close();
      }
    }
  });
  final report = {
    'workload': 'headless_encrypted_sdk_timeline_retention',
    'completed': true,
    'timestamp': DateTime.now().toUtc().toIso8601String(),
    'room_count': 5,
    'encrypted_messages_per_room': history,
    'body_padding_bytes': 2048,
    'worker_profile': 'cargo test (debug)',
    'measurement': 'Native timeline open plus initial message projection, excluding Flutter frames and IPC. ready_with_history_us includes benchmark pagination and 100 ms polling while restoring previously viewed history; it is not UI latency.',
    'memory': 'Fresh worker per capacity; RSS sampled after each open with ps, not a true peak or isolated cache allocation. Shared SDK event cache, crypto and allocator retention after cache release are included.',
    'network': 'Actual loopback proxy request categories during measured phases; initialization and history warmup excluded.',
    'results': results,
    'initial_load_cancellation': cancellation,
  };
  await fixturePrivateFile(
    output,
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln('Timeline cache report: ${output.path}');
});
