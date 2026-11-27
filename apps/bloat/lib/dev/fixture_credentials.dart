import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

bool validFixtureRun(String id) =>
    RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,95}$').hasMatch(id);

bool validFixtureServer(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      uri.scheme == 'http' &&
      uri.host == '127.0.0.1' &&
      uri.hasPort &&
      uri.port > 0 &&
      uri.port <= 65535 &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      (uri.path.isEmpty || uri.path == '/');
}

Map<String, String> _checkedEnvironment(Map<String, String> values) {
  final id = values['BLOAT_TEST_RUN'];
  if (id != null && !validFixtureRun(id)) {
    throw StateError('Invalid fixture run identifier.');
  }
  return values;
}

// Fixture entrypoints only. Normal app startup never reads this pipe.
Future<Map<String, String>> fixtureEnvironment({
  bool profileFixture = false,
}) async {
  if (profileFixture && Platform.isMacOS) {
    // Confirm the identity before this probe opens the credential pipe,
    // writes an account or reconciles delivered notifications.
    final identifier = await const MethodChannel('dev.slopbot.bloat/desktop')
        .invokeMethod<String>('bundleIdentifier');
    if (identifier != 'dev.slopbot.bloat.profile-fixture') {
      throw StateError(
        'This probe requires the isolated macOS profile fixture.',
      );
    }
  }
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
