import 'dart:convert';
import 'dart:io';

bool validFixtureRun(String id) =>
    RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,95}$').hasMatch(id);

Map<String, String> _checkedEnvironment(Map<String, String> values) {
  final id = values['BLOAT_TEST_RUN'];
  if (id != null && !validFixtureRun(id)) {
    throw StateError('Invalid fixture run identifier.');
  }
  return values;
}

// Fixture entrypoints only. Normal app startup never reads this pipe.
Future<Map<String, String>> fixtureEnvironment() async {
  final environment = Map<String, String>.of(Platform.environment);
  if (environment.keys.any(
    (key) =>
        key.startsWith('BLOAT_TEST_') &&
        [
          'PASSWORD',
          'RECOVERY',
          'TOKEN',
          'SECRET',
          'CONTROL',
        ].any(key.contains),
  )) {
    throw StateError(
      'Fixture credentials must use private pipes, not process environment.',
    );
  }
  final path = environment['BLOAT_FIXTURE_CREDENTIAL_PIPE'];
  if (path == null) return _checkedEnvironment(environment);
  if (!path.endsWith('/credentials.fifo') ||
      await FileSystemEntity.isLink(path)) {
    throw StateError('Invalid fixture credential pipe.');
  }
  final data = <int>[];
  await for (final chunk in File(path).openRead()) {
    if (data.length + chunk.length > 65536) {
      throw StateError('Fixture credential pipe exceeds its limit.');
    }
    data.addAll(chunk);
  }
  final values = Map<String, String>.from(jsonDecode(utf8.decode(data)) as Map);
  if (values.keys.any((key) => !key.startsWith('BLOAT_TEST_'))) {
    throw StateError('Invalid fixture credential names.');
  }
  return _checkedEnvironment({...environment, ...values});
}
