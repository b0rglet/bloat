// SIGKILL a disposable app, replace its signed bundle, then restore normally.
import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';

import 'alpha_install.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';

const identity = 'dev.slopbot.bloat.alpha-replacement';
Future<void> main(List<String> arguments) => cli(
  () => withDesktopBuildLock(() async {
    final parser = ArgParser()
      ..addOption('previous-source')
      ..addFlag('help', negatable: false);
    final args = parser.parse(arguments);
    if (args['help'] == true) {
      stdout.writeln(
        'Usage: dart tool/test_alpha_replacement.dart [--previous-source <isolated checkout>]',
      );
      return;
    }
    requireTool(args.rest.isEmpty, 'Unexpected replacement arguments.');
    final previousSource = args['previous-source'] as String?;
    if (previousSource != null) {
      requireTool(
        File('$previousSource/packages/bloat_matrix/dnix.lock').existsSync() &&
            File('$previousSource/apps/bloat/lib/dev/alpha_upgrade_probe.dart')
                .existsSync(),
        'The prior checkout needs its native lock and replacement fixture.',
      );
      requireTool(
        Directory(previousSource).resolveSymbolicLinksSync() !=
            Directory(rootPath).resolveSymbolicLinksSync(),
        'Use an isolated prior checkout for cross-version acceptance.',
      );
    }
    final output = await evidenceDirectory('alpha-replacement'),
        environment = desktopEnvironment();
    final report = <String, dynamic>{
      'completed': false,
      'scope': previousSource == null
          ? 'identical_signed_app_replacement_and_SIGKILL_recovery'
          : 'prior_source_build_to_current_build_and_SIGKILL_recovery',
      'cross_version_store_migration': previousSource != null,
      'current_native_lock': readJson(
        atRoot('packages/bloat_matrix/dnix.lock'),
      ),
      if (previousSource != null)
        'previous_native_lock': readJson(
          '$previousSource/packages/bloat_matrix/dnix.lock',
        ),
    };
    OwnedProcess? process;
    String? app;
    Future<void> cleanupApp() async {
      if (app == null || !Directory(app!).existsSync()) return;
      final child = await OwnedProcess.start(
        ['$app/Contents/MacOS/Bloat'],
        environment: {...environment, 'BLOAT_ALPHA_UPGRADE_CLEANUP': '1'},
        bundleIdentifier: identity,
      );
      final drain = child.lines.drain<void>();
      try {
        final code = await child.exitCode.timeout(const Duration(seconds: 30));
        requireTool(
          [0, 2].contains(code),
          'Could not clean the prior replacement fixture.',
        );
      } finally {
        await child.stop();
        await drain;
      }
    }

    try {
      if (previousSource != null) {
        await fixtureRun(
          ['flutter', 'pub', 'get', '--offline'],
          directory: previousSource,
          environment: environment,
        );
        await fixtureRun(
          [
            'flutter',
            'build',
            'macos',
            '--release',
            '--no-pub',
            '--target=lib/dev/alpha_upgrade_probe.dart',
          ],
          environment: environment,
          directory: '$previousSource/apps/bloat',
        );
        await command([
          'bash',
          'tool/finalize_macos_app.sh',
          '$previousSource/apps/bloat/build/macos/Build/Products/Release/Bloat.app',
        ]);
      }
      await fixtureRun(
        [
          'flutter',
          'build',
          'macos',
          '--release',
          '--no-pub',
          '--target=lib/dev/alpha_upgrade_probe.dart',
        ],
        environment: environment,
        directory: atRoot('apps/bloat'),
      );
      final currentBuild = atRoot(
        'apps/bloat/build/macos/Build/Products/Release/Bloat.app',
      );
      await command(['bash', 'tool/finalize_macos_app.sh', currentBuild]);
      final firstBuild = previousSource == null
          ? currentBuild
          : '$previousSource/apps/bloat/build/macos/Build/Products/Release/Bloat.app';
      for (final entry in {
        'previous': firstBuild,
        'current': currentBuild,
      }.entries) {
        report['${entry.key}_app_code_sha256'] = sha256
            .convert(
              await File(
                '${entry.value}/Contents/Frameworks/App.framework/Versions/A/App',
              ).readAsBytes(),
            )
            .toString();
      }
      if (previousSource != null) {
        requireTool(
          report['previous_app_code_sha256'] !=
              report['current_app_code_sha256'],
          'Cross-version acceptance requires different application code.',
        );
      }
      final staged = '$output/staged-first';
      Directory(staged).createSync();
      app = '$staged/Bloat.app';
      await command(['/usr/bin/ditto', firstBuild, app]);
      final file = File('$app/Contents/Info.plist'),
          metadata = await readPlist(File('$app/Contents/Info.plist'));
      metadata.addAll({
        'CFBundleIdentifier': identity,
        'CFBundleName': 'Bloat Alpha Replacement',
        'CFBundleDisplayName': 'Bloat Alpha Replacement',
      });
      metadata.remove('CFBundleURLTypes');
      await writePlist(file, metadata);
      await command([
        '/usr/bin/codesign',
        '--force',
        '--sign',
        '-',
        '--identifier',
        identity,
        '--preserve-metadata=entitlements,flags,runtime',
        '--timestamp=none',
        app,
      ]);
      await command([
        '/usr/bin/codesign',
        '--verify',
        '--deep',
        '--strict',
        app,
      ]);
      final receipt = <String, dynamic>{
        'installer': 'bloat-private-alpha-v1',
        'fixture_generation': 1,
      };
      writeJson('$staged/manifest.json', receipt);
      app = await promote(output, staged);
      await cleanupApp();
      await withMatrixAcceptance('bloat-alpha-replacement-', (fixture) async {
        var ready = false;
        final peer = fixture.clients.workers['bob']!,
            room = fixture.clients.room;
        late final FaultProxy proxy;
        proxy = await FaultProxy.create(
          fixture.server.url,
          controlSecret: randomHex(32),
          setupRoom: (value) async {
            switch (value['kind']) {
              case 'network':
                await proxySetOnline(value, () => proxy);
                return {};
              case 'ready':
                requireTool(
                  process != null && value['pid'] == process!.pid,
                  'Unexpected fixture process.',
                );
                requireTool(
                  value['read_progress_nonempty'] == true,
                  'The fixture never recorded a visible message.',
                );
                ready = true;
                return {};
              case 'audit':
                await peer.call('open', args: {'room': room});
                final received =
                    await eventually<
                      ({
                        List<Map<String, dynamic>> texts,
                        List<Map<String, dynamic>> files,
                      })?
                    >(() async {
                      final rows = array(
                            await peer.call('messages', args: {'room': room}),
                          ).map(object).toList(),
                          texts = rows
                              .where(
                                (row) =>
                                    row['body'] == 'Alpha crash queued text' &&
                                    row['status'] == 'Sent',
                              )
                              .toList(),
                          files = rows
                              .where(
                                (row) =>
                                    row['body'] ==
                                        'Alpha crash queued file.bin' &&
                                    row['attachment'] != null,
                              )
                              .toList();
                      return texts.isNotEmpty && files.isNotEmpty
                          ? (texts: texts, files: files)
                          : null;
                    }, timeout: const Duration(seconds: 90));
                final bytes = array(
                  await peer.call(
                    'download',
                    args: {'room': room, 'row': received!.files.first['id']},
                  ),
                );
                final equal =
                    bytes.length == 262144 &&
                    List.generate(
                      bytes.length,
                      (i) => i,
                    ).every((i) => bytes[i] == i % 251);
                return {
                  'exactly_once':
                      received.texts.length == 1 && received.files.length == 1,
                  'encrypted_bytes_equal':
                      object(received.files.first['attachment'])['encrypted'] ==
                          true &&
                      equal,
                };
              default:
                throw ToolFailure('Unknown private fixture control.');
            }
          },
        );
        try {
          final initial = {
            ...environment,
            ...fixture.environment({
              'BLOAT_ALPHA_UPGRADE_INITIAL': '1',
              'BLOAT_TEST_SERVER': proxy.url,
              'BLOAT_TEST_CONTROL': proxy.controlSecret!,
            }),
          };
          final log = File('$output/application.log').openWrite();
          process = await OwnedProcess.start(
            ['$app/Contents/MacOS/Bloat'],
            environment: initial,
            bundleIdentifier: identity,
          );
          StreamSubscription<String>? reader = process!.lines.listen(
            log.writeln,
          );
          try {
            await eventually(
              () => ready || !process!.alive,
              timeout: const Duration(seconds: 180),
            );
            requireTool(
              ready,
              'Fixture did not durably prepare its offline queue.',
            );
            process!.kill(ProcessSignal.sigkill);
            final killed = await process!.exitCode.timeout(
              const Duration(seconds: 10),
            );
            report['SIGKILL_confirmed'] = killed == -9 || killed == 137;
            await reader.cancel();
            reader = null;
            final replacement = '$output/staged-replacement';
            await command(['/usr/bin/ditto', '$output/current', replacement]);
            if (previousSource != null) {
              // Replace the complete app, retaining the same isolated bundle
              // identity so its sandbox and scoped Keychain account are reused.
              await Directory('$replacement/Bloat.app').delete(recursive: true);
              await command([
                '/usr/bin/ditto',
                currentBuild,
                '$replacement/Bloat.app',
              ]);
              await writePlist(
                File('$replacement/Bloat.app/Contents/Info.plist'),
                metadata,
              );
              await command([
                '/usr/bin/codesign',
                '--force',
                '--sign',
                '-',
                '--identifier',
                identity,
                '--preserve-metadata=entitlements,flags,runtime',
                '--timestamp=none',
                '$replacement/Bloat.app',
              ]);
            }
            receipt['fixture_generation'] = 2;
            writeJson('$replacement/manifest.json', receipt);
            app = await promote(output, replacement);
            await command([
              '/usr/bin/codesign',
              '--verify',
              '--deep',
              '--strict',
              app!,
            ]);
            process = await OwnedProcess.start(
              ['$app/Contents/MacOS/Bloat'],
              environment: environment,
              bundleIdentifier: identity,
            );
            reader = process!.lines.listen(log.writeln);
            requireTool(
              await process!.exitCode.timeout(const Duration(seconds: 180)) ==
                  0,
              'Replaced app did not restore its saved workspace and durable queue.',
            );
          } finally {
            await process?.stop();
            await reader?.cancel();
            await log.close();
          }
          report.addAll({
            'completed': true,
            'previous_app_preserved': true,
            'normal_startup_restore': true,
            'same_device': true,
            'draft_and_layout_retained': true,
            'read_progress_retained': true,
            'encrypted_text_and_file_exactly_once': true,
            'keychain_fixture_cleaned': true,
          });
        } finally {
          await proxy.setOnline(true);
          await proxy.close();
        }
      });
    } finally {
      try {
        process?.kill(ProcessSignal.sigkill);
        await process?.stop();
        await cleanupApp();
      } finally {
        writeJson('$output/report.json', report);
        await restoreNormalBuilds(environment, 'release');
        stdout.writeln('Private replacement acceptance: $output');
      }
    }
  }),
);
Future<void> proxySetOnline(
  Map<String, dynamic> value,
  FaultProxy Function() getProxy,
) => getProxy().setOnline(value['online'] == true);
