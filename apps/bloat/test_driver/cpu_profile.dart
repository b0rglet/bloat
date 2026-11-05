import 'dart:convert';
import 'dart:io';

import 'package:vm_service/vm_service.dart';
import 'package:vm_service/vm_service_io.dart';

/// Capture only sampled stacks/functions, never heap objects or event contents.
/// Called after the workload so service responses do not skew frame timings.
Future<Map<String, Object>> captureCpuProfiles(
  Directory output,
  List<dynamic> intervals,
) async {
  final http = Uri.parse(Platform.environment['VM_SERVICE_URL']!);
  final service = await vmServiceConnectUri(
    http
        .replace(
          scheme: http.scheme == 'https' ? 'wss' : 'ws',
          path: '${http.path.endsWith('/') ? http.path : '${http.path}/'}ws',
        )
        .toString(),
  );
  try {
    final vm = await service.getVM();
    final main = vm.isolates!.firstWhere((isolate) => isolate.name == 'main');
    final summaries = <String, Object>{};
    for (final interval in intervals.cast<Map<String, dynamic>>()) {
      final start = interval['start_micros'] as int;
      final end = interval['end_micros'] as int;
      final profile = await service.getCpuSamples(main.id!, start, end - start);
      final phase = interval['phase'] as String;
      await File('${output.path}/cpu-$phase.json')
          .writeAsString(jsonEncode(profile.toJson()));
      summaries[phase] = {
        'requested_origin_micros': start,
        'requested_extent_micros': end - start,
        ...summarizeCpu(profile),
      };
    }
    return summaries;
  } finally {
    await service.dispose();
  }
}

Map<String, Object> summarizeCpu(CpuSamples profile) {
  final functions = profile.functions ?? [];
  Map<String, Object?> entry(ProfileFunction function) => {
    'name': function.function?.name,
    'owner': function.function is FuncRef
        ? (function.function as FuncRef).owner?.name
        : null,
    'script': function.resolvedUrl,
    'inclusive_ticks': function.inclusiveTicks,
    'exclusive_ticks': function.exclusiveTicks,
  };
  final byInclusive = functions.toList()
    ..sort((a, b) => (b.inclusiveTicks ?? 0).compareTo(a.inclusiveTicks ?? 0));
  final byExclusive = functions.toList()
    ..sort((a, b) => (b.exclusiveTicks ?? 0).compareTo(a.exclusiveTicks ?? 0));
  return {
    'sample_count': profile.sampleCount ?? 0,
    'sample_period_micros': profile.samplePeriod ?? 0,
    'covered_origin_micros': profile.timeOriginMicros ?? 0,
    'covered_extent_micros': profile.timeExtentMicros ?? 0,
    'inclusive': byInclusive.take(40).map(entry).toList(),
    'dart_inclusive': byInclusive
        .where((function) => function.resolvedUrl?.isNotEmpty == true)
        .take(40)
        .map(entry)
        .toList(),
    'exclusive': byExclusive.take(40).map(entry).toList(),
  };
}
