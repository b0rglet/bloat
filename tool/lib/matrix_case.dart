/// Owned Matrix process-test fixtures and their test registration helpers.
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import '../matrix_fixture.dart';
import 'matrix_worker.dart';

class MatrixCase {
  MatrixCase({this.serverFactory, this.serverConfig = const {}});
  final Future<LocalMatrixServer> Function(Directory)? serverFactory;
  final Map<String, dynamic> serverConfig;
  late Directory root;
  late LocalMatrixServer server;
  late FaultProxy proxy;
  late Worker alice, bob;
  late String password, aliceSecret, room;
  late Map<String, dynamic> aliceRecord;
  final _cleanups = <FutureOr<void> Function()>[];
  void addCleanup(FutureOr<void> Function() cleanup) => _cleanups.add(cleanup);

  Future<void> setUp() async {
    root = await Directory.systemTemp.createTemp('bloat-process-test-');
    await fixturePrivateDirectory(root);
    addCleanup(() => root.delete(recursive: true));
    server =
        await (serverFactory?.call(Directory('${root.path}/server')) ??
            LocalMatrixServer.create(
              Directory('${root.path}/server'),
              extraConfig: serverConfig,
            ));
    addCleanup(server.stop);
    await server.start();
    proxy = await FaultProxy.create(server.url);
    addCleanup(proxy.close);
    password = fixtureSecret(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    alice = await makeWorker();
    bob = await makeWorker();
    aliceSecret = fixtureSecret(32);
    aliceRecord = Map<String, dynamic>.from(
      await a('login', {
        'server': proxy.url,
        'user': 'alice',
        'password': password,
        'path': '${root.path}/alice',
        'secret': aliceSecret,
      }),
    );
    expect(
      (aliceRecord['server'] as String).replaceFirst(RegExp(r'/$'), ''),
      proxy.url,
      reason: 'Discovery must not bypass the fault proxy.',
    );
    await b('login', {
      'server': server.url,
      'user': 'bob',
      'password': password,
      'path': '${root.path}/bob',
      'secret': fixtureSecret(32),
    });
    for (final worker in [alice, bob]) {
      await worker.call('start_sync');
      await eventually(
        () async => (await worker.call('state'))['state'] == 'Online',
      );
      await worker.call('bootstrap', args: {'password': password});
    }
    room = await a('create_room', {
      'name': 'Local encrypted reliability test',
      'invite': '@bob:${server.name}',
    }) as String;
    await b('join', {'room': room});
    for (final worker in [alice, bob]) {
      await eventually(
        () async => ((await worker.call('state'))['rooms'] as List? ?? []).any(
          (entry) => entry['id'] == room,
        ),
      );
      await worker.call('open', args: {'room': room});
    }
    await a('send', {'room': room, 'body': 'Encrypted baseline'});
    await waitMessage(bob, 'Encrypted baseline');
    await waitMessage(alice, 'Encrypted baseline');
  }

  Future<Worker> makeWorker() async {
    final worker = await Worker.start(await buildWorker());
    addCleanup(worker.close);
    return worker;
  }

  Future<dynamic> a(String op, [Map<String, dynamic> args = const {}]) =>
      alice.call(op, args: args);
  Future<dynamic> b(String op, [Map<String, dynamic> args = const {}]) =>
      bob.call(op, args: args);

  /// Exercise the same reviewed operation as the UI. Never silently switch
  /// to recovering a different failure if the requested transaction moved.
  Future<void> recoverFailed(
    String transaction, {
    bool retry = false,
    Worker? sender,
  }) async {
    final client = sender ?? alice;
    final failure = await client.call('failed_room_send', args: {'room': room});
    expect(failure['transaction'], transaction);
    expect(
      await client.call(
        'recover_send',
        args: {
          'room': room,
          'transaction': transaction,
          'action': retry ? 'retry' : 'discard',
          'review': failure['review'],
        },
      ),
      isTrue,
    );
  }

  Future<List<Map<String, dynamic>>> rows(
    Worker worker, {
    String? roomId,
  }) async =>
      (await worker.call('messages', args: {'room': roomId ?? room}) as List)
          .map((row) => Map<String, dynamic>.from(row as Map))
          .toList();
  Future<Map<String, dynamic>> waitMessage(Worker worker, String body) async {
    try {
      return await eventually(
        () async =>
            (await rows(worker))
                .where((m) => m['body'] == body && m['status'] == 'Sent')
                .firstOrNull,
        description: 'decrypted message',
      ) as Map<String, dynamic>;
    } on WorkerFailure {
      final states = (await rows(worker))
          .map((m) => [m['kind'], m['status']])
          .toList();
      throw WorkerFailure(
        'Message did not arrive; timeline kind/status pairs: $states; sync=${(await worker.call('state'))['state']}',
      );
    }
  }

  Future<Worker> restoreAlice() async {
    final worker = await makeWorker();
    final record = await worker.call(
      'restore',
      args: {
        'server': proxy.url,
        'session': aliceRecord['session'],
        'path': '${root.path}/alice',
        'secret': aliceSecret,
      },
    );
    expect(record['device'], aliceRecord['device']);
    expect(await worker.call('cached_rooms'), contains(room));
    return worker;
  }

  Future<void> assertOnce(Worker worker, String body) async =>
      expect((await rows(worker)).where((m) => m['body'] == body).length, 1);
  Future<void> assertNoPlaintext(
    Directory directory,
    List<int> bytes, {
    bool mediaOnly = false,
  }) async {
    await for (final entry in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entry is File && (!mediaOnly || entry.path.contains('media'))) {
        final data = await entry.readAsBytes();
        var found = false;
        for (var i = 0; i + bytes.length <= data.length && !found; i++) {
          var same = true;
          for (var j = 0; j < bytes.length; j++) {
            if (data[i + j] != bytes[j]) {
              same = false;
              break;
            }
          }
          found = same;
        }
        expect(
          found,
          isFalse,
          reason: 'Plaintext fixture data persisted in protected storage.',
        );
      }
    }
  }

  Future<void> dispose() async {
    Object? first;
    for (final cleanup in _cleanups.reversed) {
      try {
        await cleanup();
      } catch (error) {
        first ??= error;
      }
    }
    _cleanups.clear();
    if (first != null) {
      throw StateError('A disposable Matrix fixture could not finish cleanup.');
    }
  }
}

typedef MatrixTest = Future<void> Function(MatrixCase fixture);
void matrixTests(
  Map<String, MatrixTest> cases, {
  Future<LocalMatrixServer> Function(Directory)? serverFactory,
  Map<String, dynamic> serverConfig = const {},
}) {
  setUpAll(buildWorker);
  for (final entry in cases.entries) {
    test(entry.key, () async {
      final fixture = MatrixCase(
        serverFactory: serverFactory,
        serverConfig: serverConfig,
      );
      try {
        await fixture.setUp();
        await entry.value(fixture);
      } finally {
        await fixture.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 12)));
  }
}

Matcher workerFailure([String? text]) => isA<WorkerFailure>().having(
  (error) => error.message,
  'sanitized message',
  text == null ? isNotEmpty : contains(text),
);
