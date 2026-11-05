import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/retention_diagnostics.dart';

Future<void> main(List<String> args) => cli(() async {
  requireTool(
    args.length == 2,
    'Usage: dart tool/capture_retention_allocations.dart LOG OUTPUT',
  );
  final output = args[1];
  Directory(output).createSync(recursive: true);
  final marker = await waitLogMarker(
    args[0],
    'BLOAT_RETENTION_END ',
    const Duration(seconds: 300),
  );
  final pid = marker['pid'] as int;
  await verifyDiagnosticProcess(pid, executable: true);
  for (final (name, command) in [
    (
      'stacks.txt',
      [
        'malloc_history',
        '$pid',
        '-callTree',
        '-noContent',
        '-invert',
        '-consolidateAllBySymbol',
      ],
    ),
    ('addresses.txt', ['heap', '--addresses=all', '--noContent', '-q', '$pid']),
    ('classes.txt', ['heap', '-s', '--noContent', '-q', '$pid']),
  ]) {
    await diagnosticCommand(command, '$output/$name', seconds: 45);
  }
  stdout.writeln(
    'Captured allocation stacks and class/address metadata without object contents.',
  );
});
