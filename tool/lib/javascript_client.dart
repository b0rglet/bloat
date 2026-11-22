/// Independent Matrix JS client over a private credential pipe.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'worker_reply_iterator.dart';
import 'tool_runtime.dart';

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
    _iterator = WorkerReplyIterator(_responses.stream);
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
  late final WorkerReplyIterator<Map<String, dynamic>> _iterator;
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
          // Another call's deadline killed the child while this request was in
          // flight. macOS fails the blocked flush with a pipe error; Linux lets
          // the flush complete and only ends the reply stream.
          throw ToolFailure(
            _unusable
                ? 'Independent client pipe failed: $op.'
                : 'Independent client exited: $op.',
          );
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
