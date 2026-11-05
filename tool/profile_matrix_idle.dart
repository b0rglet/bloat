import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/profile_measurement.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final mode = Platform.environment['BLOAT_IDLE_BUILD_MODE'] ?? 'release';
    requireTool(
      ['release', 'profile'].contains(mode),
      'Invalid idle build mode.',
    );
    final output = await evidenceDirectory('performance', '-idle'),
        environment = desktopEnvironment();
    try {
      await withMatrixAcceptance('bloat-normal-idle-', (fixture) async {
        for (var index = 0; index < 100; index++) {
          await fixture.clients.workers['bob']!.call(
            'send',
            args: {'room': fixture.clients.room, 'body': 'Idle fixture $index'},
          );
        }
        environment.addAll(
          fixture.environment({
            'BLOAT_IDLE_PROBE': '1',
            'BLOAT_IDLE_SECONDS':
                Platform.environment['BLOAT_IDLE_SECONDS'] ?? '300',
          }),
        );
        await fixtureRun(
          [
            'flutter',
            'build',
            'macos',
            '--$mode',
            '--target=lib/dev/idle_probe.dart',
          ],
          environment: environment,
          directory: atRoot('apps/bloat'),
        );
        await assertFramework(mode, 'BLOAT_IDLE_PREPARED');
        final result = await measureProfile(
          commandArguments: [appBinary(mode)],
          environment: environment,
          prefix: 'BLOAT_IDLE_',
          output: output,
          seconds: int.parse(environment['BLOAT_IDLE_SECONDS']!),
        );
        requireTool(
          result.code == 0 &&
              result.markers.containsKey('start') &&
              result.markers.containsKey('end'),
          'The normal-binding idle probe did not complete.',
        );
        final start = object(result.markers['start']),
            end = object(result.markers['end']),
            filtered = measuredSamples(
              result.samples,
              object(result.markers['start']),
              object(result.markers['end']),
            );
        writeJson('$output/report.json', {
          'completed': true,
          'mode': mode,
          'workload': 'real_encrypted_matrix_idle',
          'binding': 'WidgetsFlutterBinding',
          'start': start,
          'end': end,
          'summary': resourceSummary(filtered),
          'resources': filtered,
          'native_lock': readJson(atRoot('packages/bloat_matrix/dnix.lock')),
        });
        stdout.writeln('Normal-binding idle report: $output');
      });
    } finally {
      await restoreNormalBuilds(environment, mode);
    }
  }),
);
