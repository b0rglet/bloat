// Actual headless Release AppKit quit -> process exit, followed by cold restore.
// The fixture vault and all credential exchange stay in private process pipes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/matrix_probe.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

class QuitProbeHost {
  QuitProbeHost(this.process)
    : lines = StreamIterator(
        process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .where((line) => line.startsWith('{')),
      ),
      errors = process.stderr.drain<void>();

  final Process process;
  final StreamIterator<String> lines;
  final Future<void> errors;

  Future<void> send(Map<String, dynamic> command) async {
    process.stdin.writeln(jsonEncode(command));
    await process.stdin.flush();
  }

  Future<Map<String, dynamic>> next(String kind) async {
    Future<Map<String, dynamic>> receive() async {
      while (await lines.moveNext()) {
        final record = jsonDecode(lines.current) as Map<String, dynamic>;
        if (record['kind'] == 'stage' &&
            {
              'login',
              'restore',
              'rooms',
              'timeline',
              'workspace',
            }.contains(record['stage'])) {
          stdout.writeln('Fixture stage: ${record['stage']}');
          continue;
        }
        if (record['kind'] != kind) {
          // Do not include raw records: ready contains synthetic credentials.
          throw ToolFailure('Quit host did not reach $kind.');
        }
        return record;
      }
      throw ToolFailure('Quit host exited before $kind.');
    }

    try {
      return await receive().timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw ToolFailure('Quit host timed out before $kind.');
    }
  }

  Future<void> close() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await lines.cancel();
    await errors;
    try {
      await process.stdin.close();
    } catch (_) {}
  }
}

Future<void> runQuitHost(
  BuildTools tools, {
  String target = 'integration_test/quit_probe.dart',
  String outputName = 'quit-latency',
  Future<void> Function(
    String executable,
    Map<String, String> environment,
    Directory output,
  )?
  exercise,
}) async {
  final output = Directory('${tools.root.path}/.tools/$outputName');
  await output.create(recursive: true);
  final temporary = await output.createTemp('host-');
  final app = Directory('${temporary.path}/Quit Probe.app');
  final built =
      '${tools.root.path}/apps/bloat/build/macos/Build/Products/Release/Bloat.app';
  final application = Directory('${tools.root.path}/apps/bloat');
  final environment = {
    ...Platform.environment,
    'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
    'FLUTTER_MACOS_ARM64_ONLY': 'true',
  };
  final executable = '${app.path}/Contents/MacOS/QuitProbe';
  try {
    stdout.writeln('Building the headless Release quit fixture.');
    await tools.logged(
      [
        'flutter',
        'build',
        'macos',
        '--release',
        '--no-pub',
        '--target=$target',
      ],
      File('${output.path}/fixture-build.log'),
      cwd: application,
      environment: environment,
    );
    await tools.run(['bash', 'tool/finalize_macos_app.sh', built]);
    await tools.run(['codesign', '--verify', '--deep', '--strict', built]);
    await Directory('${app.path}/Contents/MacOS').create(recursive: true);
    await tools.run([
      '/usr/bin/ditto',
      '$built/Contents/Frameworks',
      '${app.path}/Contents/Frameworks',
    ]);
    await writePlist(File('${app.path}/Contents/Info.plist'), {
      'CFBundleIdentifier': 'dev.slopbot.bloat.quit-probe',
      'CFBundleName': 'Quit Probe',
      'CFBundleExecutable': 'QuitProbe',
      'CFBundlePackageType': 'APPL',
      'CFBundleVersion': '1',
      'LSUIElement': true,
    });
    final flutter = File(
      (await tools.output(['/usr/bin/which', 'flutter'])).trim(),
    ).resolveSymbolicLinksSync();
    final headers =
        '${File(flutter).parent.parent.path}/bin/cache/artifacts/'
        'engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64';
    await tools.run([
      'xcrun',
      'swiftc',
      '-swift-version',
      '5',
      '-parse-as-library',
      '-F',
      headers,
      '-Xlinker',
      '-rpath',
      '-Xlinker',
      '@executable_path/../Frameworks',
      '${tools.root.path}/tool/quit_probe_host.swift',
      '${tools.root.path}/apps/bloat/macos/Runner/AppQuitPresentation.swift',
      '-o',
      executable,
    ], environment: environment);
    // This disposable test host uses no OS vault and intentionally has no app
    // sandbox: its encrypted store lives in the fixture's private directory.
    final entitlements = File('${temporary.path}/host.entitlements');
    await writePlist(entitlements, {
      'com.apple.security.cs.disable-library-validation': true,
    });
    await tools.run([
      'codesign',
      '--force',
      '--sign',
      '-',
      '--entitlements',
      entitlements.path,
      '--timestamp=none',
      '--options',
      'runtime',
      app.path,
    ]);
    await tools.run(['codesign', '--verify', '--deep', '--strict', app.path]);
    if (exercise != null) {
      await exercise(executable, environment, output);
      return;
    }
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
                if (ready['restored'] != restoring ||
                    ready['listener'] != true) {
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
    final passed = samples.every(
      (sample) => (sample['exit_ms'] as double) < 300,
    );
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
  } finally {
    try {
      stdout.writeln('Restoring and auditing the normal Release app.');
      await tools.logged(
        ['flutter', 'build', 'macos', '--release', '--no-pub'],
        File('${output.path}/normal-build.log'),
        cwd: application,
        environment: environment,
      );
      await tools.run(['bash', 'tool/finalize_macos_app.sh', built]);
      await tools.logged(
        ['dart', 'tool/package_alpha.dart', '--audit-app', built],
        File('${output.path}/normal-audit.log'),
        environment: environment,
      );
    } finally {
      await temporary.delete(recursive: true);
    }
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
  await tools.locked(() => runQuitHost(tools));
});
