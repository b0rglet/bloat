/// Actual pinned Rust homeserver readiness; no account or GUI required.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'matrix_fixture.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-owned-tuwunel-test-');
    await fixturePrivateDirectory(root);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test(
    'owned Tuwunel serves its nonce and preserves identity and metadata',
    () async {
      final server = await LocalMatrixServer.create(
        Directory('${root.path}/server'),
        name: 'owned.local',
        extraConfig: {
          'extra_well_known_client_content': {
            'org.example.fixture': {'retained': true},
          },
        },
      );
      addTearDown(server.stop);
      expect(await server.start(), same(server));
      final metadata = await matrixRequest(
        server.url,
        '/.well-known/matrix/client',
      );
      final config =
          jsonDecode(await server.configurationFile.readAsString()) as Map;
      expect(config['server_name'], 'owned.local');
      expect(metadata['m.homeserver']['base_url'], '${server.url}/');
      expect(metadata['org.example.fixture'], {'retained': true});
      expect(
        metadata[readinessField],
        config['extra_well_known_client_content'][readinessField],
      );
      expect(server.isRunning, isTrue);
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
  test('persistent fixture provisions users over its private socket', () async {
    final server = await LocalMatrixServer.create(
      Directory('${root.path}/private'),
      privateRegistration: true,
    );
    addTearDown(server.stop);
    await server.start();
    expect(
      await server.register('reader', fixtureSecret(24)),
      '@reader:bloat.local',
    );
    await expectLater(
      matrixRequest(
        server.url,
        '/_matrix/client/v3/register',
        body: {'username': 'guest'},
      ),
      throwsA(
        isA<MatrixHttpException>().having((e) => e.statusCode, 'status', 403),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 4)));
  test('a public port collision rejects the unrelated listener', () async {
    final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    listener.listen((r) {
      r.response.write('{"versions":["v1.11"]}');
      r.response.close();
    });
    addTearDown(() => listener.close(force: true));
    final server = await LocalMatrixServer.create(
      Directory('${root.path}/server'),
      port: listener.port,
    );
    addTearDown(server.stop);
    await expectLater(server.start(), throwsA(isA<SocketException>()));
    expect(server.process, isNull);
    expect(server.log, isNull);
  });
}
