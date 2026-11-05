import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'desktop_acceptance.dart';

class ProfileMeasurement {
  final markers = <String, dynamic>{};
  final samples = <Map<String, dynamic>>[];
  final inspections = <Map<String, dynamic>>[];
  int code = -1;
}

Future<ProfileMeasurement> measureProfile({
  required List<String> commandArguments,
  required Map<String, String> environment,
  required String prefix,
  required String output,
  required int seconds,
  bool inspectForeground = false,
}) async {
  final result = ProfileMeasurement();
  var stopped = false, recoveries = 0;
  final process = await OwnedProcess.start(
    commandArguments,
    environment: environment,
    directory: atRoot('apps/bloat'),
    newSession: true,
  );
  final watchdog = Timer(
    Duration(seconds: seconds + 600),
    () => process.kill(),
  );
  final resources = File('$output/resources.ndjson').openWrite();
  Object? samplingFailure;
  final sampler =
      (() async {
        while (!stopped) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (stopped) break;
          final start = result.markers['start'] as Map?;
          final pid = start?['pid'] as int?;
          if (pid == null) continue;
          final ps = await command([
            '/bin/ps',
            '-p',
            '$pid',
            '-o',
            'rss=,%cpu=,cputime=',
          ], checked: false);
          final entry = parseResourceSample(
            ps.stdout as String,
            pid,
            DateTime.now(),
          );
          if (entry == null) continue;
          if (inspectForeground && result.samples.length % 15 == 0) {
            try {
              final state = await commandJson([
                notificationHelper,
                '--capabilities',
              ], timeout: const Duration(seconds: 5));
              var valid =
                  state['desktopAvailable'] == true &&
                  state['frontmostPid'] == pid;
              final inspection = <String, dynamic>{
                'time': entry['time'],
                'desktop_available': state['desktopAvailable'],
                'foreground_matches': state['frontmostPid'] == pid,
                'frontmost_pid': state['frontmostPid'],
              };
              result.inspections.add(inspection);
              if (!valid &&
                  state['desktopAvailable'] == true &&
                  recoveries < 3 &&
                  environment['BLOAT_RETENTION_REQUIRE_FOREGROUND'] != '1') {
                recoveries++;
                final watch = Stopwatch()..start();
                await command([
                  notificationHelper,
                  '--activate',
                  '$pid',
                ], timeout: const Duration(seconds: 5));
                await Future<void>.delayed(const Duration(milliseconds: 200));
                final after = await commandJson([
                  notificationHelper,
                  '--capabilities',
                ], timeout: const Duration(seconds: 5));
                valid =
                    after['desktopAvailable'] == true &&
                    after['frontmostPid'] == pid;
                inspection.addAll({
                  'recovery_attempted': true,
                  'recovered': valid,
                  'recovery_seconds': watch.elapsedMicroseconds / 1e6,
                  'recovered_frontmost_pid': after['frontmostPid'],
                });
              }
              if (!valid) {
                File(environment['BLOAT_RETENTION_CANCEL_FILE']!)
                    .writeAsStringSync('Foreground desktop changed.');
              }
            } catch (_) {
              result.inspections.add({
                'time': entry['time'],
                'inspection_failed': true,
              });
              File(environment['BLOAT_RETENTION_CANCEL_FILE']!)
                  .writeAsStringSync('Could not verify the desktop.');
            }
            writeJson(
              '$output/foreground-inspections.json',
              result.inspections,
            );
          }
          result.samples.add(Map<String, dynamic>.from(entry));
          resources.writeln(jsonEncode(entry));
          await resources.flush();
        }
      })().catchError((Object error, StackTrace _) {
        samplingFailure = error;
        process.kill();
      });
  try {
    await for (final line in process.lines) {
      stdout.writeln(line);
      if (line.contains('${prefix}PREPARED ')) {
        final prepared = object(
          jsonDecode(line.split('${prefix}PREPARED ').last),
        );
        await foregroundProbe(prepared['pid'] as int, output);
      }
      for (final event in [
        'START',
        'END',
        'ABORTED',
        'MEDIA',
        'GROWTH',
        'FAILURE',
      ]) {
        final marker = '$prefix$event ';
        if (line.contains(marker)) {
          result.markers[event.toLowerCase()] = object(
            jsonDecode(line.split(marker).last),
          );
        }
      }
    }
    result.code = await process.exitCode;
  } finally {
    watchdog.cancel();
    stopped = true;
    await sampler;
    await resources.close();
    await process.stop();
  }
  requireTool(
    samplingFailure == null,
    'The resource sampler failed; the owned process was stopped.',
  );
  return result;
}
