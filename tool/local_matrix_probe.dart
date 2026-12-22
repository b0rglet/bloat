/// Isolated real Matrix core tests and explicit desktop acceptance entry point.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/tool_runtime.dart';
import 'lib/desktop_acceptance.dart'
    show OwnedProcess, command, restoreNormalBuilds;
import 'matrix_fixture.dart';
import 'matrix_clients.dart';
import 'lib/matrix_worker.dart';

Future<void> run(
  List<String> command, {
  Map<String, String>? environment,
  Directory? directory,
  Duration? timeout,
  FutureOr<void> Function(String)? onLine,
  String? inputText,
  String bundleIdentifier = 'dev.slopbot.bloat',
}) async {
  final process = await OwnedProcess.start(
    command,
    environment: environment ?? Platform.environment,
    directory:
        (directory ??
                Directory(
                  '${repoRoot.path}${command.first == 'flutter' ? '/apps/bloat' : ''}',
                ))
            .path,
    newSession: true,
    bundleIdentifier: bundleIdentifier,
  );
  var timedOut = false, complete = false;
  final watchdog = timeout == null
      ? null
      : Timer(timeout, () {
          timedOut = true;
          process.kill(ProcessSignal.sigkill);
        });
  var namedCargoTestPassed = false;
  try {
    if (inputText != null) process.process.stdin.write(inputText);
    await process.process.stdin.close();
    await for (final line in process.lines) {
      stdout.writeln(line);
      complete = complete || line.contains('All tests passed!');
      if (line.startsWith('test ') &&
          line.endsWith('::local_encrypted_roundtrip_and_restore ... ok')) {
        namedCargoTestPassed = true;
      }
      await onLine?.call(line);
    }
    final code = await process.exitCode;
    if (timedOut) {
      throw ToolFailure('Local fixture timed out running ${command.first}.');
    }
    final flutterTest =
        command.length > 1 && command[0] == 'flutter' && command[1] == 'test';
    if (code != 0 ||
        flutterTest && !complete ||
        command.contains('local_encrypted_roundtrip_and_restore') &&
            !namedCargoTestPassed) {
      throw ToolFailure(
        'Local command failed or did not complete: ${command.first} (exit $code).',
      );
    }
  } finally {
    watchdog?.cancel();
    await process.stop();
  }
}

Future<void> coreTests() async {
  final root = await Directory.systemTemp.createTemp('bloat-crypto-test-');
  LocalMatrixServer? server;
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24);
    for (final user in ['probe_alice', 'probe_bob']) {
      await server.register(user, password);
    }
    await run(
      [
        'cargo',
        'test',
        '--manifest-path',
        'packages/bloat_matrix/rust/Cargo.toml',
        '--locked',
        'local_encrypted_roundtrip_and_restore',
        '--',
        '--ignored',
      ],
      // Debug's two large integration-test futures reserve about 1.4 MiB of
      // stack before SDK crypto frames. Scope this test-only allowance to the
      // roundtrip process; the separate worker scenarios keep their defaults.
      environment: {
        ...Platform.environment,
        'BLOAT_TEST_SERVER': server.url,
        'RUST_MIN_STACK': '8388608',
      },
      inputText: '${jsonEncode({'password': password})}\n',
    );
  } finally {
    try {
      await server?.stop();
    } finally {
      await root.delete(recursive: true);
    }
  }
  await run([
    'dart',
    'test',
    'tool/matrix_process_tests.dart',
    '--reporter',
    'expanded',
  ]);
}

const _fixtureBundle = 'dev.slopbot.bloat.matrix-fixture';

// A rebuilt ad-hoc fixture cannot read a Keychain item left by its previous
// signature. Delete only the two disposable scopes recorded by an abandoned
// test run, without requesting their contents. The app removes its old files.
Future<void> _cleanAbandonedDesktopScopes() async {
  final home = Platform.environment['HOME'];
  if (home == null) throw const ToolFailure('Missing fixture home directory.');
  final runs = Directory(
    '$home/Library/Containers/$_fixtureBundle/Data/Library/'
    'Application Support/$_fixtureBundle/integration',
  );
  if (!await runs.exists()) return;
  await for (final entry in runs.list(followLinks: false)) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (entry is! Directory || !RegExp(r'^[a-f0-9]{16}$').hasMatch(name)) {
      continue;
    }
    for (final account in ['alice', 'bob']) {
      final result = await command(
        [
          '/usr/bin/security',
          'delete-generic-password',
          '-s',
          '$_fixtureBundle.desktop_services.secure-storage',
          '-a',
          'bloat.integration.$name.$account',
        ],
        checked: false,
        timeout: const Duration(seconds: 10),
      );
      // security(1) returns errSecItemNotFound modulo 256 for an absent scope.
      if (result.exitCode != 0 && result.exitCode != 44) {
        throw const ToolFailure(
          'Could not remove an abandoned desktop fixture scope.',
        );
      }
    }
  }
}

// Linux runs the application under linux_private_session.dart: its real
// sign-in credentials go to a disposable keyring on a private bus, never the
// user's keyring, and there is nothing to clean up afterwards.
List<String> _linuxPrivateSession(List<String> command) => [
  Platform.resolvedExecutable,
  '${repoRoot.path}/tool/linux_private_session.dart',
  '--',
  ...command,
];

Future<void> desktopTests() async {
  if (!Platform.isMacOS && !Platform.isLinux) {
    throw const ToolFailure(
      'Native desktop acceptance currently targets macOS and Linux.',
    );
  }
  final helper = '${repoRoot.path}/.tools/capture-ui-preview';
  if (Platform.isMacOS) {
    await _cleanAbandonedDesktopScopes();
    await Directory('${repoRoot.path}/.tools').create(recursive: true);
    await run([
      'xcrun',
      'swiftc',
      '${repoRoot.path}/tool/capture_ui_preview.swift',
      '-o',
      helper,
    ]);
  }
  final root = await Directory.systemTemp.createTemp('bloat-desktop-test-');
  LocalMatrixServer? server;
  LocalClients? clients;
  FaultProxy? proxy;
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    final peers = clients = await LocalClients.create(
      server,
      Directory('${root.path}/trusted-clients'),
      {'alice': password, 'bob': password},
    );
    final control = fixtureSecret(32);
    proxy = await FaultProxy.create(
      server.url,
      controlSecret: control,
      setupRoom: (value) async {
        final bob = peers.workers['bob']!, alice = peers.workers['alice']!;
        if (value['kind'] == 'invitation') {
          return {
            'room': await bob.call(
              'create_room',
              args: {
                'name': 'Local invitation to decline',
                'invite': '@alice:bloat.local',
              },
            ),
          };
        }
        if (value['kind'] == 'history') {
          final room = await bob.call(
            'create_room',
            args: {
              'name': 'Encrypted historical navigation',
              'invite': '@alice:bloat.local',
            },
          );
          await alice.call('join', args: {'room': room});
          for (final worker in peers.workers.values) {
            await eventually(
              () async => ((await worker.call('state'))['rooms'] as List? ?? [])
                  .any((r) => r['id'] == room),
            );
            await worker.call('open', args: {'room': room});
          }
          await bob.call(
            'send',
            args: {'room': room, 'body': 'Encrypted historical jump target'},
          );
          final target = await eventually(
            () async =>
                ((await alice.call('messages', args: {'room': room})) as List)
                    .where(
                      (m) => m['body'] == 'Encrypted historical jump target',
                    )
                    .map((m) => m['event'])
                    .firstOrNull,
          );
          await bob.call(
            'seed',
            args: {'room': room, 'count': 620},
            timeout: const Duration(seconds: 180),
          );
          return {'room': room, 'event': target};
        }
        if (value['kind'] == 'public') {
          return {
            'room': await bob.call(
              'create_room',
              args: {
                'name': 'Local public join test',
                'public': true,
                'alias': 'bloat-public',
                'encrypted': false,
              },
            ),
            'alias': '#bloat-public:bloat.local',
          };
        }
        throw ArgumentError('Unknown room fixture.');
      },
    );
    final captured = <String>[];
    const test = ['flutter', 'test', 'integration_test/local_matrix_test.dart'];
    await run(
      Platform.isMacOS
          ? [...test, '-d', 'macos']
          : _linuxPrivateSession([...test, '-d', 'linux']),
      directory: Directory('${repoRoot.path}/apps/bloat'),
      environment: {
        ...Platform.environment,
        'FLUTTER_XCODE_PRODUCT_BUNDLE_IDENTIFIER': _fixtureBundle,
        'BLOAT_TEST_SERVER': proxy.url,
        'BLOAT_TEST_UPSTREAM': server.url,
        'BLOAT_TEST_PASSWORD': password,
        'BLOAT_TEST_ALICE_RECOVERY': peers.recovery['alice']!,
        'BLOAT_TEST_BOB_RECOVERY': peers.recovery['bob']!,
        'BLOAT_TEST_ROOT': '${root.path}/application',
        'BLOAT_TEST_RUN': fixtureSecret(8),
        'BLOAT_TEST_ROOM': peers.room,
        'BLOAT_TEST_CONTROL': control,
      },
      bundleIdentifier: _fixtureBundle,
      onLine: (line) async {
        final marker = RegExp(r'BLOAT_THREAD_(OVERVIEW_)?CAPTURE_READY (\d+)')
            .firstMatch(line);
        if (marker == null) return;
        if (!Platform.isMacOS) {
          // Linux has no owned-window capture helper; record that both thread
          // views reached their capture points.
          captured.add(marker[2]!);
          return;
        }
        final result = await Process.run(helper, [
          marker[2]!,
        ]).timeout(const Duration(seconds: 10));
        final window = (result.stdout as String).trim();
        if (result.exitCode != 0 || !RegExp(r'^\d+$').hasMatch(window)) {
          throw const ToolFailure(
            'The fixture did not expose its owned window.',
          );
        }
        final destination =
            '${repoRoot.path}/apps/bloat/build/previews/native-thread${marker[1] == null ? '' : '-overview'}.png';
        await File(destination).parent.create(recursive: true);
        await run([
          '/usr/sbin/screencapture',
          '-x',
          '-o',
          '-l',
          window,
          destination,
        ], timeout: const Duration(seconds: 10));
        captured.add(marker[2]!);
      },
    );
    if (captured.length != 2) {
      throw const ToolFailure(
        'The native thread fixture capture did not complete.',
      );
    }
    // One picker reaction and one quick thumbs up. An SDK timeline can
    // collapse duplicates from the same sender into a single visible like.
    if (proxy.reactionTransactions.length != 2 ||
        proxy.reactionTransactions.toSet().length != 2) {
      throw const ToolFailure('Expected one request per reaction gesture.');
    }
  } finally {
    try {
      await proxy?.close();
    } finally {
      try {
        await clients?.close();
      } finally {
        try {
          await server?.stop();
        } finally {
          await root.delete(recursive: true);
        }
      }
    }
  }
}

Future<void> main(List<String> arguments) => toolMain(() async {
  final parser = ArgParser();
  final args = parser.parse(arguments);
  final suite = args.rest.isEmpty ? 'core' : args.rest.single;
  if (!['core', 'desktop', 'smoke', 'all'].contains(suite)) {
    throw const ToolFailure('Choose core, desktop, smoke or all.', exitCode: 2);
  }
  // The smoke test otherwise treats every host but macOS as Linux.
  if (suite == 'smoke' && !Platform.isMacOS && !Platform.isLinux) {
    throw const ToolFailure(
      'The Matrix smoke suite currently targets macOS and Linux.',
    );
  }
  Future<void> execute() async {
    if (suite == 'all') {
      await run(['dart', 'analyze']);
      await run(['flutter', 'test']);
      await run([
        'dart',
        'test',
      ], directory: Directory('${repoRoot.path}/packages/bloat_matrix'));
      await run([
        'cargo',
        'test',
        '--manifest-path',
        'packages/bloat_matrix/rust/Cargo.toml',
        '--locked',
      ]);
    }
    if (suite == 'core' || suite == 'all') await coreTests();
    if (suite != 'core') {
      try {
        if (suite != 'smoke') await desktopTests();
        const smoke = [
          'flutter',
          'test',
          'integration_test/bridge_smoke_test.dart',
          '--timeout=90s',
        ];
        await run(
          Platform.isMacOS
              ? [...smoke, '-d', 'macos']
              : _linuxPrivateSession([...smoke, '-d', 'linux']),
          directory: Directory('${repoRoot.path}/apps/bloat'),
          environment: {
            ...Platform.environment,
            'DESKTOP_SERVICES_ACCEPTANCE': '1',
          },
          timeout: const Duration(seconds: 180),
        );
      } finally {
        // macOS rebuilds the normal application after the fixture identity.
        if (Platform.isMacOS) {
          await restoreNormalBuilds(
            Platform.environment,
            'debug',
            debug: false,
          );
        }
      }
    }
  }

  if (suite == 'core') {
    await execute();
  } else {
    await withDesktopBuildLock(execute);
  }
});
