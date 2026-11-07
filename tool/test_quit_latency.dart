// Actual headless Release AppKit quit -> process exit, followed by cold restore.
// The fixture vault and all credential exchange stay in private process pipes.
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/quit_fixture.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

Future<void> exerciseLatency(
  String executable,
  Map<String, String> environment,
  Directory output,
) async {
  final samples = <Map<String, dynamic>>[];
  // Separate accounts/servers keep repeated fresh logins below the fixture
  // homeserver's per-account login rate limit without weakening that limit.
  for (final mode in ['idle', 'typing', 'offline', 'large']) {
    await withPeerFixture('bloat-quit-latency-$mode-', (fixture) async {
      final proxy = await FaultProxy.create(fixture.server.url);
      try {
        for (final route in ['keyboard', 'menu']) {
          final path = '${fixture.root.path}/app-$mode-$route';
          final expected = mode == 'idle'
              ? null
              : 'Final draft before $route quit';
          String? account;
          for (final restoring in [false, true]) {
            stdout.writeln(
              'Preparing $mode $route ${restoring ? 'restored' : 'fresh'}.',
            );
            await proxy.setOnline(true);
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
                'server': proxy.url,
                'password': fixture.password,
                'path': path,
                'room': fixture.room,
                'mode': mode,
                'expectedDraft': expected,
                if (restoring) 'account': account,
              });
              final ready = (await host.next('ready'))['record'] as Map;
              if (ready['restored'] != restoring || ready['listener'] != true) {
                throw const ToolFailure(
                  'Quit fixture did not restore as expected.',
                );
              }
              account = ready['account'] as String;
              stdout.writeln('Ready; requesting $mode $route quit.');
              if (mode == 'offline') await proxy.setOnline(false);
              await host.send({'command': 'prepare'});
              await host.next('prepared');
              final elapsed = Stopwatch()..start();
              await host.send({'command': 'quit', 'route': route});
              final checkpoint = await host.next('checkpoint');
              final code = await host.process.exitCode.timeout(
                const Duration(seconds: 10),
              );
              elapsed.stop();
              if (code != 0 || checkpoint['saved'] != true) {
                throw const ToolFailure(
                  'Quit did not complete checked persistence.',
                );
              }
              final milliseconds = elapsed.elapsedMicroseconds / 1000;
              samples.add({
                'mode': mode,
                'route': route,
                'restored': restoring,
                'exit_ms': milliseconds,
              });
              stdout.writeln(
                '$mode $route ${restoring ? 'restored' : 'fresh'}: '
                '${milliseconds.toStringAsFixed(1)} ms',
              );
            } finally {
              await host.close();
            }
          }
        }
      } finally {
        await proxy.close();
      }
    });
  }
  final passed = samples.every((sample) => (sample['exit_ms'] as double) < 300);
  await File('${output.path}/results.json').writeAsString(
    prettyJson({
      'budget_ms': 300,
      'native_user_quit_deadline_ms': 200,
      'passed': passed,
      'samples': samples,
      'scope':
          'Release headless AppKit menu/key-equivalent through production '
          'QuitCoordinator and NativeBackend to process exit; cold encrypted '
          'workspace/SDK restore against loopback Matrix.',
      'limitations': [
        'RAM fixture vault; no OS Keychain or OAuth rotation delay.',
        'Unsandboxed test host; no visible UI or physical keyboard input.',
        'These cases require checked saves before the user deadline. Forced expiry during stalled saving is covered by test_quit_deadline.dart.',
        'Finite samples are not a hard real-time guarantee.',
      ],
    }),
  );
  if (!passed) {
    throw const ToolFailure(
      'A quit sample exceeded 300 ms; see .tools/quit-latency/results.json.',
    );
  }
}

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(
      'Usage: dart tool/test_quit_latency.dart (headless macOS Release)',
    );
    return;
  }
  if (arguments.isNotEmpty || !Platform.isMacOS) {
    throw const ToolFailure('Run dart tool/test_quit_latency.dart on macOS.');
  }
  final tools = BuildTools();
  await tools.locked(() => runQuitHost(tools, exercise: exerciseLatency));
});
