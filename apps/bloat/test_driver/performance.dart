import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

import 'cpu_profile.dart';

Future<void> main() async {
  final output = Directory(Platform.environment['BLOAT_PROFILE_OUTPUT']!);
  await output.create(recursive: true);
  final samples = <Map<String, Object>>[];
  final liveSamples = File('${output.path}/resources.ndjson').openWrite();
  Future<void>? sampling;
  Future<void> sample() async {
    final ps = await Process.run('/bin/ps', ['-axo', 'pid=,rss=,%cpu=,comm=']);
    if (ps.exitCode != 0) return;
    for (final line in (ps.stdout as String).split('\n')) {
      final match = RegExp(r'^\s*(\d+)\s+(\d+)\s+([\d.]+)\s+(.+)$')
          .firstMatch(line);
      if (match == null ||
          !match[4]!.endsWith('/Bloat.app/Contents/MacOS/Bloat')) {
        continue;
      }
      final sample = <String, Object>{
        'time': DateTime.now().toUtc().toIso8601String(),
        'pid': int.parse(match[1]!),
        'rss_kib': int.parse(match[2]!),
        // ps CPU is a recent process usage estimate, not an instantaneous counter.
        'cpu_percent': double.parse(match[3]!),
      };
      samples.add(sample);
      liveSamples.writeln(jsonEncode(sample));
      await liveSamples.flush();
    }
  }

  final timer = Timer.periodic(const Duration(seconds: 1), (_) {
    if (sampling != null) return;
    sampling = sample().whenComplete(() => sampling = null);
  });
  await integrationDriver(
    timeout: const Duration(hours: 2),
    writeResponseOnFailure: true,
    responseDataCallback: (data) async {
      timer.cancel();
      await sampling;
      await liveSamples.close();
      final processId = data?['pid'];
      final matching = samples.where((s) => s['pid'] == processId).toList();
      final machine = await Process.run('/usr/sbin/sysctl', [
        '-n',
        'machdep.cpu.brand_string',
      ]);
      final os = await Process.run('/usr/bin/sw_vers', ['-productVersion']);
      Map<String, Object> cpuProfiles = const {};
      if (data != null) {
        try {
          cpuProfiles = await captureCpuProfiles(
            output,
            data['intervals'] as List<dynamic>,
          );
        } catch (_) {
          // Preserve frame/resource evidence if an optional VM service capture
          // is unavailable after a long run. Never report invented samples.
          cpuProfiles = {'unavailable': true};
        }
      }
      final report = {
        ...?data,
        'machine': (machine.stdout as String).trim(),
        'macos': (os.stdout as String).trim(),
        'resources': matching,
        'resource_method': 'Host ps every second; whole-process RSS including Dart, Flutter engine and any in-process SDK. CPU is ps recent-usage estimate. Harness overhead included. Peer and server are separate processes.',
        'cpu_profiles': cpuProfiles,
      };
      await File('${output.path}/report.json').writeAsString(
        '${const JsonEncoder.withIndent('  ').convert(report)}\n',
      );
    },
  );
}
