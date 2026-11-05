// Real packaged AppKit actions, OS Keychain and isolated Matrix accounts.
import 'dart:async';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';
import 'native_desktop_fixture.dart' show launchServicesRegister;

const _identity = 'dev.slopbot.bloat.quit-acceptance';

Future<void> main(List<String> arguments) => cli(() async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(
      'Usage: dart tool/test_macos_quit.dart (visible macOS app and scoped OS Keychain acceptance)',
    );
    return;
  }
  requireTool(
    arguments.isEmpty && Platform.isMacOS,
    'Run dart tool/test_macos_quit.dart on macOS without arguments.',
  );
  await withDesktopBuildLock(_run);
});

Future<void> _run() async {
  final output = await evidenceDirectory('macos-quit');
  final environment = desktopEnvironment();
  final app = '$output/Bloat Quit Acceptance.app';
  final driver = '$output/macos-quit-driver';
  final samples = <Map<String, dynamic>>[];
  final report = <String, dynamic>{'completed': false, 'samples': samples};
  OwnedProcess? process;
  Future<void> cleanup() async {
    if (!File('$app/Contents/MacOS/Bloat').existsSync()) return;
    final child = await OwnedProcess.start(
      ['$app/Contents/MacOS/Bloat'],
      environment: {...environment, 'BLOAT_MACOS_QUIT_CLEANUP': '1'},
      bundleIdentifier: _identity,
    );
    final drain = child.lines.drain<void>();
    try {
      requireTool(
        [
          0,
          2,
        ].contains(await child.exitCode.timeout(const Duration(seconds: 30))),
        'Could not clean the dedicated quit fixture.',
      );
    } finally {
      await child.stop();
      await drain;
    }
  }

  Future<Map<String, dynamic>> ui(String action, int pid) => commandJson([
    driver,
    action,
    '$pid',
  ], timeout: const Duration(seconds: 5));
  try {
    await command(
      ['xcrun', 'swiftc', atRoot('tool/macos_quit_driver.swift'), '-o', driver],
      environment: environment,
      timeout: const Duration(minutes: 2),
    );
    await fixtureRun(
      [
        'flutter',
        'build',
        'macos',
        '--release',
        '--no-pub',
        '--target=lib/dev/macos_quit_probe.dart',
      ],
      environment: environment,
      directory: atRoot('apps/bloat'),
    );
    final built = atRoot(
      'apps/bloat/build/macos/Build/Products/Release/Bloat.app',
    );
    await command(['bash', 'tool/finalize_macos_app.sh', built]);
    await command(['/usr/bin/ditto', built, app]);
    final info = File('$app/Contents/Info.plist');
    final metadata = await readPlist(info);
    metadata.addAll({
      'CFBundleIdentifier': _identity,
      'CFBundleName': 'Bloat Quit Acceptance',
      'CFBundleDisplayName': 'Bloat Quit Acceptance',
    });
    metadata.remove('CFBundleURLTypes');
    await writePlist(info, metadata);
    await command([
      '/usr/bin/codesign',
      '--force',
      '--sign',
      '-',
      '--identifier',
      _identity,
      '--preserve-metadata=entitlements,flags,runtime',
      '--timestamp=none',
      app,
    ]);
    await command(['/usr/bin/codesign', '--verify', '--deep', '--strict', app]);
    await command([launchServicesRegister, '-f', app]);
    await cleanup();
    await withMatrixAcceptance('bloat-macos-quit-', (fixture) async {
      var phase = 'chat', generation = 0;
      var ready = Completer<Map<String, dynamic>>();
      final intents = <bool>[];
      final held = Completer<void>(), release = Completer<void>();
      final reopenProceed = Completer<void>(), reopened = Completer<void>();
      late final FaultProxy proxy;
      proxy = await FaultProxy.create(
        fixture.server.url,
        controlSecret: randomHex(32),
        setupRoom: (value) async {
          switch (value['kind']) {
            case 'configuration':
              requireTool(
                value['pid'] == process?.pid,
                'Unexpected quit fixture process.',
              );
              return {'phase': phase, 'generation': generation};
            case 'ready':
              requireTool(
                value['pid'] == process?.pid,
                'Unexpected ready process.',
              );
              ready.complete(value);
            case 'quit_intent':
              intents.add(value['user_initiated'] == true);
            case 'save_held':
              held.complete();
              await release.future;
            case 'wait_reopened':
              await reopenProceed.future;
            case 'reopened':
              requireTool(
                value['same_owner'] == true,
                'Reopen lost its account owner.',
              );
              reopened.complete();
            case 'network':
              await proxy.setOnline(value['online'] == true);
            default:
              throw const ToolFailure('Unexpected quit fixture command.');
          }
          return {};
        },
      );
      try {
        for (final test in [
          (phase: 'chat', route: 'keyboard'),
          (phase: 'chat', route: 'menu'),
          (phase: 'hold', route: 'keyboard'),
          (phase: 'signout', route: 'menu'),
          (phase: 'signed_out', route: 'keyboard'),
        ]) {
          phase = test.phase;
          intents.clear();
          ready = Completer<Map<String, dynamic>>();
          await proxy.setOnline(true);
          process = await OwnedProcess.start(
            ['$app/Contents/MacOS/Bloat'],
            environment: generation == 0
                ? {
                    ...fixture.environment({
                      'BLOAT_MACOS_QUIT_INITIAL': '1',
                      'BLOAT_TEST_SERVER': proxy.url,
                      'BLOAT_TEST_CONTROL': proxy.controlSecret!,
                    }),
                  }
                : environment,
            bundleIdentifier: _identity,
          );
          final child = process!;
          final log = File('$output/$generation-$phase.log').openWrite();
          final reading = child.lines.forEach(log.writeln);
          try {
            final observed = await Future.any([
              ready.future,
              child.exitCode.then<Map<String, dynamic>>(
                (_) => throw const ToolFailure(
                  'Quit fixture exited before ready.',
                ),
              ),
            ]).timeout(const Duration(seconds: 120));
            if (phase == 'signed_out') {
              requireTool(
                observed['signed_out'] == true,
                'Manual sign-out did not survive restart.',
              );
            } else if (phase == 'signout') {
              requireTool(
                observed['manual_signout_intent'] == true,
                'Manual sign-out intent was not durable.',
              );
            } else {
              requireTool(
                observed['keychain_account_present'] == true &&
                    observed['cached_history'] == true,
                'Secure account/history verification did not pass.',
              );
            }
            await foregroundProbe(child.pid, output);
            final state = await ui('state', child.pid);
            requireTool(
              state['visible_windows'] > 0 &&
                  state['accessibility'] == true &&
                  state['post_events'] == true,
              'The visible fixture needs existing Accessibility/event access.',
            );
            if (generation == 0) {
              await ui('close-window', child.pid);
              await eventually(
                () async =>
                    (await ui('state', child.pid))['visible_windows'] == 0,
              );
              await ui('dock', child.pid);
              await eventually(
                () async =>
                    (await ui('state', child.pid))['visible_windows'] > 0,
              );
              report['actual_dock_window_reopen'] = true;
            }
            if (phase == 'hold') {
              final watch = Stopwatch()..start();
              await ui(test.route, child.pid);
              await held.future.timeout(const Duration(seconds: 5));
              var hidden = await ui('state', child.pid);
              // CGEvent posting is asynchronous. Observe the OS transition,
              // rather than assuming the event was handled when posting returns.
              while ((hidden['visible_windows'] != 0 ||
                      hidden['activation_policy'] != 2) &&
                  watch.elapsed < const Duration(milliseconds: 300)) {
                await Future<void>.delayed(const Duration(milliseconds: 5));
                hidden = await ui('state', child.pid);
              }
              final withdrawalMs = watch.elapsedMicroseconds / 1000;
              report['held_save_observation'] = {
                ...hidden,
                'withdrawal_ms': withdrawalMs,
                'user_intents': List<bool>.of(intents),
              };
              requireTool(
                hidden['visible_windows'] == 0 &&
                    hidden['activation_policy'] == 2 &&
                    withdrawalMs < 300,
                'Held save did not withdraw the app within 300 ms.',
              );
              await command(['/usr/bin/open', '-a', app]);
              await eventually(
                () async =>
                    (await ui('state', child.pid))['visible_windows'] > 0,
              );
              release.complete();
              reopenProceed.complete();
              await reopened.future.timeout(const Duration(seconds: 10));
              samples.add({
                'phase': 'held_keychain_acknowledgement',
                'route': test.route,
                'withdrawal_ms': withdrawalMs,
                'launchservices_reopen_same_owner': true,
              });
              await foregroundProbe(child.pid, output);
            }
            final watch = Stopwatch()..start();
            await ui(test.route, child.pid);
            final code = await child.exitCode.timeout(
              const Duration(seconds: 10),
            );
            final ms = watch.elapsedMicroseconds / 1000;
            requireTool(
              code == 0 && ms < 300,
              'Actual ${test.route} quit exceeded 300 ms or failed.',
            );
            requireTool(
              intents.isNotEmpty && intents.every((value) => value),
              'An actual user quit route was classified as a system exit.',
            );
            samples.add({
              'phase': phase,
              'route': test.route,
              'exit_ms': ms,
              'exit_code': code,
              'user_initiated': true,
            });
            stdout.writeln(
              '$phase / ${test.route}: ${ms.toStringAsFixed(2)} ms through process exit.',
            );
          } finally {
            await child.stop();
            await reading;
            await log.close();
          }
          generation++;
        }
      } finally {
        if (!release.isCompleted) release.complete();
        if (!reopenProceed.isCompleted) reopenProceed.complete();
        await process?.stop();
        await proxy.setOnline(true);
        await cleanup();
        report['keychain_fixture_cleaned'] = true;
        await proxy.close();
      }
    });
    report['completed'] = true;
  } finally {
    await process?.stop();
    try {
      await cleanup();
    } catch (_) {
      report['completed'] = false;
      report['cleanup_failed'] = true;
      rethrow;
    } finally {
      writeJson('$output/report.json', report);
      if (Directory(app).existsSync()) {
        await command([launchServicesRegister, '-u', app], checked: false);
      }
      await restoreNormalBuilds(environment, 'release');
      stdout.writeln('Real macOS quit acceptance: $output');
    }
  }
}
