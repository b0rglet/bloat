import 'dart:convert';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/retention_diagnostics.dart';

Future<void> main(List<String> args) => cli(() async {
  requireTool(
    args.length == 2,
    'Usage: dart tool/capture_retention_live_allocations.dart LOG OUTPUT',
  );
  final output = args[1];
  Directory(output).createSync(recursive: true);
  final deadline = Stopwatch()..start();
  Future<Map<String, dynamic>> marker(String name) => waitLogMarker(
    args[0],
    'BLOAT_RETENTION_$name ',
    const Duration(seconds: 600) - deadline.elapsed,
  );
  final pid = (await marker('START'))['pid'] as int;
  await verifyDiagnosticProcess(pid, stacks: true);
  Future<Map<String, (String, int)>> capture(String name) async {
    final path = '$output/$name.txt';
    await diagnosticCommand([
      'heap',
      '--addresses=all',
      '--noContent',
      '-q',
      '$pid',
    ], path);
    return parseAllocationCapture(File(path).readAsStringSync());
  }

  final before = await capture('addresses-start'), end = await marker('END');
  requireTool(end['pid'] == pid, 'The measured process changed.');
  final after = await capture('addresses-end');
  Map<int, int> counts(Map<String, (String, int)> values) {
    final result = <int, int>{};
    for (final (_, size) in values.values) {
      result[size] = (result[size] ?? 0) + 1;
    }
    return result;
  }

  final a = counts(before), b = counts(after);
  final deltas = [
    for (final size in {...a.keys, ...b.keys})
      {
        'size': size,
        'count_before': a[size] ?? 0,
        'count_after': b[size] ?? 0,
        'count_delta': (b[size] ?? 0) - (a[size] ?? 0),
        'bytes_delta': size * ((b[size] ?? 0) - (a[size] ?? 0)),
      },
  ]..sort((a, b) => b['bytes_delta']!.compareTo(a['bytes_delta']!));
  final sampled = <int>[];
  final summary = {
    'diagnostic_only': true,
    'no_contents_inspected': true,
    'cycles': end['cycles'],
    'deltas': deltas,
    'sampled_stack_sizes': sampled,
    'allocator_class_growth': classGrowth(before, after),
    'allocated_bytes_before': before.values.fold(
      0,
      (sum, entry) => sum + entry.$2,
    ),
    'allocated_bytes_after': after.values.fold(
      0,
      (sum, entry) => sum + entry.$2,
    ),
  };
  for (final row in deltas.where((row) => row['count_delta']! > 0).take(3)) {
    final candidates =
        after.entries
            .where(
              (entry) =>
                  entry.value.$2 == row['size'] &&
                  !before.containsKey(entry.key),
            )
            .map((entry) => entry.key)
            .toList()
          ..sort();
    if (candidates.isEmpty) continue;
    await diagnosticCommand(
      ['malloc_history', '$pid', candidates[candidates.length ~/ 2]],
      '$output/stack-${row['size']}.txt',
      seconds: 20,
    );
    sampled.add(row['size']!);
  }
  writeJson('$output/summary.json', summary);
  stdout.writeln(
    jsonEncode({
      'growing_size_groups': deltas.take(8).toList(),
      'sampled_stack_sizes': sampled,
    }),
  );
});
