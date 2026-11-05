// Offscreen native presentation plus real encrypted persistence/cold restore.
import 'dart:async';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'test_quit_latency.dart' show QuitProbeHost, runQuitHost;

Future<void> exercise(
  String executable,
  Map<String, String> environment,
  Directory output,
) async {
  final samples = <Map<String, dynamic>>[];
  await withPeerFixture('bloat-quit-presentation-', (fixture) async {
    // Explicit user quit now has an enforced process deadline, exercised by
    // test_quit_deadline.dart. A system request retains checked persistence.
    for (final route in ['system']) {
      String? account;
      for (final restoring in [false, true]) {
        final host = QuitProbeHost(
          await Process.start(
            executable,
            [],
            environment: environment,
            includeParentEnvironment: false,
          ),
        );
        var exited = false;
        unawaited(host.process.exitCode.then((_) => exited = true));
        try {
          await host.send({
            'server': fixture.server.url,
            'password': fixture.password,
            'path': '${fixture.root.path}/app-$route',
            'room': fixture.room,
            'mode': 'typing',
            'expectedDraft': 'Draft retained through hidden $route quit',
            'presentation': true,
            if (restoring) 'account': account,
          });
          final ready = (await host.next('ready'))['record'] as Map;
          if (ready['restored'] != restoring) {
            throw const ToolFailure('Cold restore failed.');
          }
          account = ready['account'] as String;
          await host.send({'command': 'prepare'});
          await host.next('prepared');
          final clock = Stopwatch()..start();
          await host.send({'command': 'quit', 'route': route});
          final withdrawn = await host.next('withdrawn');
          final milliseconds = clock.elapsedMicroseconds / 1000;
          if (milliseconds >= 300 ||
              withdrawn['hidden'] != true ||
              withdrawn['prohibited'] != true) {
            throw const ToolFailure(
              'Native quit presentation exceeded its budget or stayed visible.',
            );
          }
          await Future<void>.delayed(const Duration(seconds: 2));
          if (exited) {
            throw const ToolFailure(
              'System quit discarded admitted critical work.',
            );
          }
          await host.send({
            'command': 'control',
            'payload': {'action': 'release'},
          });
          await host.next('control');
          final checkpoint = await host.next('checkpoint');
          final code = await host.process.exitCode.timeout(
            const Duration(seconds: 10),
          );
          if (code != 0 || checkpoint['saved'] != true) {
            throw const ToolFailure('Checked shutdown failed.');
          }
          samples.add({
            'route': route,
            'restored': restoring,
            'withdrawal_ms': milliseconds,
            'held_after_withdrawal_ms': 2000,
          });
          stdout.writeln(
            '$route ${restoring ? 'restored' : 'fresh'}: ${milliseconds.toStringAsFixed(2)} ms to withdrawal; checked save and exit passed.',
          );
        } finally {
          await host.close();
        }
      }
    }
  });
  await File('${output.path}/results.json').writeAsString(
    prettyJson({
      'budget_ms': 300,
      'passed': true,
      'samples': samples,
      'scope': 'Release AppKit system termination request, production AppQuitPresentation and QuitCoordinator, offscreen window withdrawal, held admitted work, real NativeBackend encrypted saves and cold restore. Explicit user quit deadlines are covered by test_quit_deadline.dart.',
      'limitations': [
        'No visible app, physical keyboard input or OS Keychain.',
        'A system request remains alive while critical work drains; no helper is launched.',
        'The system route calls NSApplication.terminate directly; it does not simulate OS logout or shutdown.',
        'Finite samples do not establish a hard real-time guarantee or Dock animation timing.',
      ],
    }),
  );
}

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(
      'Usage: dart tool/test_quit_presentation.dart (offscreen macOS Release)',
    );
    return;
  }
  if (arguments.isNotEmpty || !Platform.isMacOS) {
    throw const ToolFailure('Run on macOS with no arguments.');
  }
  final tools = BuildTools();
  await tools.locked(
    () =>
        runQuitHost(tools, outputName: 'quit-presentation', exercise: exercise),
  );
});
