/// SDK OAuth against a real Tuwunel issuer and real MAS/PostgreSQL identity.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_oauth_fixture.dart';
import 'lib/matrix_worker.dart';
import 'oauth_browser.dart';

String? findSessionToken(dynamic value, String key) {
  if (value is Map) {
    final found = value[key];
    if (found is String && found.isNotEmpty) return found;
    for (final child in value.values) {
      final found = findSessionToken(child, key);
      if (found != null) return found;
    }
  }
  return null;
}

String? refreshToken(dynamic record) =>
    findSessionToken(jsonDecode(record['session'] as String), 'refresh_token');

void oauthAuthChecks({
  required bool tls,
  FixtureIdentityProvider identityProvider = FixtureIdentityProvider.mas,
  bool checkDynamicState = true,
  bool legacySso = false,
}) {
  late Directory root;
  late DelegatedAuthServer provider;
  late String executable;
  FaultProxy? discoveryProxy;
  String homeserver() => discoveryProxy?.url ?? provider.server.url;
  setUpAll(() async {
    ensurePrivateUmask();
    root = await Directory('/tmp').createTemp('bloat-dart-auth-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    provider = await DelegatedAuthServer.create(
      root,
      tls: tls,
      identityProvider: identityProvider,
    );
    addTearDown(provider.close);
    await provider.start();
    await provider.register();
    if (legacySso) {
      discoveryProxy = await FaultProxy.create(provider.server.url);
      discoveryProxy!.hideOidcDiscovery = true;
      addTearDown(discoveryProxy!.close);
    }
    executable = await buildWorker();
  });

  Future<Worker> worker() async {
    final value = await Worker.start(
      executable,
      environment: {
        if (provider.ca != null) 'BLOAT_MATRIX_TEST_CA': provider.ca!.path,
      },
    );
    addTearDown(value.close);
    return value;
  }

  Future<({String url, String path, String secret})> begin(
    Worker client, {
    bool dynamic = false,
  }) async {
    final path = '${root.path}/${secureHex(8)}', secret = secureHex(32);
    final url = await client.call(
      'browser_begin',
      args: {
        'server': homeserver(),
        'path': path,
        'secret': secret,
        if (!dynamic) 'client_id': provider.clientId,
      },
    ) as String;
    expect(Uri.parse(url).host, '127.0.0.1');
    expect(Uri.parse(url).scheme, tls && !legacySso ? 'https' : 'http');
    expect(
      Uri.parse(url).path,
      contains(legacySso ? '/login/sso/' : 'authorize'),
    );
    return (url: url, path: path, secret: secret);
  }

  test('real provider refresh rotation and cold restore', () async {
    final client = await worker();
    final started = await begin(client);
    final callback = await masBrowserLogin(
      started.url,
      provider.password,
      sslContext: provider.sslContext,
    );
    final first = await client.call(
      'browser_finish',
      args: {'callback': callback},
    );
    expect(
      jsonDecode(first['session'] as String)['kind'],
      legacySso ? 'Matrix' : 'OAuth',
    );
    expect(refreshToken(first), isNotEmpty);
    final user = await client.call('whoami');
    expect(user['user'], '@alice:${provider.server.name}');
    await Future<void>.delayed(const Duration(seconds: 6));
    expect((await client.call('whoami'))['device'], first['device']);
    final rotated = await client.call('record');
    expect(
      refreshToken(rotated),
      isNot(refreshToken(first)),
      reason: 'Expired OAuth access must rotate the refresh token.',
    );
    await client.close();
    final restored = await worker();
    await restored.call(
      'restore',
      args: {
        'server': homeserver(),
        'session': rotated['session'],
        'path': started.path,
        'secret': started.secret,
      },
    );
    await Future<void>.delayed(const Duration(seconds: 6));
    expect((await restored.call('whoami'))['device'], first['device']);
    expect(
      refreshToken(await restored.call('record')),
      isNot(refreshToken(rotated)),
      reason: 'Cold restore must refresh with the saved client and token.',
    );
  });

  test('cancelled provider callback cannot create a session', () async {
    final client = await worker();
    final started = await begin(client);
    final callback = await masBrowserLogin(
      started.url,
      provider.password,
      sslContext: provider.sslContext,
    );
    await client.call('browser_cancel');
    await expectLater(
      client.call('browser_finish', args: {'callback': callback}),
      throwsA(
        isA<WorkerFailure>().having(
          (e) => e.message,
          'message',
          contains('already been used'),
        ),
      ),
    );
  });

  if (checkDynamicState) {
    test(
      'dynamic registration rejects wrong state and callback reuse',
      () async {
        final client = await worker();
        final started = await begin(client, dynamic: true);
        final callback = await masBrowserLogin(
          started.url,
          provider.password,
          sslContext: provider.sslContext,
        );
        final uri = Uri.parse(callback);
        final invalid = uri
            .replace(
              queryParameters: {
                ...uri.queryParameters,
                'state': 'incorrect-fixture-state',
              },
            )
            .toString();
        await expectLater(
          client.call('browser_finish', args: {'callback': invalid}),
          throwsA(isA<WorkerFailure>()),
        );
        await expectLater(
          client.call('browser_finish', args: {'callback': callback}),
          throwsA(
            isA<WorkerFailure>().having(
              (e) => e.message,
              'message',
              contains('already been used'),
            ),
          ),
        );
      },
    );
  }
}

void main() {
  for (final tls in [false, true]) {
    group(tls ? 'MAS upstream with trusted TLS issuer' : 'MAS upstream', () {
      oauthAuthChecks(tls: tls);
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
