import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/transport_benchmark.dart';

int consume(TimelineUpdate value) => value.messages.fold(
  value.sequence,
  (sum, m) =>
      sum +
      m.body.length +
      m.id.length +
      m.senderName.length +
      m.timestampMs % 97,
);
Map<String, Object> stats(List<double> samples) {
  final sorted = [...samples]..sort();
  return {
    'samples': samples.length,
    'median_us': sorted[sorted.length ~/ 2],
    'p95_us':
        sorted[((sorted.length * .95).ceil() - 1).clamp(0, sorted.length - 1)],
  };
}

Future<void> main(List<String> args) async {
  final transport = ManualTransport();
  await ManualTransport.initialize();
  final rows = await transport.timeline(500, 120, 17);
  if (rows.messages.length != 500 ||
      rows.sequence != 17 ||
      rows.messages.first.senderName != 'User 0 🦀' ||
      transport.scalar(0xffffffff) != 0) {
    throw StateError('Native fixture validation failed.');
  }
  await transport.stream(500, 120, 256).take(1).drain<void>();
  if (args.contains('--verify-only')) {
    stdout.writeln('Manual native ABI fixtures and cancellation passed.');
    return;
  }
  final results = <Map<String, Object>>[];
  var checksum = 0;
  Future<void> measure(
    String name,
    Future<int> Function() operation, {
    int samples = 300,
  }) async {
    for (var i = 0; i < 30; i++) {
      checksum += await operation();
    }
    final times = <double>[];
    for (var i = 0; i < samples; i++) {
      final watch = Stopwatch()..start();
      checksum += await operation();
      watch.stop();
      times.add(watch.elapsedTicks * 1e6 / watch.frequency);
    }
    results.add({'workload': name, 'manual_ffi': stats(times)});
  }

  await measure('sync_scalar_10000_calls', () async {
    var result = 0;
    for (var i = 0; i < 10000; i++) {
      result += transport.scalar(i);
    }
    return result;
  }, samples: 100);
  await measure('async_unit', () async {
    await transport.empty();
    return 1;
  });
  for (final count in [50, 500]) {
    await measure(
      'bytes_${count}_messages',
      () async => (await transport.bytes(count, 120, 0)).length,
    );
    await measure(
      'typed_${count}_messages',
      () async => consume(await transport.timeline(count, 120, 0)),
    );
  }
  await measure(
    'typed_1000_rooms',
    () async =>
        (await transport.rooms(1000))
            .fold<int>(0, (sum, r) => sum + r.name.length + r.unreadCount),
  );
  await measure(
    'stream_32_batches_500_messages',
    () => transport
        .stream(500, 120, 32)
        .fold<int>(0, (sum, r) => sum ^ consume(r)),
    samples: 50,
  );
  stdout.writeln(
    const JsonEncoder.withIndent('  ').convert({
      'schema': 2,
      'utc': DateTime.now().toUtc().toIso8601String(),
      'dart': Platform.version,
      'os': Platform.operatingSystemVersion,
      'runtime':
          'Dart AOT; dnix source-built Rust release; production manual ABI',
      'checksum': checksum,
      'results': results,
    }),
  );
}
