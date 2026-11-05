import 'dart:io';
import 'dart:math';

import 'lib/desktop_acceptance.dart';
import 'lib/retention_diagnostics.dart';

Future<void> main(List<String> args) => cli(() async {
  requireTool(
    args.length == 2,
    'Usage: dart tool/capture_retention_cpu.dart LOG OUTPUT',
  );
  final output = args[1];
  Directory(output).createSync(recursive: true);
  final vm = await VmDiagnostic.wait(args[0]);
  final isolate = await vm.mainIsolate();
  await vm.rpc('setFlag', {'name': 'profiler', 'value': 'true'});
  writeJson('$output/interventions.json', {
    'cpu_profiler_enabled': true,
    'captures': 3,
  });
  for (var index = 0; index < 3; index++) {
    await Future<void>.delayed(const Duration(seconds: 10));
    final now = (await vm.rpc('getVMTimelineMicros'))['timestamp'] as int;
    writeJson(
      '$output/frames-$index.json',
      await vm.rpc('ext.bloat.retentionStats', {'isolateId': isolate}),
    );
    final samples = await vm.rpc('getCpuSamples', {
      'isolateId': isolate,
      'timeOriginMicros': max(0, now - 10000000),
      'timeExtentMicros': 10000000,
    });
    writeJson('$output/cpu-$index.json', samples);
    stdout.writeln('{"capture":$index,"samples":${samples['sampleCount']}}');
  }
});
