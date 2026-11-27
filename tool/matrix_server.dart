/// Persistent private development server. Acceptance uses separate temp data.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/tool_runtime.dart';
import 'lib/managed_process.dart' show ProcessInterrupted;
import 'lib/fixture_keychain.dart';
import 'matrix_fixture.dart';
import 'matrix_clients.dart';

// Persistent Bloat development credentials are separate from disposable tests.
const localMatrixService = 'dev.slopbot.bloat.local-matrix.tuwunel';
File get runtimeFile =>
    File('${repoRoot.path}/.tools/local-matrix/runtime.json');
File get serverLock => File('${runtimeFile.parent.path}/server.lock');

bool serverLockReleased(File file) {
  final posix = PosixTools.instance;
  final fd = posix.open(file.path, 2 | posix.closeOnExec);
  if (fd < 0) {
    if (posix.errno == 2) return true; // ENOENT before the first launch.
    throw const ToolFailure('Could not inspect the local server lock.');
  }
  try {
    if (posix.tryExclusiveLock(fd)) return true;
    if (posix.errno == (Platform.isMacOS ? 35 : 11)) return false;
    throw const ToolFailure('Could not inspect the local server lock.');
  } finally {
    posix.close(fd);
  }
}

Future<Map<String, dynamic>?> runningServer() async {
  if (!await runtimeFile.exists()) return null;
  final state = Map<String, dynamic>.from(
    jsonDecode(await runtimeFile.readAsString()) as Map,
  );
  final result = await Process.run('ps', [
    '-p',
    '${state['pid']}',
    '-o',
    'command=',
  ]);
  final command = result.stdout as String;
  if (!command.contains('${repoRoot.path}/tool/matrix_server.dart') ||
      !command.contains(' serve')) {
    return null;
  }
  return state;
}

Future<void> withServerShutdown(
  Future<void> Function(Future<void> stopped) serve,
) async {
  final stopped = Completer<void>();
  final signals = <StreamSubscription<ProcessSignal>>[];
  for (final signal in [
    ProcessSignal.sighup,
    ProcessSignal.sigint,
    ProcessSignal.sigterm,
  ]) {
    signals.add(
      signal.watch().listen((_) {
        if (!stopped.isCompleted) stopped.complete();
      }),
    );
  }
  try {
    await serve(stopped.future);
  } finally {
    for (final subscription in signals) {
      await subscription.cancel();
    }
  }
}

Future<void> main(List<String> arguments) => toolMain(() async {
  try {
    final parser = ArgParser();
    parser.addCommand(
      'serve',
      ArgParser()..addOption('port', defaultsTo: '8008'),
    );
    parser.addCommand('password');
    parser.addCommand('recovery-key');
    parser.addCommand('status');
    parser.addCommand('stop');
    final args = parser.parse(arguments).command;
    if (args == null) {
      throw const ToolFailure(
        'Choose serve, status, stop, password or recovery-key.',
        exitCode: 2,
      );
    }
    if (args.name == 'status' || args.name == 'stop') {
      final state = await runningServer();
      if (args.name == 'status' ||
          state == null && serverLockReleased(serverLock)) {
        stdout.writeln(
          state == null
              ? 'The local development server is not running.'
              : 'Local development server: ${state['url']}',
        );
        return;
      }
      int? signalled;
      void requestStop(Map<String, dynamic>? current) {
        if (current == null || signalled != null) return;
        final owner = current['pid'] as int;
        if (Process.killPid(owner, ProcessSignal.sigterm)) signalled = owner;
      }

      requestStop(state);
      final watch = Stopwatch()..start();
      while (!serverLockReleased(serverLock)) {
        if (watch.elapsed >= const Duration(seconds: 30)) {
          throw const ToolFailure(
            'The local server has not finished stopping.',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (signalled == null) requestStop(await runningServer());
      }
      stdout.writeln(
        'Local development server stopped; account data retained.',
      );
      return;
    }
    final store = credentialStore();
    if (args.name == 'password' || args.name == 'recovery-key') {
      if (!stdout.hasTerminal ||
          args.rest.length != 1 ||
          !{'alice', 'bob'}.contains(args.rest.single)) {
        throw const ToolFailure(
          'Credential display requires an interactive terminal and alice or bob.',
          exitCode: 2,
        );
      }
      final value = await store.getPassword(
        localMatrixService,
        '${args.rest.single}${args.name == 'recovery-key' ? '.recovery' : ''}',
      );
      if (value == null) {
        throw const ToolFailure(
          'Run the development server to provision the account first.',
        );
      }
      stdout.writeln(value);
      return;
    }
    await privateDirectory(runtimeFile.parent);
    await withServerShutdown((stopped) async {
      await withFileLock(serverLock, () async {
        final port = int.parse(args['port'] as String);
        if (port < 1 || port > 65535) {
          throw const ToolFailure('Choose a valid local server port.');
        }
        final server = await LocalMatrixServer.create(
          Directory('${repoRoot.path}/.tools/local-matrix/bloat-server'),
          port: port,
          name: 'bloat.dev',
          privateRegistration: true,
        );
        LocalClients? clients;
        try {
          // The same retained identity can be served on a different explicit
          // CLI port; discovery must describe this launch's owned gateway.
          await server.updateConfiguration({
            'public_baseurl': '${server.url}/',
          });
          await server.start();
          final accounts = <String>[], passwords = <String, String>{};
          for (final user in ['alice', 'bob']) {
            var value = await store.getPassword(localMatrixService, user);
            if (value == null) {
              value = fixtureSecret(24);
              await store.setPassword(localMatrixService, user, value);
            }
            accounts.add(await server.register(user, value));
            passwords[user] = value;
          }
          clients = await LocalClients.create(
            server,
            Directory('${repoRoot.path}/.tools/local-matrix/bloat-clients'),
            passwords,
            keychain: store,
            credentialService: localMatrixService,
          );
          await writePrivate(
            runtimeFile,
            jsonEncode({'pid': pid, 'url': server.url}),
          );
          stdout.writeln('Bloat development homeserver: ${server.url}');
          stdout.writeln('Local accounts: ${accounts.join(', ')}');
          stdout.writeln(
            'An encrypted room and trusted local clients are ready.',
          );
          stdout.writeln(
            'Passwords and recovery keys are in the OS keychain. Read one in your terminal with:',
          );
          stdout.writeln('  bash tool/matrix_server.sh password alice');
          stdout.writeln('  bash tool/matrix_server.sh recovery-key alice');
          stdout.writeln(
            'Ctrl-C stops the server. Data is retained under .tools/local-matrix/.',
          );
          await stopped;
        } finally {
          try {
            if (await runtimeFile.exists()) await runtimeFile.delete();
          } finally {
            try {
              await clients?.close();
            } finally {
              await server.stop();
            }
          }
        }
      });
    });
  } on ProcessInterrupted {
    rethrow;
  } on ToolFailure {
    rethrow;
  } catch (_) {
    throw const ToolFailure(
      'Could not start the local server or unlock its OS credentials. Inspect the private server log and OS vault.',
    );
  }
});
