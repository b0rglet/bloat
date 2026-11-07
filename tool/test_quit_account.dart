// Account completion can overlap a quit request before the chat UI detaches.
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'lib/quit_fixture.dart' show QuitProbeHost, runQuitHost;

Future<void> exercise(
  String executable,
  Map<String, String> environment,
  Directory output,
) async {
  final samples = <Map<String, Object>>[];
  final acquisitions = <Map<String, dynamic>>[];
  for (final scenario in ['vault-write', 'workspace-read']) {
    await withPeerFixture('bloat-account-acquisition-', (fixture) async {
      final host = QuitProbeHost(
        await Process.start(
          executable,
          [],
          environment: environment,
          includeParentEnvironment: false,
        ),
      );
      try {
        await host.send({
          'server': fixture.server.url,
          'password': fixture.password,
          'path': '${fixture.root.path}/app',
          'acquisitionFailure': scenario,
        });
        final result = Map<String, dynamic>.from(
          (await host.next('finished'))['record'] as Map,
        );
        final code = await host.process.exitCode;
        if (code != 0 ||
            result['scenario'] != scenario ||
            result['failurePreserved'] != true ||
            result['credentialsRetained'] != true ||
            result['storeRetained'] != true ||
            result['restored'] != true ||
            scenario == 'workspace-read' &&
                result['workspacePreserved'] != true) {
          throw ToolFailure('Account acquisition case failed: $scenario.');
        }
        acquisitions.add(result);
        stdout.writeln(
          '$scenario: original failure, retained store and session restore passed.',
        );
      } finally {
        await host.close();
      }
    });
  }
  for (final operation in ['logout', 'shutdown']) {
    for (final route in ['keyboard', 'menu']) {
      await withPeerFixture('bloat-quit-account-', (fixture) async {
        final host = QuitProbeHost(
          await Process.start(
            executable,
            [],
            environment: environment,
            includeParentEnvironment: false,
          ),
        );
        try {
          await host.send({
            'server': fixture.server.url,
            'password': fixture.password,
            'path': '${fixture.root.path}/app',
            'room': fixture.room,
            'mode': 'idle',
            'expectedDraft': null,
            'closeBeforeQuit': operation,
          });
          await host.next('ready');
          await host.send({'command': 'prepare'});
          await host.next('prepared');
          final clock = Stopwatch()..start();
          await host.send({'command': 'quit', 'route': route});
          final checkpoint = await host.next('checkpoint');
          final code = await host.process.exitCode;
          final ms = clock.elapsedMicroseconds / 1000;
          if (code != 0 || checkpoint['saved'] != true || ms >= 300) {
            throw ToolFailure(
              'Quit after $operation failed (exit $code, ${ms.toStringAsFixed(2)} ms).',
            );
          }
          if (operation == 'logout' &&
              (checkpoint['record'] as Map)['account'] != null) {
            throw const ToolFailure(
              'Signed-out account remained in the fixture vault.',
            );
          }
          samples.add({'operation': operation, 'route': route, 'exit_ms': ms});
          stdout.writeln(
            '$operation / $route: ${ms.toStringAsFixed(2)} ms to checked process exit.',
          );
        } finally {
          await host.close();
        }
      });
    }
  }
  await File('${output.path}/results.json').writeAsString(
    prettyJson({
      'passed': true,
      'budget_ms': 300,
      'samples': samples,
      'acquisitions': acquisitions,
      'scope': 'Real SDK account acquisition failure/restore and logout/shutdown followed by quit before controller disposal, using a RAM vault and disposable loopback accounts.',
    }),
  );
}

Future<void> main() => toolMain(() async {
  if (!Platform.isMacOS) {
    throw const ToolFailure('Run on macOS.');
  }
  final tools = BuildTools();
  await tools.locked(
    () => runQuitHost(tools, outputName: 'quit-account', exercise: exercise),
  );
});
