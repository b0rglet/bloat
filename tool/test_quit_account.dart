// Account completion can overlap a quit request before the chat UI detaches.
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/quit_auth_fixture.dart';
import 'lib/tool_runtime.dart';
import 'lib/quit_fixture.dart' show QuitProbeHost, runQuitHost;

Future<void> exercise(
  String executable,
  Map<String, String> environment,
  Directory output,
) async {
  final samples = <Map<String, Object>>[];
  final acquisitions = <Map<String, dynamic>>[];
  final rotations = <Map<String, Object>>[];
  for (final historicalCleanup in [true, false]) {
    await withPeerFixture('bloat-acquisition-rotation-', (fixture) async {
      final auth = await QuitAuthFixture.create(
        fixture.server.url,
        strictRefreshTokens: true,
      );
      final hosts = <QuitProbeHost>[];
      final path = '${fixture.root.path}/app';
      Future<QuitProbeHost> start(Map<String, dynamic> config) async {
        final host = QuitProbeHost(
          await Process.start(
            executable,
            [],
            environment: environment,
            includeParentEnvironment: false,
          ),
        );
        hosts.add(host);
        await host.send(config);
        return host;
      }

      try {
        final seed = await start({
          'server': auth.url,
          'password': fixture.password,
          'path': path,
          'room': fixture.room,
          'mode': 'idle',
          'expectedDraft': null,
        });
        await seed.next('ready');
        await seed.send({'command': 'prepare'});
        await seed.next('prepared');
        await seed.send({'command': 'quit', 'route': 'system'});
        final checkpoint = await seed.next('checkpoint');
        if (await seed.process.exitCode != 0 || checkpoint['saved'] != true) {
          throw const ToolFailure('Could not prepare the rotation fixture.');
        }
        final account = auth.oauthAccount(
          (checkpoint['record'] as Map)['account'] as String,
        );
        auth.armed = true;
        final host = await start({
          'acquisitionRotation': historicalCleanup,
          'account': account,
          'path': path,
        });
        final result = Map<String, dynamic>.from(
          (await host.next('finished'))['record'] as Map,
        );
        final saved = result.remove('account') as String;
        final retainedRotation = auth.savedRotation(saved);
        final reopened = result['sameDeviceReopened'] == true;
        if (await host.process.exitCode != 0 || auth.refreshCalls < 1) {
          throw const ToolFailure(
            'The acquisition rotation was not exercised.',
          );
        }
        if (historicalCleanup
            ? retainedRotation ||
                  reopened ||
                  auth.rejectedRefreshCalls < 1 ||
                  result['checkpointChanged'] != false
            : !retainedRotation ||
                  !reopened ||
                  auth.rejectedRefreshCalls != 0 ||
                  result['checkpointChanged'] != true) {
          throw ToolFailure(
            historicalCleanup
                ? 'Historical cleanup did not expose the lost rotation.'
                : 'Failed-adoption cleanup did not preserve the final rotation.',
          );
        }
        rotations.add({
          'historical_cleanup': historicalCleanup,
          'strict_single_use_refresh': true,
          'refresh_calls': auth.refreshCalls,
          'rejected_refresh_calls': auth.rejectedRefreshCalls,
          'final_rotation_saved': retainedRotation,
          'same_device_reopened': reopened,
          'expectation_met': true,
        });
        stdout.writeln(
          historicalCleanup
              ? 'Historical cleanup: real SDK rotation lost and consumed refresh token rejected on reopen.'
              : 'Failed adoption: final real SDK rotation saved and same device reopened.',
        );
      } finally {
        for (final host in hosts.reversed) {
          await host.close();
        }
        await auth.close();
      }
    });
  }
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
      'rotations': rotations,
      'scope': 'Real SDK account acquisition failure/restore, unadopted-owner OAuth rotation checkpoint and logout/shutdown followed by quit before controller disposal, using a RAM vault and disposable loopback accounts.',
      'limitations': [
        'Rotation is forced before failed adoption, not during an encrypted workspace read.',
        'The historical negative control reproduces the old shutdown/dispose sequence in the test helper without replacing production source.',
      ],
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
