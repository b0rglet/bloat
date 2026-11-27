/// Private public-API child with bounded, unprinted diagnostic retention.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'worker_reply_iterator.dart';
import 'native_fixture.dart';
import 'tool_runtime.dart';

class SecurityProbe {
  SecurityProbe._(this.process) {
    _iterator = WorkerReplyIterator(_responses.stream);
    _reader = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              final value = jsonDecode(line);
              if (value is Map && value['bloat_test'] == true) {
                _responses.add(Map<String, dynamic>.from(value));
              }
            } on FormatException {
              /* Public-API child startup text is not a reply. */
            }
          },
          onDone: () {
            unawaited(_responses.close());
          },
          onError: _responses.addError,
        );
    _errorReader = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          _errors.add(line.length > 2048 ? line.substring(0, 2048) : line);
          if (_errors.length > 200) _errors.removeAt(0);
        });
    unawaited(
      process.exitCode.then((value) {
        _exitCode = value;
      }),
    );
  }
  static Future<SecurityProbe> start({
    File? ca,
    bool diagnostics = false,
    List<String>? command,
  }) async {
    final environment = {
      ...Platform.environment,
      'BLOAT_FEATURE_PIPE': '1',
      'BLOAT_CORE_DIAGNOSTICS': diagnostics ? '1' : '0',
    }..remove('BLOAT_MATRIX_TEST_CA');
    if (ca != null) environment['BLOAT_MATRIX_TEST_CA'] = ca.path;
    final directory = command == null && (ca != null || diagnostics)
        ? await nativeFixtureCheckout()
        : repoRoot;
    command ??= [
      'dart',
      'run',
      'packages/bloat_matrix/tool/features_pipe_probe.dart',
    ];
    final probe = SecurityProbe._(
      await Process.start(
        command.first,
        command.skip(1).toList(),
        workingDirectory: directory.path,
        environment: environment,
        includeParentEnvironment: false,
      ),
    );
    registerToolCleanup(probe.close);
    return probe;
  }

  final Process process;
  final _responses = StreamController<Map<String, dynamic>>();
  late final WorkerReplyIterator<Map<String, dynamic>> _iterator;
  late final StreamSubscription<String> _reader, _errorReader;
  final _errors = <String>[];
  List<String> get errors => List.unmodifiable(_errors);
  Future<void> _tail = Future.value();
  bool _closed = false, _unusable = false;
  int? _exitCode;

  Future<dynamic> call(
    String operation, {
    Map<String, dynamic> args = const {},
    bool expectError = false,
    Duration timeout = const Duration(seconds: 90),
  }) {
    final operationResult = _tail.then((_) async {
      try {
        if (_closed || _unusable) {
          throw const ToolFailure(
            'The public API security child is no longer available.',
          );
        }
        process.stdin.writeln(jsonEncode({...args, 'op': operation}));
        await process.stdin.flush();
        final hasValue = await _iterator.moveNext();
        // Another call's deadline killed the child while this request was in
        // flight. macOS fails the blocked flush with a pipe error; Linux lets
        // the flush complete and only ends the reply stream.
        if (!hasValue && _unusable) {
          throw ToolFailure(
            'Public API security fixture pipe failed: $operation.',
          );
        }
        if (!hasValue ||
            _iterator.current.containsKey('error') != expectError) {
          throw ToolFailure('Public API security fixture failed: $operation.');
        }
        return _iterator.current['result'];
      } on IOException {
        _unusable = true;
        process.kill(ProcessSignal.sigkill);
        throw ToolFailure(
          'Public API security fixture pipe failed: $operation.',
        );
      }
    });
    _tail = operationResult.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operationResult.timeout(
      timeout,
      onTimeout: () {
        _unusable = true;
        process.kill(ProcessSignal.sigkill);
        throw ToolFailure('Public API security fixture timed out: $operation.');
      },
    );
  }

  Future<void>? _closing;
  Future<void> close({
    Duration timeout = const Duration(seconds: 15),
    Duration terminationTimeout = const Duration(seconds: 10),
  }) => _closing ??= _close(timeout, terminationTimeout);

  Future<void> _close(Duration timeout, Duration terminationTimeout) async {
    if (_closed) return;
    try {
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
    } finally {
      _closed = true;
      try {
        await process.stdin.close();
      } catch (_) {
        /* Child may already have closed the pipe. */
      }
      await _iterator.cancel();
      await _reader.cancel();
      await _errorReader.cancel();
      if (!_responses.isClosed) await _responses.close();
    }
  }
}
