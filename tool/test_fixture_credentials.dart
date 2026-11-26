import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'fixture_credentials.dart';
import 'lib/tool_runtime.dart';

void main() {
  const unixFifo = {'windows': Skip('Requires private POSIX FIFOs.')};

  late Directory temporary;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp(
      'bloat-dart-credentials-',
    );
  });
  tearDown(() async {
    await cleanupFixtureCredentials();
    if (await temporary.exists()) await temporary.delete(recursive: true);
  });

  test(
    'private one-use pipe strips secrets and reaches an actual Dart child',
    () async {
      final source = {
        'BLOAT_TEST_PASSWORD': 'disposable-canary',
        'BLOAT_TEST_ALICE_RECOVERY': 'disposable-recovery',
        'BLOAT_TEST_SERVER': 'http://127.0.0.1:1',
      };
      final environment = await secureEnvironment(
        source,
        bundleIdentifier: 'dev.slopbot.bloat.fixture-test',
        home: temporary,
      );
      expect(jsonEncode(environment), isNot(contains('disposable-canary')));
      expect(environment['BLOAT_TEST_SERVER'], source['BLOAT_TEST_SERVER']);
      final pipe = File(environment[fixtureCredentialKey]!);
      if (Platform.isMacOS) {
        expect(
          pipe.path,
          contains('/Containers/dev.slopbot.bloat.fixture-test/'),
        );
      }
      final reader = File('${temporary.path}/reader.dart');
      await reader.writeAsString('''
import 'dart:io';
import 'dart:convert';
Future<void> main() async {
 final value = jsonDecode(await File(Platform.environment['$fixtureCredentialKey']!).readAsString()) as Map;
 if(value['BLOAT_TEST_PASSWORD']!='disposable-canary' || value['BLOAT_TEST_ALICE_RECOVERY']!='disposable-recovery') exit(1);
 stdout.writeln('private reader passed');
}
''');
      final result = await Process.run(
        Platform.resolvedExecutable,
        [reader.path],
        environment: environment,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 10));
      expect(result.exitCode, 0, reason: 'The child must read private IPC.');
      expect(result.stdout, contains('private reader passed'));
      await cleanupFixtureCredentials();
      expect(activeFixtureCredentialWriters, 0);
      expect(await pipe.parent.exists(), isFalse);
    },
    onPlatform: unixFifo,
  );

  test(
    'cleanup cancels an unread writer without waiting for a reader',
    () async {
      final environment = await secureEnvironment({
        'BLOAT_TEST_TOKEN': 'disposable',
      }, home: temporary);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(activeFixtureCredentialWriters, 1);
      await cleanupFixtureCredentials().timeout(const Duration(seconds: 2));
      expect(activeFixtureCredentialWriters, 0);
      expect(
        await File(environment[fixtureCredentialKey]!).parent.exists(),
        isFalse,
      );
    },
    onPlatform: unixFifo,
  );

  test('slow reader does not expire during build retries', () async {
    final environment = await secureEnvironment({
      'BLOAT_TEST_SECRET': 'disposable',
    }, home: temporary);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(activeFixtureCredentialWriters, 1);
    expect(
      jsonDecode(await File(environment[fixtureCredentialKey]!).readAsString()),
      {'BLOAT_TEST_SECRET': 'disposable'},
    );
    await cleanupFixtureCredentials();
  }, onPlatform: unixFifo);

  test('cleanup cancels backpressure from a connected reader', () async {
    final environment = await secureEnvironment({
      'BLOAT_TEST_PASSWORD': 'x' * 60000,
    }, home: temporary);
    final posix = PosixTools.instance;
    final fd = posix.open(
      environment[fixtureCredentialKey]!,
      posix.nonBlock | posix.closeOnExec,
    );
    expect(fd, greaterThanOrEqualTo(0));
    try {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await cleanupFixtureCredentials().timeout(const Duration(seconds: 2));
      expect(activeFixtureCredentialWriters, 0);
    } finally {
      posix.close(fd);
    }
  }, onPlatform: unixFifo);

  test(
    'payload bound and bundle path validation fail before creating a writer',
    () async {
      await expectLater(
        secureEnvironment({
          'BLOAT_TEST_PASSWORD': 'x' * 65536,
        }, home: temporary),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'reason',
            contains('pipe limit'),
          ),
        ),
      );
      await expectLater(
        secureEnvironment(
          {'BLOAT_TEST_PASSWORD': 'x'},
          home: temporary,
          bundleIdentifier: '../another-container',
        ),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'reason',
            contains('bundle identity'),
          ),
        ),
      );
      expect(activeFixtureCredentialWriters, 0);
    },
  );
}
