/// No-account ownership regressions. Fake children test readiness, not Matrix.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'matrix_fixture.dart';

void main() {
  const unixGateway = {
    'windows': Skip("Requires the owned Matrix fixture's Unix-domain socket."),
  };

  late Directory root;
  late File child;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-readiness-test-');
    await fixturePrivateDirectory(root);
    child = File('${root.path}/child.dart');
    await child.writeAsString(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  if(args.isNotEmpty&&args[0]=='ready'){
    final server=await HttpServer.bind(InternetAddress(Platform.environment['BLOAT_FIXTURE_SOCKET']!,type:InternetAddressType.unix),0);
    server.listen((request)async{request.response.headers.contentType=ContentType.json;request.response.write(jsonEncode({'versions':['v1.11'],'path':request.uri.path}));await request.response.close();});
    await Completer<void>().future;
  }
  if(args.isNotEmpty&&args[0]=='redirect'){
    final server=await HttpServer.bind(InternetAddress(Platform.environment['BLOAT_FIXTURE_SOCKET']!,type:InternetAddressType.unix),0);
    server.listen((request)async{request.response.statusCode=302;request.response.headers.set('Location',args[1]);await request.response.close();});
  }
  await Future<void>.delayed(const Duration(milliseconds:500));exit(23);
}
''');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  Future<HttpServer> listener(void Function(HttpRequest) respond) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(respond);
    addTearDown(() => server.close(force: true));
    return server;
  }

  test(
    'an unrelated versions listener cannot report the child ready',
    () async {
      final paths = <String>[];
      final other = await listener((request) {
        paths.add(request.uri.path);
        request.response.write(
          jsonEncode({
            'versions': ['v1.11'],
            readinessField: 'another-launch',
          }),
        );
        request.response.close();
      });
      final server = await LocalMatrixServer.create(
        Directory('${root.path}/server'),
        port: other.port,
        commandOverride: ['dart', child.path],
      );
      addTearDown(server.stop);
      await expectLater(server.start(), throwsA(isA<SocketException>()));
      expect(
        paths,
        isEmpty,
        reason:
            'Port ownership must fail before contacting an unrelated listener.',
      );
      expect(server.process, isNull);
      expect(server.log, isNull);
    },
    onPlatform: unixGateway,
  );
  test(
    'readiness preserves overrides and rotates its nonce every launch',
    () async {
      final overrides = <String, dynamic>{
        'server_name': 'custom.local',
        'public_baseurl': 'https://custom.local/',
        'extra_well_known_client_content': {
          'org.example.fixture': {'preserved': true},
        },
        'fixture_custom_limit': 17,
      };
      final server = await LocalMatrixServer.create(
        Directory('${root.path}/server'),
        extraConfig: overrides,
        commandOverride: ['dart', child.path],
      );
      addTearDown(server.stop);
      final original =
          jsonDecode(await server.configurationFile.readAsString()) as Map;
      original['fixture_listeners'] = [
        {
          'port': 12345,
          'type': 'metrics',
          'bind_addresses': ['127.0.0.1'],
        },
      ];
      await server.configurationFile.writeAsString(jsonEncode(original));
      final nonces = <String>[];
      for (var run = 0; run < 2; run++) {
        await expectLater(server.start(), throwsA(isA<StateError>()));
        final current =
            jsonDecode(await server.configurationFile.readAsString()) as Map;
        expect(current['server_name'], overrides['server_name']);
        expect(current['public_baseurl'], overrides['public_baseurl']);
        expect(current['fixture_custom_limit'], 17);
        expect(current['fixture_listeners'], original['fixture_listeners']);
        expect(
          current['extra_well_known_client_content']['org.example.fixture'],
          {'preserved': true},
        );
        nonces.add(
          current['extra_well_known_client_content'][readinessField] as String,
        );
      }
      expect(nonces[0], isNot(nonces[1]));
      expect(
        (overrides['extra_well_known_client_content'] as Map).containsKey(
          readinessField,
        ),
        isFalse,
      );
    },
    onPlatform: unixGateway,
  );
  test('readiness never follows a redirect to another listener', () async {
    final hits = <String>[];
    final destination = await listener((request) {
      hits.add(request.uri.path);
      request.response.write('{}');
      request.response.close();
    });
    final server = await LocalMatrixServer.create(
      Directory('${root.path}/server'),
      commandOverride: [
        'dart',
        child.path,
        'redirect',
        'http://127.0.0.1:${destination.port}/redirected',
      ],
    );
    addTearDown(server.stop);
    await expectLater(server.start(), throwsA(isA<StateError>()));
    expect(hits, isEmpty);
  }, onPlatform: unixGateway);
  test('a failed child launch closes its private log', () async {
    final server = await LocalMatrixServer.create(
      Directory('${root.path}/server'),
      commandOverride: ['${root.path}/missing-dart'],
    );
    await expectLater(server.start(), throwsA(isA<ProcessException>()));
    expect(server.process, isNull);
    expect(server.log, isNull);
  }, onPlatform: unixGateway);
  Future<String> rawRequest(int port, String target) async {
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    socket.write(
      'GET $target HTTP/1.1\r\nHost: 127.0.0.1:$port\r\nAuthorization: Bearer synthetic-fixture-token\r\nConnection: close\r\n\r\n',
    );
    await socket.flush();
    try {
      return await utf8.decoder
          .bind(socket)
          .join()
          .timeout(const Duration(seconds: 5));
    } finally {
      socket.destroy();
    }
  }

  test(
    'FaultProxy rejects absolute targets before forwarding authorization',
    () async {
      final ownedHits = <String>[], unownedHits = <String>[];
      final owned = await listener((request) {
        ownedHits.add(request.uri.path);
        request.response.write('{}');
        request.response.close();
      });
      final unowned = await listener((request) {
        unownedHits.add(
          request.headers.value(HttpHeaders.authorizationHeader) ?? 'missing',
        );
        request.response.write('{}');
        request.response.close();
      });
      final proxy = await FaultProxy.create('http://127.0.0.1:${owned.port}');
      addTearDown(proxy.close);
      for (final target in [
        'http://127.0.0.1:${unowned.port}/escaped',
        'https://127.0.0.1:${unowned.port}/escaped',
        '//127.0.0.1:${unowned.port}/escaped',
      ]) {
        expect(
          await rawRequest(proxy.http.port, target),
          startsWith('HTTP/1.1 400'),
        );
      }
      expect(unownedHits, isEmpty);
      expect(ownedHits, isEmpty);
      expect(
        await rawRequest(proxy.http.port, '/normal?fixture=1'),
        startsWith('HTTP/1.1 200'),
      );
      expect(ownedHits, ['/normal']);
      expect(unownedHits, isEmpty);
    },
  );
  test('owned gateway accepts only origin request targets', () async {
    final unownedHits = <String>[];
    final unowned = await listener((request) {
      unownedHits.add(request.uri.path);
      request.response.write('{}');
      request.response.close();
    });
    final server = await LocalMatrixServer.create(
      Directory('${root.path}/ready-server'),
      commandOverride: ['dart', child.path, 'ready'],
    );
    addTearDown(server.stop);
    await server.start();
    for (final target in [
      'http://127.0.0.1:${unowned.port}/escaped',
      '//127.0.0.1:${unowned.port}/escaped',
    ]) {
      expect(await rawRequest(server.port, target), startsWith('HTTP/1.1 400'));
    }
    expect(unownedHits, isEmpty);
    expect(
      (await rawRequest(server.port, '/normal?fixture=1')),
      contains('"path":"/normal"'),
    );
  }, onPlatform: unixGateway);

  test(
    'proxy request observation reports categories without identities',
    () async {
      final observed = <String>[];
      final upstream = await listener((request) {
        request.response.write('{}');
        request.response.close();
      });
      final proxy = await FaultProxy.create(
        'http://127.0.0.1:${upstream.port}',
        onRequest: observed.add,
      );
      addTearDown(proxy.close);
      for (final path in [
        '/_matrix/client/v3/sync?since=private-token',
        '/_matrix/client/v3/rooms/private-room/messages?from=private-token',
        '/_matrix/client/v3/rooms/private-room/context/private-event',
        '/_matrix/client/v1/rooms/private-room/relations/private-event/m.replace?from=private-token',
        '/_matrix/client/v3/keys/query',
        '/_matrix/client/v3/pushrules/global/override/private-room',
        '/_matrix/client/v1/media/download/private-server/private-media',
        '/_matrix/media/v3/download/private-server/private-media',
        '/_matrix/client/v3/account/whoami',
      ]) {
        expect(
          await rawRequest(proxy.http.port, path),
          startsWith('HTTP/1.1 200'),
        );
      }
      expect(observed, [
        'sync',
        'messages',
        'context',
        'relations',
        'keys',
        'push_rules',
        'media_download',
        'media_download',
        'other',
      ]);
    },
  );

  test(
    'signature fault preserves other key endpoints and is reversible',
    () async {
      final forwarded = <String>[];
      final upstream = await listener((request) {
        forwarded.add(request.uri.path);
        request.response.write('{}');
        request.response.close();
      });
      final proxy = await FaultProxy.create('http://127.0.0.1:${upstream.port}')
        ..rejectSignatureUploads = true;
      addTearDown(proxy.close);
      await expectLater(
        matrixRequest(
          proxy.url,
          '/_matrix/client/v3/keys/signatures/upload',
          body: <String, dynamic>{},
        ),
        throwsA(isA<MatrixHttpException>()),
      );
      expect(proxy.rejectedSignatureUploads, 1);
      expect(forwarded, isEmpty);
      await matrixRequest(
        proxy.url,
        '/_matrix/client/v3/keys/device_signing/upload',
        body: <String, dynamic>{},
      );
      proxy.rejectSignatureUploads = false;
      await matrixRequest(
        proxy.url,
        '/_matrix/client/v3/keys/signatures/upload',
        body: <String, dynamic>{},
      );
      expect(forwarded, [
        '/_matrix/client/v3/keys/device_signing/upload',
        '/_matrix/client/v3/keys/signatures/upload',
      ]);
    },
  );

  test(
    'held sync permits state changes and releases the original reply',
    () async {
      final syncSeen = Completer<void>();
      final upstream = await listener((request) {
        request.response.write(jsonEncode({'path': request.uri.path}));
        request.response.close();
        if (request.uri.path.endsWith('/sync')) syncSeen.complete();
      });
      final proxy = await FaultProxy.create('http://127.0.0.1:${upstream.port}')
        ..holdSyncResponses = true;
      addTearDown(proxy.close);
      var completed = false;
      final sync = matrixRequest(proxy.url, '/_matrix/client/v3/sync').then((
        value,
      ) {
        completed = true;
        return value;
      });
      await syncSeen.future;
      await matrixRequest(
        proxy.url,
        '/_matrix/client/v3/keys/query',
        body: <String, dynamic>{},
      );
      expect(completed, isFalse);
      proxy.holdSyncResponses = false;
      proxy.releaseSync.set();
      expect((await sync as Map)['path'], '/_matrix/client/v3/sync');
    },
  );

  test(
    'simulated signing UIAA forwards only a valid account/session/password',
    () async {
      var forwarded = 0;
      final upstream = await listener((request) {
        forwarded++;
        request.response.write('{}');
        request.response.close();
      });
      final password = fixtureSecret(24);
      final proxy = await FaultProxy.create('http://127.0.0.1:${upstream.port}')
        ..requireSigningPassword(userId: '@fresh:fixture', password: password);
      addTearDown(proxy.close);
      Future<dynamic> upload([Map<String, Object?>? auth]) => matrixRequest(
        proxy.url,
        '/_matrix/client/v3/keys/device_signing/upload',
        body: {'auth': ?auth},
      );
      Future<Map> challenge(Future<dynamic> request) async {
        try {
          await request;
        } on MatrixHttpException catch (error) {
          expect(error.statusCode, 401);
          return error.body as Map;
        }
        fail('The fixture did not require password UIAA.');
      }

      final first = await challenge(upload());
      expect(first['flows'], [
        {
          'stages': ['m.login.password'],
        },
      ]);
      expect(
        first['session'] is String && (first['session'] as String).isNotEmpty,
        true,
      );
      Map<String, Object?> auth({
        String? user,
        String? secret,
        String? session,
      }) => {
        'type': 'm.login.password',
        'session': session ?? first['session'],
        'identifier': {'type': 'm.id.user', 'user': user ?? '@fresh:fixture'},
        'password': secret ?? password,
      };
      final rejected = await challenge(upload(auth(secret: '$password-wrong')));
      expect(rejected['errcode'], 'M_FORBIDDEN');
      await challenge(upload(auth(user: '@other:fixture')));
      await challenge(upload(auth(session: fixtureSecret(24))));
      expect(forwarded, 0);
      await upload(auth());
      expect(forwarded, 1);
      expect(proxy.acceptedSigningPasswords, 1);
      expect(proxy.rejectedSigningPasswords, 2);
      await matrixRequest(
        proxy.url,
        '/_matrix/client/v3/keys/signatures/upload',
        body: <String, Object?>{},
      );
      expect(forwarded, 2);
    },
  );
}
