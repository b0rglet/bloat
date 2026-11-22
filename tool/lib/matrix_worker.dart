/// Private-pipe client for the real Rust Matrix fixture worker.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'worker_reply_iterator.dart';
import 'tool_runtime.dart' show repoRoot;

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
  ], workingDirectory: repoRoot.path);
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
    _iterator = WorkerReplyIterator(_responses.stream);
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
      workingDirectory: (directory ?? repoRoot).path,
      environment: {...Platform.environment, ...?environment},
    ),
  );

  final Process process;
  final _responses = StreamController<dynamic>();
  late final WorkerReplyIterator<dynamic> _iterator;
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
          // Another call's deadline killed the child while this request was in
          // flight. macOS fails the blocked flush with a pipe error; Linux lets
          // the flush complete and only ends the reply stream.
          if (_unusable) {
            throw WorkerFailure('Local client pipe failed during: $op.');
          }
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
