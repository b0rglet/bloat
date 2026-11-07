/// Real process-level Matrix tests. Credentials travel only on private pipes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'matrix_fixture.dart';

Future<String>? _workerBuild;
Future<String> buildWorker() => _workerBuild ??= _buildWorker();
Future<String> _buildWorker() async {
  final process = await Process.start('cargo', [
    'test',
    '--manifest-path',
    'packages/bloat_matrix/rust/Cargo.toml',
    '--locked',
    '--no-run',
    '--message-format=json',
  ], workingDirectory: matrixRepoRoot.path);
  final errors = process.stderr.listen(stderr.add);
  String? executable;
  await for (final line
      in process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
    try {
      final artifact = jsonDecode(line) as Map;
      if (artifact['reason'] == 'compiler-artifact' &&
          artifact['executable'] != null &&
          artifact['profile']?['test'] == true &&
          artifact['target']?['name'] == 'bloat_core') {
        executable = artifact['executable'] as String;
      }
    } on FormatException {
      /* Cargo may emit non-JSON status lines. */
    }
  }
  final code = await process.exitCode;
  await errors.cancel();
  if (code != 0 || executable == null) {
    throw StateError('Could not build the Matrix fixture worker.');
  }
  return executable;
}

class WorkerFailure implements Exception {
  WorkerFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class Worker {
  Worker._(this.process) {
    _reader = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              final start = line.indexOf('{');
              if (start < 0) return;
              final value = jsonDecode(line.substring(start));
              if (value is Map && value['bloat_test'] == true) {
                _responses.add(value);
              }
            } on FormatException {
              /* Test-harness framing is not a worker reply. */
            }
          },
          onDone: _responses.close,
          onError: _responses.addError,
        );
    _errorReader = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          _errors.add(line.length > 2048 ? line.substring(0, 2048) : line);
          if (_errors.length > 16) _errors.removeAt(0);
        });
    _iterator = StreamIterator(_responses.stream);
    unawaited(
      process.exitCode.then((code) {
        _exitCode = code;
      }),
    );
  }

  static Future<Worker> start(
    String executable, {
    Map<String, String>? environment,
    bool singleThread = false,
  }) => startCommand(
    [
      executable,
      '--ignored',
      '--exact',
      singleThread
          ? 'api::session::process_tests::local_matrix_single_thread_worker'
          : 'api::session::process_tests::local_matrix_worker',
      '--nocapture',
      '--test-threads=1',
    ],
    environment: {...?environment, 'BLOAT_TEST_WORKER': '1'},
  );

  static Future<Worker> startCommand(
    List<String> command, {
    Directory? directory,
    Map<String, String>? environment,
  }) async => Worker._(
    await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: (directory ?? matrixRepoRoot).path,
      environment: {...Platform.environment, ...?environment},
    ),
  );

  final Process process;
  final _responses = StreamController<dynamic>();
  late final StreamIterator<dynamic> _iterator;
  late final StreamSubscription<String> _reader, _errorReader;
  final _errors = <String>[];
  int? _exitCode;
  bool _closed = false, _unusable = false;
  Future<void> _tail = Future.value();

  Future<dynamic> call(
    String op, {
    Map<String, dynamic> args = const {},
    Duration timeout = const Duration(seconds: 45),
  }) {
    final operation = _tail.then((_) async {
      try {
        if (_closed || _unusable) {
          throw WorkerFailure('The local client is no longer available: $op.');
        }
        process.stdin.writeln(jsonEncode({...args, 'op': op}));
        await process.stdin.flush();
        final hasValue = await _iterator.moveNext();
        if (!hasValue) {
          final diagnostic = _errors.join();
          final category = diagnostic.contains('stack overflow')
              ? 'stack overflow'
              : diagnostic.contains('panicked')
              ? 'panic'
              : 'process exit';
          final location = RegExp(r'(?:src/|/src/)[^\s]+:\d+:\d+')
              .firstMatch(diagnostic)
              ?.group(0);
          throw WorkerFailure(
            'The local client exited during: $op ($category; ${location ?? _exitCode}).',
          );
        }
        final response = _iterator.current as Map;
        if (response.containsKey('error')) {
          // The worker exposes only Bloat-owned sanitized error messages here.
          throw WorkerFailure(
            'Local client operation failed: $op: ${response['error']}',
          );
        }
        return response['result'];
      } on IOException {
        _unusable = true;
        process.kill(ProcessSignal.sigkill);
        throw WorkerFailure('Local client pipe failed during: $op.');
      }
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    // The deadline covers queueing and a blocked pipe write too. Killing the
    // child releases pending I/O; a late reply can never serve another call.
    return operation.timeout(
      timeout,
      onTimeout: () {
        _unusable = true;
        process.kill(ProcessSignal.sigkill);
        throw WorkerFailure(
          'Timed out waiting for local client operation: $op',
        );
      },
    );
  }

  Future<void> kill() async {
    if (_closed) return;
    if (_exitCode == null) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(const Duration(seconds: 10));
    }
    await _closePipes();
  }

  Future<void>? _closing;
  Future<void> close({
    Duration timeout = const Duration(seconds: 5),
    Duration terminationTimeout = const Duration(seconds: 10),
  }) => _closing ??= _close(timeout, terminationTimeout);

  Future<void> _close(Duration timeout, Duration terminationTimeout) async {
    if (_closed) return;
    if (_exitCode == null) {
      try {
        await (() async {
          await call('quit', timeout: timeout);
          await process.exitCode;
        })().timeout(timeout);
      } catch (_) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(terminationTimeout);
      }
    }
    await _closePipes();
  }

  Future<void> _closePipes() async {
    if (_closed) return;
    _closed = true;
    try {
      await process.stdin.close();
    } catch (_) {}
    await _iterator.cancel();
    await _reader.cancel();
    await _errorReader.cancel();
    if (!_responses.isClosed) await _responses.close();
  }
}

bool fixtureTruthy(Object? value) =>
    value != null &&
    value != false &&
    !(value is Iterable && value.isEmpty) &&
    !(value is Map && value.isEmpty) &&
    value != '' &&
    value != 0;

Future<T> eventually<T>(
  FutureOr<T> Function() check, {
  Duration timeout = const Duration(seconds: 45),
  String description = 'local Matrix state',
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < timeout) {
    final value = await check();
    if (fixtureTruthy(value)) return value;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw WorkerFailure('Did not reach expected $description.');
}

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

void main() {
  matrixTests(coreProcessCases);
}

final coreProcessCases = <String, MatrixTest>{
  'MaintenanceTests.test_cached_search_updates_edits_redactions_and_survives_offline_restart':
      (c) async {
        await c.b('send', {'room': c.room, 'body': 'Search original apricot'});
        final own = await c.waitMessage(c.bob, 'Search original apricot');
        final target = await c.waitMessage(c.alice, 'Search original apricot');
        var result = await eventually(
          () async => (await c.a('search_cache', {
            'query': 'apricot',
            'room': c.room,
          }))['results'],
        );
        expect(result[0]['event'], target['event']);
        await c.b('edit', {
          'room': c.room,
          'row': own['id'],
          'body': 'Search edited pear',
        });
        await c.waitMessage(c.alice, 'Search edited pear');
        await eventually(
          () async =>
              ((await c.a('search_cache', {
                        'query': 'apricot',
                        'room': c.room,
                      }))['results']
                      as List)
                  .isEmpty,
        );
        result = await eventually(
          () async => (await c.a('search_cache', {
            'query': 'pear',
            'room': c.room,
          }))['results'],
        );
        expect(result[0]['event'], target['event']);
        await c.alice.close();
        await c.proxy.setOnline(false);
        final restored = await c.restoreAlice();
        expect(
          (await restored.call(
            'search_cache',
            args: {'query': 'pear', 'room': c.room},
          ))['results'],
          isNotEmpty,
          reason: 'Search must read durable cache without network or a UI timeline.',
        );
        await c.assertNoPlaintext(
          Directory('${c.root.path}/alice'),
          utf8.encode('Search edited pear'),
        );
        await c.proxy.setOnline(true);
        await restored.call('start_sync');
        await eventually(
          () async => (await restored.call('state'))['state'] == 'Online',
        );
        await c.b('redact', {'room': c.room, 'row': own['id']});
        await eventually(
          () async =>
              ((await restored.call(
                        'search_cache',
                        args: {'query': 'pear', 'room': c.room},
                      ))['results']
                      as List)
                  .isEmpty,
        );
      },
  'MaintenanceTests.test_media_cleanup_keeps_encrypted_queue_and_can_refetch_downloads':
      (c) async {
        final payload = List.generate(256 * 1024, (i) => i % 256);
        await c.b('attachment', {
          'room': c.room,
          'name': 'cached.bin',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final attachment = await eventually(
          () async => (await c.rows(c.alice))
              .where((m) => m['attachment'] != null && m['status'] == 'Sent')
              .firstOrNull,
        );
        expect(
          await c.a('download', {'room': c.room, 'row': attachment!['id']}),
          payload,
        );
        final before = await c.a('media_storage');
        await c.a('pause_sends', {'paused': true});
        await c.proxy.setOnline(false);
        await c.a('attachment', {
          'room': c.room,
          'name': 'pending.bin',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final pending = await eventually(() => c.a('queue', {'room': c.room}));
        final after = await c.a('clear_media');
        expect(before['known'] && after['known'], isTrue);
        expect(await c.a('queue', {'room': c.room}), pending);
        await expectLater(
          c.a('download', {'room': c.room, 'row': attachment['id']}),
          throwsA(workerFailure()),
        );
        await c.proxy.setOnline(true);
        await c.a('pause_sends', {'paused': false});
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
          timeout: const Duration(seconds: 90),
        );
        await eventually(
          () async =>
              (await c.rows(c.bob))
                  .any((m) => m['attachment']?['name'] == 'pending.bin'),
        );
        expect(
          await c.a('download', {'room': c.room, 'row': attachment['id']}),
          payload,
        );
        expect((await c.a('security'))['verified'], isTrue);
      },
  'MaintenanceTests.test_devices_block_current_session_and_revoke_another_with_uiaa':
      (c) async {
        final other = await c.makeWorker();
        final record = await other.call(
          'login',
          args: {
            'server': c.server.url,
            'user': 'alice',
            'password': c.password,
            'path': '${c.root.path}/other-device',
            'secret': fixtureSecret(32),
          },
        );
        final devices = await eventually(() async {
          final value = await c.a('account_devices') as List;
          return value.length >= 2 ? value : null;
        });
        final current = devices!.firstWhere((d) => d['current'] == true);
        expect(current['id'], c.aliceRecord['device']);
        await expectLater(
          c.a('remove_device', {'device': current['id']}),
          throwsA(workerFailure('Use Sign out')),
        );
        final challenge = await c.a('remove_device', {
          'device': record['device'],
        });
        if (challenge['password_required'] == true) {
          await expectLater(
            c.a('remove_device', {
              'device': record['device'],
              'password': 'wrong-fixture-password',
            }),
            throwsA(workerFailure('device-removal authentication')),
          );
          expect(
            (await c.a('remove_device', {
              'device': record['device'],
              'password': c.password,
            }))['password_required'],
            isFalse,
          );
        }
        await eventually(
          () async => (await c.a('account_devices') as List).every(
            (d) => d['id'] != record['device'],
          ),
        );
        expect((await c.a('whoami'))['device'], c.aliceRecord['device']);
        await expectLater(other.call('whoami'), throwsA(workerFailure()));
      },
  'HistoricalNavigationTests.test_dropped_sdk_observers_release_the_polling_task_waker':
      (c) async {
        final result = await c.a('probe_observer_wakers', {'room': c.room});
        expect(result['updates_pending'], isTrue);
        expect(result['receipts_pending'], isTrue);
        expect(
          result['updates_retained'],
          isFalse,
          reason: 'A dropped SDK update observer must release its task waker.',
        );
        expect(
          result['receipts_retained'],
          isFalse,
          reason: 'A dropped SDK receipt observer must release its task waker.',
        );
      },
  'HistoricalNavigationTests.test_reopening_a_room_preserves_loaded_history_and_receives_background_edits':
      (c) async {
        await c.b('send', {
          'room': c.room,
          'body': 'Retained encrypted target',
        });
        final target = await c.waitMessage(c.bob, 'Retained encrypted target');
        await c.bob.call(
          'seed',
          args: {'room': c.room, 'count': 160},
          timeout: const Duration(seconds: 180),
        );
        final before = await eventually(() async {
          final rows = await c.rows(c.alice);
          return rows.length >= 160 ? rows : null;
        });
        await c.a('close_view', {'room': c.room});
        await c.b('edit', {
          'room': c.room,
          'row': target['id'],
          'body': 'Updated while another room is open',
        });
        await c.waitMessage(c.bob, 'Updated while another room is open');
        await c.a('open', {'room': c.room});
        expect(
          (await c.rows(c.alice)).length,
          greaterThanOrEqualTo(before!.length),
          reason: 'A warm room must not collapse to the initial SDK page.',
        );
        await c.waitMessage(c.alice, 'Updated while another room is open');
      },
  'HistoricalNavigationTests.test_encrypted_context_beyond_live_window_and_bidirectional_pagination':
      (c) async {
        await c.b('send', {
          'room': c.room,
          'body': 'Old encrypted navigation target',
        });
        final target = (await c.waitMessage(
          c.alice,
          'Old encrypted navigation target',
        ))['event'];
        await c.bob.call(
          'seed',
          args: {'room': c.room, 'count': 620},
          timeout: const Duration(seconds: 180),
        );
        await c.waitMessage(c.alice, 'Navigation fixture 619');
        for (var page = 0; page < 12; page++) {
          final count = (await c.rows(c.alice)).length;
          if (count == 500) break;
          await c.a('paginate');
          await eventually(() async => (await c.rows(c.alice)).length > count);
        }
        await eventually(
          () async => (await c.rows(c.alice)).length == 500,
          timeout: const Duration(seconds: 90),
        );
        expect((await c.rows(c.alice)).length, 500);
        expect(
          (await c.rows(c.alice)).any((m) => m['event'] == target),
          isFalse,
        );
        expect(
          await c.a('resolve_link', {
            'link': 'https://matrix.to/#/${c.room}/$target',
          }),
          {'room': c.room, 'event': target},
        );
        await c.a('open', {'room': c.room, 'event': target});
        final context = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['event'] == target &&
                    m['body'] == 'Old encrypted navigation target',
              )
              .firstOrNull,
        );
        expect(context!['kind'], 'Text');
        final initial = (await c.rows(c.alice)).length;
        await c.a('newer');
        await eventually(() async => (await c.rows(c.alice)).length > initial);
        await c.a('paginate');
        expect((await c.rows(c.alice)).length, lessThanOrEqualTo(500));
        await c.a('open', {'room': c.room});
        await eventually(() async => (await c.rows(c.alice)).length == 500);
      },
  'ProcessReliabilityTests.test_queued_edit_and_cancellation_survive_sigkill':
      (c) async {
        await c.proxy.setOnline(false);
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.a('send', {
          'room': c.room,
          'body': 'Queued original for editing',
        });
        final queued = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Queued original for editing')
                  .firstOrNull,
        );
        await c.a('edit', {
          'room': c.room,
          'row': queued!['id'],
          'body': 'Edited before the crash',
        });
        final edited = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Edited before the crash')
                  .firstOrNull,
        );
        expect(edited!['transaction'], queued['transaction']);
        await c.a('send', {
          'room': c.room,
          'body': 'Cancelled before the crash',
        });
        final cancelled = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Cancelled before the crash')
                  .firstOrNull,
        );
        await c.a('cancel', {
          'room': c.room,
          'transaction': cancelled!['transaction'],
        });
        await eventually(
          () async => !(await c.a('queue', {'room': c.room}) as List).contains(
            cancelled['transaction'],
          ),
        );
        await c.alice.kill();
        final restored = await c.restoreAlice();
        expect(
          await restored.call('queue', args: {'room': c.room}),
          isNot(contains(cancelled['transaction'])),
        );
        await restored.call('open', args: {'room': c.room});
        await restored.call('start_sync');
        await c.proxy.setOnline(true);
        await c.waitMessage(c.bob, 'Edited before the crash');
        await c.waitMessage(restored, 'Edited before the crash');
        await restored.call(
          'send',
          args: {'room': c.room, 'body': 'Cancellation delivery barrier'},
        );
        await c.waitMessage(c.bob, 'Cancellation delivery barrier');
        await c.assertOnce(c.bob, 'Edited before the crash');
        expect(
          (await c.rows(c.bob)).any(
            (m) => [
              'Queued original for editing',
              'Cancelled before the crash',
            ].contains(m['body']),
          ),
          isFalse,
        );
      },
  'ProcessReliabilityTests.test_failed_edit_retries_same_transaction_and_failed_removal_can_cancel':
      (c) async {
        final target = await c.waitMessage(c.alice, 'Encrypted baseline');
        await eventually(
          () async => (await c.rows(
            c.alice,
          )).any((m) => m['event'] == target['event'] && m['status'] == 'Sent'),
        );
        c.proxy.rejectNextMutation = true;
        await c.a('edit', {
          'room': c.room,
          'row': target['id'],
          'body': 'Edit retried after rejection',
        });
        var failed = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['event'] == target['event'] &&
                    m['edit_status'] == 'Failed' &&
                    (m['changes'] as List).isNotEmpty,
              )
              .firstOrNull,
        );
        var change = (failed!['changes'] as List).firstWhere(
          (v) => v['kind'] == 'edit',
        );
        expect(change['failed'], isTrue);
        expect(change['retry'], isTrue);
        await c.a('retry', {
          'room': c.room,
          'transaction': change['transaction'],
        });
        await c.waitMessage(c.bob, 'Edit retried after rejection');
        expect(c.proxy.rejectedTransactions, contains(change['transaction']));
        expect(
          c.proxy.sendTransactions
              .where((v) => v == change['transaction'])
              .length,
          1,
        );
        await c.assertOnce(c.bob, 'Edit retried after rejection');
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
        );
        c.proxy.rejectNextMutation = true;
        await c.a('redact', {'room': c.room, 'row': target['id']});
        failed = await eventually<Map<String, dynamic>?>(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['event'] == target['event'] &&
                    m['redaction_status'] == 'Failed' &&
                    (m['changes'] as List).isNotEmpty,
              )
              .firstOrNull,
        );
        change = (failed!['changes'] as List).firstWhere(
          (v) => v['kind'] == 'removal',
        );
        expect(change['failed'], isTrue);
        expect(change['retry'], isFalse);
        await c.a('cancel', {
          'room': c.room,
          'transaction': change['transaction'],
        });
        await c.waitMessage(c.alice, 'Edit retried after rejection');
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
        );
        await c.assertOnce(c.bob, 'Edit retried after rejection');
      },
  'ProcessReliabilityTests.test_offline_queue_survives_sigkill_and_sends_once_after_cold_restore':
      (c) async {
        await c.proxy.setOnline(false);
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.a('send', {'room': c.room, 'body': 'Queued while offline'});
        final queued = await c.a('queue', {'room': c.room});
        expect(queued.length, 1);
        await c.alice.kill();
        final restored = await c.restoreAlice();
        expect(await restored.call('queue', args: {'room': c.room}), queued);
        await restored.call('open', args: {'room': c.room});
        await restored.call('start_sync');
        await c.proxy.setOnline(true);
        await c.waitMessage(c.bob, 'Queued while offline');
        await c.waitMessage(restored, 'Queued while offline');
        await eventually(
          () async => (await restored.call(
            'queue',
            args: {'room': c.room},
          ) as List).isEmpty,
        );
        await c.assertOnce(c.bob, 'Queued while offline');
        await c.assertOnce(restored, 'Queued while offline');
        await restored.call('paginate');
        await c.waitMessage(restored, 'Encrypted baseline');
      },
  'ProcessReliabilityTests.test_encrypted_media_roundtrip_cache_and_sigkill_queue':
      (c) async {
        final payload = utf8.encode(
          List.filled(32, 'BLOAT PRIVATE ATTACHMENT FIXTURE ').join(),
        );
        await c.proxy.setOnline(false);
        await c.a('attachment', {
          'room': c.room,
          'name': 'Restart file.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final local = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['body'] == 'Restart file.txt' && m['attachment'] != null,
              )
              .firstOrNull,
        );
        expect(
          await c.a('download', {'room': c.room, 'row': local!['id']}),
          payload,
        );
        await c.alice.kill();
        await c.assertNoPlaintext(
          Directory('${c.root.path}/alice'),
          payload.take(64).toList(),
        );
        final restored = await c.restoreAlice();
        await restored.call('start_sync');
        await restored.call('open', args: {'room': c.room});
        final pending = await eventually(
          () async =>
              (await c.rows(restored))
                  .where((m) => m['body'] == 'Restart file.txt')
                  .firstOrNull,
        );
        expect(
          await restored.call(
            'download',
            args: {'room': c.room, 'row': pending!['id']},
          ),
          payload,
        );
        await c.proxy.setOnline(true);
        final remote = await c.waitMessage(c.bob, 'Restart file.txt');
        await c.waitMessage(restored, 'Restart file.txt');
        expect(remote['attachment']['encrypted'], isTrue);
        expect(remote['attachment']['size'], payload.length);
        expect(
          await c.b('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
        await c.assertOnce(c.bob, 'Restart file.txt');
        await c.assertNoPlaintext(
          Directory('${c.root.path}/server'),
          payload.take(64).toList(),
          mediaOnly: true,
        );
        await c.assertNoPlaintext(
          Directory('${c.root.path}/bob'),
          payload.take(64).toList(),
        );
      },
  'ProcessReliabilityTests.test_upload_reports_progress_and_can_cancel_before_media_ack':
      (c) async {
        c.proxy.holdNextUpload = true;
        c.addCleanup(c.proxy.releaseUpload.set);
        await c.a('attachment', {
          'room': c.room,
          'name': 'In flight.bin',
          'mime': 'application/octet-stream',
          'bytes': List.filled(256 * 1024, 42),
        });
        await c.proxy.acceptedUpload.wait(timeout: const Duration(seconds: 30));
        final pending = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['body'] == 'In flight.bin' &&
                    m['attachment'] != null &&
                    m['attachment']['total'] > 0,
              )
              .firstOrNull,
        );
        expect(pending!['attachment']['transferred'], greaterThan(0));
        expect(
          pending['attachment']['transferred'],
          lessThanOrEqualTo(pending['attachment']['total']),
        );
        await c.a('cancel', {
          'room': c.room,
          'transaction': pending['transaction'],
        });
        c.proxy.releaseUpload.set();
        await eventually(
          () async =>
              (await c.rows(c.alice))
                  .every((m) => m['body'] != 'In flight.bin'),
        );
        await c.a('send', {
          'room': c.room,
          'body': 'After upload cancellation',
        });
        await c.waitMessage(c.bob, 'After upload cancellation');
        expect(
          (await c.rows(c.bob)).every((m) => m['body'] != 'In flight.bin'),
          isTrue,
        );
      },
  'ProcessReliabilityTests.test_audio_and_video_files_remain_downloadable':
      (c) async {
        final payload = utf8.encode(
          List.filled(16, 'Media type attachment fixture').join(),
        );
        for (final (name, mime) in [
          ('Fixture audio.ogg', 'audio/ogg'),
          ('Fixture video.mp4', 'video/mp4'),
        ]) {
          await c.b('attachment', {
            'room': c.room,
            'name': name,
            'mime': mime,
            'bytes': payload,
          });
          final message = await c.waitMessage(c.alice, name);
          expect(message['attachment']['encrypted'], isTrue);
          expect(message['attachment']['image'], isFalse);
          expect(message['attachment']['size'], payload.length);
          expect(
            await c.a('download', {'room': c.room, 'row': message['id']}),
            payload,
          );
        }
      },
  'ProcessReliabilityTests.test_media_rejects_bad_digest_and_oversize_response_before_cache':
      (c) async {
        final payload = utf8.encode(
          List.filled(16, 'Authenticated encrypted media fixture').join(),
        );
        await c.b('attachment', {
          'room': c.room,
          'name': 'Integrity.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final remote = await c.waitMessage(c.alice, 'Integrity.txt');
        c.proxy.oversizeNextDownload = true;
        await expectLater(
          c.a('download', {'room': c.room, 'row': remote['id']}),
          throwsA(workerFailure()),
        );
        c.proxy.chunkedOversizeNextDownload = true;
        await expectLater(
          c.a('download', {'room': c.room, 'row': remote['id']}),
          throwsA(workerFailure()),
        );
        c.proxy.corruptNextDownload = true;
        await expectLater(
          c.a('download', {'room': c.room, 'row': remote['id']}),
          throwsA(workerFailure()),
        );
        expect(
          await c.a('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
        await c.proxy.setOnline(false);
        expect(
          await c.a('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
      },
  'ProcessReliabilityTests.test_media_upload_failure_retry_cancel_and_invalid_input':
      (c) async {
        final payload = utf8.encode(
          List.filled(16, 'Encrypted attachment retry fixture').join(),
        );
        c.proxy.rejectNextUpload = true;
        await c.a('attachment', {
          'room': c.room,
          'name': 'Retry file.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final failed = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) => m['body'] == 'Retry file.txt' && m['status'] == 'Failed',
              )
              .firstOrNull,
        );
        await c.a('retry', {
          'room': c.room,
          'transaction': failed!['transaction'],
        });
        final remote = await c.waitMessage(c.bob, 'Retry file.txt');
        expect(
          await c.b('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
        await c.proxy.setOnline(false);
        await c.a('attachment', {
          'room': c.room,
          'name': 'Cancel file.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final pending = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Cancel file.txt')
                  .firstOrNull,
        );
        await c.a('cancel', {
          'room': c.room,
          'transaction': pending!['transaction'],
        });
        await eventually(
          () async =>
              (await c.rows(c.alice))
                  .every((m) => m['body'] != 'Cancel file.txt'),
        );
        await c.proxy.setOnline(true);
        await expectLater(
          c.a('attachment', {
            'room': c.room,
            'name': '../invalid',
            'mime': 'application/octet-stream',
            'bytes': payload,
          }),
          throwsA(workerFailure()),
        );
        await expectLater(
          c.a('attachment', {
            'room': c.room,
            'name': 'Empty.txt',
            'mime': 'text/plain',
            'bytes': <int>[],
          }),
          throwsA(workerFailure()),
        );
      },
  'ProcessReliabilityTests.test_server_commit_then_sigkill_reuses_the_transaction_without_a_duplicate':
      (c) async {
        c.proxy.acceptedSend.clear();
        c.proxy.holdNextSend = true;
        await c.a('send', {
          'room': c.room,
          'body': 'Committed without acknowledgement',
        });
        await c.proxy.acceptedSend.wait(timeout: const Duration(seconds: 30));
        final queued = await c.a('queue', {'room': c.room}) as List;
        expect(queued.length, 1);
        await c.alice.kill();
        c.proxy.releaseSend.set();
        final restored = await c.restoreAlice();
        await restored.call('start_sync');
        await restored.call('open', args: {'room': c.room});
        await c.waitMessage(c.bob, 'Committed without acknowledgement');
        await c.waitMessage(restored, 'Committed without acknowledgement');
        await eventually(
          () async => (await restored.call(
            'queue',
            args: {'room': c.room},
          ) as List).isEmpty,
        );
        await c.assertOnce(c.bob, 'Committed without acknowledgement');
        expect(
          c.proxy.sendTransactions.where((v) => v == queued[0]).length,
          greaterThanOrEqualTo(2),
        );
        await c.assertOnce(restored, 'Committed without acknowledgement');
      },
  'ProcessReliabilityTests.test_suspended_client_and_homeserver_restart_resume_sync':
      (c) async {
        Process.killPid(c.alice.process.pid, ProcessSignal.sigstop);
        try {
          await c.b('send', {
            'room': c.room,
            'body': 'Arrived while the client was suspended',
          });
          await c.waitMessage(c.bob, 'Arrived while the client was suspended');
          await c.proxy.setOnline(false);
          await c.server.stop();
          await c.server.start();
        } finally {
          Process.killPid(c.alice.process.pid, ProcessSignal.sigcont);
        }
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.proxy.setOnline(true);
        await c.waitMessage(c.alice, 'Arrived while the client was suspended');
        await c.a('send', {
          'room': c.room,
          'body': 'Sent after waking and reconnecting',
        });
        await c.waitMessage(c.bob, 'Sent after waking and reconnecting');
        await c.assertOnce(c.alice, 'Arrived while the client was suspended');
        await c.assertOnce(c.bob, 'Sent after waking and reconnecting');
      },
  'RoomWorkflowTests.test_encrypted_dm_skips_plaintext_reuses_existing_and_exchanges_text':
      (c) async {
        final old = await c.a('create_room', {
          'name': 'Older plaintext direct room',
          'invite': '@bob:bloat.local',
          'direct': true,
          'encrypted': false,
        });
        final result = await c.a('start_dm', {'user': '@bob:bloat.local'});
        final direct = result['room']['id'];
        expect(direct, isNot(old));
        expect(result['room']['encrypted'], isTrue);
        await eventually(
          () async => ((await c.b('state'))['invitations'] as List? ?? []).any(
            (i) => i['id'] == direct,
          ),
        );
        final invite = ((await c.b('state'))['invitations'] as List).firstWhere(
          (i) => i['id'] == direct,
        );
        expect(invite['inviter'], '@alice:bloat.local');
        expect(invite['direct'], isTrue);
        final joined = await c.b('accept_invite', {'room': direct});
        expect(joined['room']['id'], direct);
        expect(joined['room']['encrypted'], isTrue);
        await eventually(
          () async => ((await c.b('state'))['rooms'] as List? ?? []).any(
            (r) => r['id'] == direct,
          ),
        );
        expect(await c.a('parallel_dm', {'user': '@bob:bloat.local'}), [
          direct,
          direct,
        ]);
        expect(
          (await c.b('start_dm', {'user': '@alice:bloat.local'}))['room']['id'],
          direct,
        );
        c.room = direct;
        for (final worker in [c.alice, c.bob]) {
          await worker.call('open', args: {'room': direct});
        }
        await c.a('send', {
          'room': direct,
          'body': 'Encrypted direct message after invitation',
        });
        expect(
          (await c.waitMessage(
            c.bob,
            'Encrypted direct message after invitation',
          ))['kind'],
          'Text',
        );
        await c.b('send', {'room': direct, 'body': 'Encrypted direct reply'});
        await c.waitMessage(c.alice, 'Encrypted direct reply');
        await expectLater(
          c.b('decline_invite', {'room': direct}),
          throwsA(workerFailure('already been accepted')),
        );
        expect(await c.b('cached_rooms'), contains(direct));
      },
  'RoomWorkflowTests.test_declined_invitation_disappears_and_stale_accept_cannot_rejoin':
      (c) async {
        final room = await c.a('create_room', {
          'name': 'Decline this local invitation',
          'invite': '@bob:bloat.local',
        });
        await eventually(
          () async => ((await c.b('state'))['invitations'] as List? ?? []).any(
            (i) => i['id'] == room,
          ),
        );
        await c.b('decline_invite', {'room': room});
        await eventually(
          () async => ((await c.b('state'))['invitations'] as List? ?? [])
              .every((i) => i['id'] != room),
        );
        expect(await c.b('cached_rooms'), isNot(contains(room)));
        await c.b('decline_invite', {'room': room});
        await expectLater(
          c.b('accept_invite', {'room': room}),
          throwsA(workerFailure('no longer available')),
        );
      },
  'RoomWorkflowTests.test_join_links_and_leave_preserve_queued_messages_until_they_send':
      (c) async {
        await c.a('pause_sends', {'paused': true});
        await c.a('send', {
          'room': c.room,
          'body': 'Queued before requesting leave',
        });
        await expectLater(
          c.a('leave_room', {'room': c.room}),
          throwsA(workerFailure('queued messages')),
        );
        expect(await c.a('cached_rooms'), contains(c.room));
        await c.a('pause_sends', {'paused': false});
        await c.waitMessage(c.bob, 'Queued before requesting leave');
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
        );
        await c.a('leave_room', {'room': c.room});
        await eventually(
          () async => ((await c.a('state'))['rooms'] as List? ?? []).every(
            (r) => r['id'] != c.room,
          ),
        );
        await c.a('leave_room', {'room': c.room});
        final public = await c.b('create_room', {
          'name': 'Local public room',
          'public': true,
          'alias': 'bloat-public',
          'encrypted': false,
        });
        final joined = await c.a('join_room', {
          'target': 'https://matrix.to/#/%23bloat-public%3Abloat.local?via=bloat.local',
        });
        expect(joined['room']['id'], public);
        expect(joined['room']['encrypted'], isFalse);
        expect(
          (await c.a('join_room', {'target': public}))['room']['id'],
          public,
        );
        await c.a('leave_room', {'room': public});
        await expectLater(
          c.a('join_room', {'target': 'https://untrusted.invalid/#/room'}),
          throwsA(workerFailure('room alias')),
        );
        await expectLater(
          c.a('start_dm', {'user': '@alice:bloat.local'}),
          throwsA(workerFailure('another Matrix user')),
        );
      },
};
