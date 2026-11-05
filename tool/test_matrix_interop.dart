/// Independent Matrix JS crypto/SAS interoperability over private process pipes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';

class JavaScriptClient {
  JavaScriptClient._(this.process) {
    _reader = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              final value = jsonDecode(line);
              if (value is Map && value.containsKey('id')) {
                _responses.add(Map<String, dynamic>.from(value));
              }
            } on FormatException {
              /* Node status output is not a private protocol reply. */
            }
          },
          onDone: _responses.close,
          onError: _responses.addError,
        );
    _iterator = StreamIterator(_responses.stream);
    _errors = process.stderr.drain<void>();
  }
  static Future<JavaScriptClient> start() async {
    final node = (await File(
      '${repoRoot.path}/.tools/matrix-js-interop/node.path',
    ).readAsString()).trim();
    return startCommand([
      '$node/bin/node',
      '${repoRoot.path}/tool/matrix_js_client.mjs',
    ]);
  }

  static Future<JavaScriptClient> startCommand(List<String> command) async =>
      JavaScriptClient._(
        await Process.start(
          command.first,
          command.skip(1).toList(),
          workingDirectory: repoRoot.path,
        ),
      );

  final Process process;
  final _responses = StreamController<Map<String, dynamic>>();
  late final StreamIterator<Map<String, dynamic>> _iterator;
  late final StreamSubscription<String> _reader;
  late final Future<void> _errors;
  var _sequence = 0;
  var _closed = false, _unusable = false;
  Future<void> _tail = Future.value();
  Future<dynamic> call(
    String op, {
    Map<String, dynamic> args = const {},
    Duration timeout = const Duration(seconds: 90),
  }) {
    final operation = _tail.then((_) async {
      try {
        if (_closed || _unusable) {
          throw ToolFailure('Independent client is unavailable: $op.');
        }
        final id = ++_sequence;
        process.stdin.writeln(jsonEncode({...args, 'id': id, 'op': op}));
        await process.stdin.flush();
        if (!await _iterator.moveNext()) {
          throw ToolFailure('Independent client exited: $op.');
        }
        final response = _iterator.current;
        if (response['id'] != id || response['error'] != null) {
          throw ToolFailure('Independent client failed: $op.');
        }
        return response['result'];
      } on IOException {
        _unusable = true;
        process.kill(ProcessSignal.sigkill);
        throw ToolFailure('Independent client pipe failed: $op.');
      }
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation.timeout(
      timeout,
      onTimeout: () {
        _unusable = true;
        process.kill(ProcessSignal.sigkill);
        throw ToolFailure('Independent client timed out: $op.');
      },
    );
  }

  Future<void>? _closing;
  Future<void> close({
    Duration timeout = const Duration(seconds: 5),
    Duration terminationTimeout = const Duration(seconds: 10),
  }) => _closing ??= _close(timeout, terminationTimeout);

  Future<void> _close(Duration timeout, Duration terminationTimeout) async {
    if (_closed) return;
    try {
      await (() async {
        if (!_unusable) await call('stop', timeout: timeout);
        await process.exitCode;
      })().timeout(timeout);
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(terminationTimeout);
    } finally {
      _closed = true;
      try {
        await process.stdin.close();
      } catch (_) {}
      await _iterator.cancel();
      await _reader.cancel();
      await _errors;
      if (!_responses.isClosed) await _responses.close();
    }
  }
}

void requireInterop(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

Future<void> main() => toolMain(() async {
  final executable = await buildWorker();
  Future<Worker> startBloat() =>
      Platform.environment['BLOAT_INTEROP_DART'] == '1'
      ? Worker.startCommand(
          [
            'dart',
            'run',
            'packages/bloat_matrix/tool/features_pipe_probe.dart',
          ],
          environment: {'BLOAT_FEATURE_PIPE': '1'},
        )
      : Worker.start(executable);
  final root = await Directory.systemTemp.createTemp('bloat-interop-');
  LocalMatrixServer? server;
  JavaScriptClient? js;
  final clients = <Worker>[];
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24), passphrase = fixtureSecret(24);
    await server.register('alice', password);
    final other = js = await JavaScriptClient.start();
    await other.call(
      'login',
      args: {'server': server.url, 'user': 'alice', 'password': password},
    );
    await other.call(
      'bootstrap',
      args: {'password': password, 'passphrase': passphrase},
    );
    stdout.writeln(
      'PASS independent cross-signing and passphrase recovery setup',
    );
    final room = await other.call(
      'create_room',
      args: {'name': 'Independent encrypted history'},
    );
    await other.call(
      'send',
      args: {'room': room, 'body': 'Independent encrypted history fixture'},
    );
    await eventually(
      () => other.call('backup_ready', args: {'room': room}),
      timeout: const Duration(seconds: 120),
      description: 'independent encrypted backup',
    );
    final bloat = await startBloat();
    clients.add(bloat);
    final record = await bloat.call(
      'login',
      args: {
        'server': server.url,
        'user': 'alice',
        'password': password,
        'path': '${root.path}/bloat',
        'secret': fixtureSecret(32),
      },
    );
    await bloat.call('start_sync');
    await eventually(
      () async => (await bloat.call('state'))['state'] == 'Online',
    );
    await bloat.call(
      'recover',
      args: {'key': passphrase},
      timeout: const Duration(seconds: 120),
    );
    await bloat.call('open', args: {'room': room});
    await bloat.call('paginate', args: {'room': room});
    await eventually(
      () async => (await bloat.call('messages', args: {'room': room}) as List)
          .any((m) => m['body'] == 'Independent encrypted history fixture'),
      timeout: const Duration(seconds: 90),
    );
    requireInterop(
      (await bloat.call('security'))['verified'] == true,
      'Recovered identity must be verified.',
    );
    await eventually(
      () async => (await other.call(
        'device_trust',
        args: {'user': record['user'], 'device': record['device']},
      ))['signed_by_owner'],
      timeout: const Duration(seconds: 90),
      description: 'independent client sees recovered device signature',
    );
    stdout.writeln(
      'PASS Matrix JS passphrase -> Bloat verified identity, published device signature and encrypted history',
    );
    final fresh = await startBloat();
    clients.add(fresh);
    final device = await fresh.call(
      'login',
      args: {
        'server': server.url,
        'user': 'alice',
        'password': password,
        'path': '${root.path}/fresh',
        'secret': fixtureSecret(32),
      },
    );
    await fresh.call('start_sync');
    await eventually(
      () async => (await fresh.call('state'))['state'] == 'Online',
    );
    requireInterop(
      (await other.call(
            'device_trust',
            args: {'user': device['user'], 'device': device['device']},
          ))['signed_by_owner'] ==
          false,
      'Fresh device must begin unsigned.',
    );
    await fresh.call('open', args: {'room': room});
    await bloat.call(
      'send',
      args: {'room': room, 'body': 'Owner-signed recipients only'},
    );
    await eventually(
      () async => (await other.call('messages', args: {'room': room}) as List)
          .any((m) => m['body'] == 'Owner-signed recipients only'),
    );
    final until = Stopwatch()..start();
    while (until.elapsed < const Duration(seconds: 3)) {
      requireInterop(
        !(await fresh.call('messages', args: {'room': room}) as List).any(
          (m) => m['body'] == 'Owner-signed recipients only',
        ),
        'An unsigned device received plaintext before SAS.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    stdout.writeln(
      'PASS signed independent device decrypts; unsigned device receives no plaintext before SAS',
    );
    await other.call('verify', args: {'device': device['device']});
    final offers = await eventually(() => fresh.call('offers')) as List;
    requireInterop(
      offers.length == 1 && offers[0]['user'] == device['user'],
      'Expected exactly the incoming SAS offer for the actual user.',
    );
    requireInterop(
      (await fresh.call('security'))['verified'] == false,
      'Incoming SAS offer must require explicit acceptance.',
    );
    await fresh.call('accept_verification', args: {'id': offers[0]['id']});
    await eventually(
      () async {
        final native = await fresh.call('verification_state'),
            independent = await other.call('verification_state');
        if (native['stage'] == 'compare' &&
            fixtureTruthy(independent['decimals'])) {
          requireInterop(
            jsonEncode(native['decimals']) ==
                jsonEncode(independent['decimals']),
            'SAS comparison mismatch.',
          );
          return true;
        }
        return false;
      },
      timeout: const Duration(seconds: 90),
      description: 'independent SAS comparison',
    );
    await fresh.call('confirm_verification');
    await other.call('confirm');
    await eventually(
      () async => (await fresh.call('verification_state'))['stage'] == 'done',
      timeout: const Duration(seconds: 60),
    );
    await eventually(
      () async => (await other.call('verification_state'))['done'],
      timeout: const Duration(seconds: 60),
    );
    requireInterop(
      (await fresh.call('security'))['verified'] == true,
      'Completed SAS must verify the fresh device.',
    );
    await eventually(
      () async => (await other.call(
        'device_trust',
        args: {'user': device['user'], 'device': device['device']},
      ))['signed_by_owner'],
      timeout: const Duration(seconds: 90),
      description: 'independent client sees SAS device signature',
    );
    stdout.writeln(
      'PASS independent incoming SAS: explicit acceptance, matching decimals, both devices complete',
    );
    final space = await other.call('space_fixture');
    await eventually(
      () async => ((await bloat.call('state'))['rooms'] as List? ?? []).any(
        (r) => r['id'] == space['space'],
      ),
    );
    await eventually(() async {
      final summary = await bloat.call(
        'space_children',
        args: {'room': space['space']},
      );
      return summary['is_space'] == true &&
          (summary['children'] as List).contains(space['child']);
    }, description: 'joined Space and its child state');
    stdout.writeln('PASS joined Spaces and SDK child-room projection');
    await bloat.call('open', args: {'room': room});
    final threadRoot = await eventually(
      () async => (await bloat.call('messages', args: {'room': room}) as List)
          .where((m) => m['body'] == 'Independent encrypted history fixture')
          .map((m) => m['event'])
          .firstOrNull,
    );
    await bloat.call('open', args: {'room': room, 'root': threadRoot});
    await bloat.call(
      'thread_send',
      args: {
        'room': room,
        'root': threadRoot,
        'body': 'SDK queued thread reply',
      },
    );
    final reply = await eventually(
      () async => (await bloat.call('messages', args: {'room': room}) as List)
          .where(
            (m) => m['body'] == 'SDK queued thread reply' && m['event'] != null,
          )
          .firstOrNull,
    );
    requireInterop(
      reply['thread_root'] == threadRoot,
      'The queued thread reply must retain its real root.',
    );
    await bloat.call(
      'thread_read',
      args: {'room': room, 'root': threadRoot, 'event': reply['event']},
    );
    await bloat.call(
      'open',
      args: {'room': room, 'root': threadRoot, 'event': reply['event']},
    );
    await eventually(
      () async => (await bloat.call('messages', args: {'room': room}) as List)
          .any((m) => m['event'] == reply['event']),
    );
    var rejected = false;
    try {
      await bloat.call(
        'open',
        args: {
          'room': room,
          'root': r'$wrong-thread-root',
          'event': reply['event'],
        },
      );
    } on WorkerFailure catch (error) {
      rejected =
          error.message.contains('does not belong') ||
          error.message.contains('invalidInput');
    }
    requireInterop(
      rejected,
      'A context from another thread must not acquire send authority.',
    );
    stdout.writeln(
      'PASS SDK thread focus/context, durable send, private receipt and mismatched-root rejection',
    );
  } finally {
    for (final client in clients.reversed) {
      await client.close();
    }
    try {
      await js?.close();
    } finally {
      try {
        await server?.stop();
      } finally {
        await root.delete(recursive: true);
      }
    }
  }
});
