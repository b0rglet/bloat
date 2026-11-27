/// Private child-process OAuth protocol. Session records stay in owned pipes/RAM.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'native_fixture.dart';
import 'tool_runtime.dart';

class OAuthProbe {
  OAuthProbe._(this.process) {
    _iterator = StreamIterator(_messages.stream);
    _reader = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              final value = jsonDecode(line);
              if (value is Map && value.containsKey('stage')) {
                _messages.add(Map<String, dynamic>.from(value));
              }
            } on FormatException {
              /* Tool startup text is never a protocol reply. */
            }
          },
          onDone: () {
            _messages.add({'stage': 'closed'});
            unawaited(_messages.close());
          },
          onError: (Object _) {
            _messages.add({'stage': 'closed'});
          },
        );
    _errors = process.stderr.drain<void>();
  }

  static Future<OAuthProbe> start(
    Map<String, dynamic> configuration, {
    bool trustCa = true,
    List<String>? command,
    Directory? directory,
  }) async {
    final environment = {...Platform.environment, 'BLOAT_OAUTH_PIPE': '1'}
      ..remove('BLOAT_MATRIX_TEST_CA');
    if (trustCa && configuration['ca'] is String) {
      environment['BLOAT_MATRIX_TEST_CA'] = configuration['ca'] as String;
    }
    // The driver itself is a direct Dart CLI. This intentional public-API child
    // uses dart run so the mandatory source/hash native-asset hook supplies its
    // @Native mapping; no unverified library path is accepted here.
    final needsFixture = command == null && configuration['ca'] is String;
    directory = needsFixture
        ? await nativeFixtureCheckout()
        : (directory ?? repoRoot);
    command ??= [
      'dart',
      'run',
      'packages/bloat_matrix/tool/oauth_pipe_probe.dart',
    ];
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: directory.path,
      environment: environment,
      includeParentEnvironment: false,
    );
    final probe = OAuthProbe._(process);
    try {
      await probe.send(configuration);
      registerToolCleanup(probe.close);
      return probe;
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await probe._dispose();
      rethrow;
    }
  }

  final Process process;
  final _messages = StreamController<Map<String, dynamic>>();
  late final StreamIterator<Map<String, dynamic>> _iterator;
  late final StreamSubscription<String> _reader;
  late final Future<void> _errors;
  bool _closed = false;

  Future<void> send(Map<String, dynamic> value) async {
    process.stdin.writeln(jsonEncode(value));
    await process.stdin.flush();
  }

  Future<Map<String, dynamic>> receive(
    String stage, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    try {
      if (!await _iterator.moveNext().timeout(timeout)) {
        throw const ToolFailure(
          'The private OAuth child closed its reply pipe.',
        );
      }
      final value = _iterator.current;
      if (value['stage'] != stage) {
        const categories = {
          'network',
          'invalidInput',
          'authentication',
          'sessionExpired',
          'roomUnavailable',
          'encryption',
          'storage',
          'cancelled',
          'unsupported',
          'closed',
          'StateError',
          'FormatException',
          'TimeoutException',
        };
        final category =
            value['stage'] == 'error' && categories.contains(value['category'])
            ? value['category']
            : 'protocol';
        throw ToolFailure(
          'Manual OAuth probe did not reach $stage; category=$category.',
        );
      }
      return value;
    } on TimeoutException {
      throw ToolFailure(
        'Manual OAuth probe did not reach $stage before its deadline.',
      );
    }
  }

  Future<void> _dispose() async {
    if (_closed) return;
    _closed = true;
    await _reader.cancel();
    await _iterator.cancel();
    await _messages.close();
    await _errors;
  }

  Future<void> close({
    int expectedCode = 0,
    Duration timeout = const Duration(seconds: 15),
    Duration terminationTimeout = const Duration(seconds: 10),
  }) async {
    if (_closed) return;
    try {
      try {
        await process.stdin.close();
      } catch (_) {
        /* Child may already have exited. */
      }
      final code = await process.exitCode.timeout(timeout);
      if (code != expectedCode) {
        throw const ToolFailure(
          'The private OAuth child did not exit cleanly.',
        );
      }
    } on TimeoutException {
      process.kill(ProcessSignal.sigterm);
      try {
        await process.exitCode.timeout(terminationTimeout);
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
      throw const ToolFailure(
        'The private OAuth child did not exit before its deadline.',
      );
    } finally {
      await _dispose();
    }
  }
}

String? findToken(Object? value, String key) {
  if (value is! Map) return null;
  final token = value[key];
  if (token is String && token.isNotEmpty) return token;
  for (final child in value.values) {
    final found = findToken(child, key);
    if (found != null) return found;
  }
  return null;
}

Map<String, dynamic> privateSession(String value) {
  try {
    return Map<String, dynamic>.from(jsonDecode(value) as Map);
  } catch (_) {
    throw const ToolFailure('The private OAuth session record is malformed.');
  }
}
