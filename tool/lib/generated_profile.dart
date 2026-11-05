import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'desktop_acceptance.dart';

Future<void> runGeneratedProfile({required bool history}) async {
  final name = history ? 'HISTORY' : 'SCALE',
      slug = history ? 'history-search' : 'ui-scale',
      target = history ? 'history_search' : 'scale';
  if (history) {
    final desktop = await commandJson([
      notificationHelper,
      '--capabilities',
    ], timeout: const Duration(seconds: 5));
    requireTool(
      desktop['desktopAvailable'] == true,
      'Foreground history profiling needs an unlocked desktop.',
    );
  }
  final output = await evidenceDirectory('performance', '-$slug');
  final environment = desktopEnvironment({
    'BLOAT_${name}_PROBE': '1',
    'BLOAT_${name}_SECONDS':
        Platform.environment['BLOAT_${name}_SECONDS'] ?? '60',
  });
  OwnedProcess? process;
  try {
    await fixtureRun(
      [
        'flutter',
        'build',
        'macos',
        '--release',
        '--target=lib/dev/${target}_probe.dart',
      ],
      environment: environment,
      directory: atRoot('apps/bloat'),
    );
    await assertFramework('release', 'BLOAT_${name}_PREPARED');
    process = await OwnedProcess.start(
      [appBinary('release')],
      environment: environment,
      credentials: false,
    );
    final owned = process,
        watchdog = Timer(
          Duration(
            seconds: int.parse(environment['BLOAT_${name}_SECONDS']!) + 180,
          ),
          () => owned.kill(ProcessSignal.sigkill),
        );
    final markers = <String, dynamic>{}, memory = <int>[];
    var stopped = false;
    Future<void>? sampler;
    Future<void> sample() async {
      while (!stopped) {
        try {
          final result = await command([
            'ps',
            '-p',
            '${owned.pid}',
            '-o',
            'rss=',
          ], timeout: const Duration(seconds: 3));
          memory.add(int.parse(result.stdout.toString().trim()));
        } catch (_) {
          break;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }

    try {
      await for (final line in owned.lines) {
        stdout.writeln(line);
        for (final stage in ['PREPARED', 'START', 'END']) {
          final prefix = 'BLOAT_${name}_$stage ';
          if (line.contains(prefix)) {
            markers[stage.toLowerCase()] = object(
              jsonDecode(line.split(prefix).last),
            );
            if (stage == 'PREPARED') {
              await foregroundProbe(
                object(markers['prepared'])['pid'] as int,
                output,
              );
            } else if (stage == 'START' && history) {
              sampler = sample();
            } else if (stage == 'END') {
              stopped = true;
            }
          }
        }
      }
      requireTool(
        await owned.exitCode == 0 && markers.containsKey('end'),
        'Normal-binding $slug probe did not complete.',
      );
    } finally {
      watchdog.cancel();
      stopped = true;
      await sampler;
      await owned.stop();
    }
    final report = <String, dynamic>{
      'completed': true,
      'mode': 'release',
      if (history)
        'scope': 'Generated app models; normal Flutter scheduling, room contexts and thread reveals; no network or crypto workload.'
      else ...{
        'workload': '1000 fixture rooms, 100000 virtual history, 500 displayed in each of ten active rooms; no Matrix account/network',
        'binding': 'WidgetsFlutterBinding',
      },
      ...markers,
      'native_lock': readJson(atRoot('packages/bloat_matrix/dnix.lock')),
    };
    if (history && memory.isNotEmpty) {
      report['rss_kib'] = {
        'samples': memory,
        'start': memory.first,
        'end': memory.last,
        'minimum': memory.reduce(min),
        'maximum': memory.reduce(max),
      };
    }
    if (!history) {
      final end = object(markers['end']);
      report['frame_budget'] = {
        for (final kind in ['builds', 'rasters'])
          kind:
              1 -
              (object(end[kind])['over_16667_micros'] as num) /
                  (object(end[kind])['count'] as num),
      };
    }
    writeJson('$output/report.json', report);
    stdout.writeln('Normal $slug report: $output');
  } finally {
    await process?.stop();
    await restoreNormalBuilds(environment, 'release', debug: !history);
  }
}
