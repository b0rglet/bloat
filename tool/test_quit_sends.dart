// User quit skips held send intake while already durable SDK queue entries survive.
import 'dart:async';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'test_quit_latency.dart' show QuitProbeHost, runQuitHost;

void require(bool value, String message) {
  if (!value) throw ToolFailure(message);
}

Future<void> exercise(
  String executable,
  Map<String, String> environment,
  Directory output,
) async {
  final samples = <Map<String, dynamic>>[];
  for (final mode in ['held', 'queued']) {
    for (final route
        in mode == 'held'
            ? ['keyboard', 'menu', 'system']
            : ['keyboard', 'menu']) {
      await withPeerFixture('bloat-quit-send-$mode-$route-', (fixture) async {
        final proxy = await FaultProxy.create(fixture.server.url);
        final children = <QuitProbeHost>[];
        final body = 'Quit send $mode $route';
        final expectedDraft = mode == 'held' && route != 'system' ? body : null;
        Future<QuitProbeHost> start({String? account}) async {
          final host = QuitProbeHost(
            await Process.start(
              executable,
              [],
              environment: environment,
              includeParentEnvironment: false,
            ),
          );
          children.add(host);
          await host.send({
            'server': proxy.url,
            'password': fixture.password,
            'path': '${fixture.root.path}/app',
            'room': fixture.room,
            'mode': 'typing',
            'expectedDraft': account == null ? body : expectedDraft,
            if (account == null) ...{
              'recovery': fixture.clients.recovery['alice'],
              'send': true,
              'holdSend': mode == 'held',
            } else
              'account': account,
          });
          await host.next('ready');
          return host;
        }

        try {
          final host = await start();
          await proxy.setOnline(false);
          await host.send({'command': 'prepare'});
          await host.next('prepared');
          var exited = false;
          unawaited(host.process.exitCode.then((_) => exited = true));
          final clock = Stopwatch()..start();
          await host.send({'command': 'quit', 'route': route});
          if (route == 'system') {
            await Future<void>.delayed(const Duration(milliseconds: 250));
            require(
              !exited,
              'Non-user termination unexpectedly abandoned send intake.',
            );
            await host.send({
              'command': 'control',
              'payload': {'action': 'release'},
            });
            await host.next('control');
          }
          final checkpoint = await host.next('checkpoint');
          final code = await host.process.exitCode.timeout(
            const Duration(seconds: 3),
          );
          final milliseconds = clock.elapsedMicroseconds / 1000;
          require(
            code == 0 && checkpoint['saved'] == true,
            'Quit did not finish local saving.',
          );
          final record = checkpoint['record'] as Map;
          require(
            record['userInitiated'] == (route != 'system'),
            'Quit origin was misclassified.',
          );
          if (route != 'system') {
            require(milliseconds < 300, 'User quit exceeded 300 ms.');
          }
          if (mode == 'held') {
            require(
              record['sendAcknowledged'] == (route == 'system'),
              'Held send intake did not follow quit policy.',
            );
          }
          await proxy.setOnline(true);
          final restored = await start(account: record['account'] as String);
          if (expectedDraft == null) {
            final timeout = Stopwatch()..start();
            while (true) {
              final messages = await fixture.bob.call(
                'messages',
                args: {'room': fixture.room},
              ) as List;
              if (messages
                      .where(
                        (row) => row['body'] == body && row['status'] == 'Sent',
                      )
                      .length ==
                  1) {
                break;
              }
              require(
                timeout.elapsed < const Duration(seconds: 30),
                'Durable queued message did not reach the peer after restart.',
              );
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
          }
          await restored.send({'command': 'quit', 'route': 'menu'});
          require(
            (await restored.next('checkpoint'))['saved'] == true,
            'Restored app failed to quit.',
          );
          require(
            await restored.process.exitCode == 0,
            'Restored app exited unsuccessfully.',
          );
          samples.add({
            'mode': mode,
            'route': route,
            'exit_ms': milliseconds,
            'user_initiated': route != 'system',
            'draft_restored': expectedDraft != null,
            'durable_send_delivered_after_restart': expectedDraft == null,
          });
          stdout.writeln(
            '$mode $route: ${milliseconds.toStringAsFixed(2)} ms to process exit; cold restore passed.',
          );
        } finally {
          for (final host in children.reversed) {
            await host.close();
          }
          await proxy.close();
        }
      });
    }
  }
  await File('${output.path}/results.json').writeAsString(
    prettyJson({
      'passed': true,
      'native_user_quit_deadline_ms': 200,
      'user_quit_budget_ms': 300,
      'samples': samples,
      'scope': 'Release AppKit Cmd+Q/menu flags user intent; pending controller send uses gated SDK intake. Actual encrypted workspace, durable SDK queue, process exit, cold restore and peer delivery are exercised.',
      'limitations': [
        'RAM vault and disposable loopback accounts; no OS Keychain or physical input.',
        'System route calls NSApplication.terminate directly, without simulating OS logout or shutdown.',
        'Held intake is injected before the SDK call; queued-send cases use the real SDK offline queue.',
        'An unacknowledged send may be lost on exit; preserved draft text is not an automatic resend.',
      ],
    }),
  );
}

Future<void> main(List<String> args) => toolMain(() async {
  if (args.length == 1 && {'--help', '-h'}.contains(args.single)) {
    stdout.writeln(
      'Usage: dart tool/test_quit_sends.dart (headless macOS Release)',
    );
    return;
  }
  if (args.isNotEmpty || !Platform.isMacOS) {
    throw const ToolFailure('Run on macOS without arguments.');
  }
  final tools = BuildTools();
  await tools.locked(
    () => runQuitHost(tools, outputName: 'quit-sends', exercise: exercise),
  );
});
