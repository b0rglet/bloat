// Process quit must not await a real SDK OAuth refresh held at the server.
import 'dart:async';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/quit_auth_fixture.dart';
import 'lib/tool_runtime.dart';
import 'test_quit_latency.dart' show QuitProbeHost, runQuitHost;

void require(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

Future<Map> control(QuitProbeHost host, String action) async {
  await host.send({
    'command': 'control',
    'payload': {'action': action},
  });
  return (await host.next('control'))['record'] as Map;
}

Future<(Map, double)> quit(QuitProbeHost host, String route) async {
  await host.send({'command': 'prepare'});
  await host.next('prepared');
  final elapsed = Stopwatch()..start();
  await host.send({'command': 'quit', 'route': route});
  final checkpoint = await host.next('checkpoint');
  final code = await host.process.exitCode.timeout(const Duration(seconds: 3));
  final ms = elapsed.elapsedMicroseconds / 1000;
  require(
    code == 0 && checkpoint['saved'] == true,
    'Process quit failed (exit $code, saved ${checkpoint['saved'] == true}).',
  );
  require(
    ms < 300,
    'Process quit exceeded 300 ms (${ms.toStringAsFixed(2)} ms).',
  );
  return (checkpoint['record'] as Map, ms);
}

Future<void> exercise(
  String executable,
  Map<String, String> environment,
  Directory output,
) async {
  final samples = <Map<String, dynamic>>[];
  for (final route in ['keyboard', 'menu']) {
    await withPeerFixture('bloat-quit-refresh-$route-', (fixture) async {
      final auth = await QuitAuthFixture.create(fixture.server.url);
      final children = <QuitProbeHost>[];
      final base = <String, dynamic>{
        'server': auth.url,
        'password': fixture.password,
        'path': '${fixture.root.path}/app',
        'room': fixture.room,
        'mode': 'idle',
        'expectedDraft': null,
      };
      Future<QuitProbeHost> start(Map<String, dynamic> config) async {
        final host = QuitProbeHost(
          await Process.start(
            executable,
            [],
            environment: environment,
            includeParentEnvironment: false,
          ),
        );
        children.add(host);
        await host.send({...base, ...config});
        await host.next('ready');
        return host;
      }

      try {
        final seed = await start({});
        final (initial, _) = await quit(seed, route);
        final account = auth.oauthAccount(initial['account'] as String);
        final draft = 'Saved while refresh is blocked: $route';
        final active = await start({
          'account': account,
          'mode': 'typing',
          'writeDraft': true,
          'expectedRestoredDraft': null,
          'expectedDraft': draft,
        });
        auth.armed = true;
        auth.holdToken = true;
        await control(active, 'refresh');
        await auth.tokenRequested.future.timeout(const Duration(seconds: 20));
        final (saved, milliseconds) = await quit(active, route);
        require(
          !auth.releaseToken.isCompleted,
          'Test released refresh before process exit.',
        );
        require(
          !auth.savedRotation(saved['account'] as String),
          'Held refresh unexpectedly completed.',
        );

        // Only now let the issuer respond. The old process has already exited.
        // This fixture permits retrying the original refresh token on relaunch.
        auth.holdToken = false;
        auth.releaseToken.complete();
        final reopened = await start({
          'account': saved['account'],
          'expectedDraft': draft,
        });
        final restored = await control(reopened, 'authenticate');
        require(
          auth.refreshCalls >= 2,
          'Relaunch did not refresh automatically.',
        );
        require(
          auth.savedRotation(restored['account'] as String),
          'Relaunch did not save recovered credentials.',
        );
        await quit(reopened, route);
        samples.add({
          'route': route,
          'process_exit_ms': milliseconds,
          'refresh_response_held_until_after_exit': true,
          'cold_encrypted_draft_restore': true,
          'automatic_session_recovery': true,
        });
        stdout.writeln(
          '$route: ${milliseconds.toStringAsFixed(2)} ms through process exit with OAuth response still held; cold restore and automatic session recovery passed.',
        );
      } finally {
        for (final host in children.reversed) {
          await host.close();
        }
        await auth.close();
      }
    });
  }
  await File('${output.path}/results.json').writeAsString(
    prettyJson({
      'passed': true,
      'native_user_quit_deadline_ms': 200,
      'budget_ms': 300,
      'samples': samples,
      'scope': 'Release AppKit Cmd+Q/menu to actual process exit through production QuitCoordinator and NativeBackend while real SDK OAuth refresh waits on a loopback issuer.',
      'limitations': [
        'RAM fixture vault; no OS Keychain or visible app.',
        'Synthetic issuer permits reuse of the interrupted refresh token. Providers rejecting all saved tokens can require fresh interactive sign-in.',
        'No background helper. These successful samples complete checked local saves within the user quit deadline; expiry may interrupt pending writes.',
      ],
    }),
  );
}

Future<void> main(List<String> args) => toolMain(() async {
  if (args.length == 1 && {'--help', '-h'}.contains(args.single)) {
    stdout.writeln(
      'Usage: dart tool/test_quit_refresh.dart (headless macOS Release)',
    );
    return;
  }
  if (args.isNotEmpty || !Platform.isMacOS) {
    throw const ToolFailure('Run on macOS without arguments.');
  }
  final tools = BuildTools();
  await tools.locked(
    () => runQuitHost(tools, outputName: 'quit-refresh', exercise: exercise),
  );
});
