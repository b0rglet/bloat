/// Shared private-pipe mechanics for the real public-ABI fixture drivers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../matrix_clients.dart';
import '../matrix_fixture.dart';
import '../dendrite_fixture.dart';
import 'tool_runtime.dart';

class PeerFixture {
  PeerFixture(this.root, this.server, this.clients, this.password);
  final Directory root;
  final LocalMatrixServer server;
  final LocalClients clients;
  final String password;
  String get room => clients.room;
  dynamic get bob => clients.workers['bob']!;
}

Future<LocalMatrixServer> selectedMatrixServer(
  Directory directory, {
  String name = 'bloat.local',
}) {
  final implementation =
      Platform.environment['BLOAT_TEST_HOMESERVER'] ?? 'tuwunel';
  return switch (implementation) {
    'tuwunel' => LocalMatrixServer.create(directory, name: name),
    'dendrite' => LocalDendriteServer.create(directory, name: name),
    _ => throw const ToolFailure(
      'Choose the real tuwunel or dendrite fixture; Python homeservers are unsupported.',
    ),
  };
}

Future<T> withPeerFixture<T>(
  String prefix,
  Future<T> Function(PeerFixture) action, {
  FixtureCredentialStore? credentials,
}) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  await fixturePrivateDirectory(root);
  LocalMatrixServer? server;
  LocalClients? clients;
  try {
    server = await selectedMatrixServer(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    clients = await LocalClients.create(
      server,
      Directory('${root.path}/clients'),
      {'alice': password, 'bob': password},
      keychain: credentials,
    );
    return await action(PeerFixture(root, server, clients, password));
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

Future<void> runJsonProbe(
  String script,
  Map<String, dynamic> configuration, {
  required String recordKey,
  Duration timeout = const Duration(seconds: 300),
  FutureOr<void> Function(Map<String, dynamic>, IOSink)? onRecord,
  bool closeInput = true,
  Directory? directory,
  Map<String, String>? environment,
}) async {
  final process = await Process.start(
    'dart',
    ['run', script],
    workingDirectory:
        (directory ?? Directory('${matrixRepoRoot.path}/packages/bloat_matrix'))
            .path,
    environment: environment,
    includeParentEnvironment: environment == null,
  );
  final errors = process.stderr.drain<void>();
  final watchdog = Timer(timeout, () => process.kill(ProcessSignal.sigkill));
  final stages = <String>[];
  var passed = false;
  String? category, detail;
  try {
    process.stdin.writeln(jsonEncode(configuration));
    await process.stdin.flush();
    if (closeInput) await process.stdin.close();
    await for (final line
        in process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (!line.startsWith('{')) continue;
      final record = jsonDecode(line) as Map<String, dynamic>;
      if (record[recordKey] != true) continue;
      category = record['category'] as String? ?? category;
      detail = record['detail'] as String? ?? detail;
      if (record['stage'] case final String stage) {
        stages.add(stage);
        stdout.writeln('Probe stage: $stage');
      }
      await onRecord?.call(record, process.stdin);
      if (record['passed'] == true) passed = true;
    }
    final code = await process.exitCode.timeout(const Duration(seconds: 10));
    if (code != 0 || !passed) {
      throw ToolFailure(
        'Public ABI probe failed (stages=$stages, exit=$code, category=$category, check=$detail).',
      );
    }
  } finally {
    watchdog.cancel();
    if (!closeInput) {
      try {
        await process.stdin.close();
      } catch (_) {}
    }
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await errors;
  }
}
