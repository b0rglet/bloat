// Real loopback TLS tests; no accounts, browser, or OS trust-store changes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'lib/media_proxy_test_data.dart';
import 'matrix_fixture.dart';
import 'oauth_tls_proxy.dart';

Future<String> rawRequest(OAuthTlsProxy proxy, String target) async {
  final port = Uri.parse(proxy.url).port;
  final socket = await SecureSocket.connect(
    '127.0.0.1',
    port,
    context: proxy.clientContext,
  );
  try {
    final response = socket.cast<List<int>>().transform(utf8.decoder).join();
    socket.write(
      'GET $target HTTP/1.1\r\n'
      'Host: 127.0.0.1:$port\r\n'
      'Authorization: Bearer disposable-proxy-canary\r\n'
      'Connection: close\r\n\r\n',
    );
    await socket.flush();
    return await response.timeout(const Duration(seconds: 5));
  } finally {
    socket.destroy();
  }
}

void main() {
  late OAuthTlsProxy proxy;
  late HttpServer owned, other;
  late List<Map<String, Object?>> ownedRequests, otherRequests;
  Future<void> Function(HttpRequest)? mediaHandler;
  setUp(() async {
    ensurePrivateUmask();
    final root = await Directory.systemTemp.createTemp('bloat-tls-proxy-test-');
    addTearDown(() => root.delete(recursive: true));
    ownedRequests = [];
    otherRequests = [];
    mediaHandler = null;
    Future<HttpServer> listener(List<Map<String, Object?>> requests) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (identical(requests, ownedRequests) &&
            mediaHandler != null &&
            (request.uri.path.startsWith('/_matrix/media/') ||
                request.uri.path.startsWith('/_matrix/client/v1/media/'))) {
          await mediaHandler!(request);
          return;
        }
        final summary = <String, Object?>{
          'path': request.uri.path,
          'query': request.uri.query,
          'authorization': request.headers.value('authorization'),
          'forwarded_proto': request.headers.value('x-forwarded-proto'),
          'body': await request
              .cast<List<int>>()
              .transform(utf8.decoder)
              .join(),
        };
        requests.add(summary);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(summary));
        await request.response.close();
      });
      return server;
    }

    owned = await listener(ownedRequests);
    other = await listener(otherRequests);
    proxy = await OAuthTlsProxy.create(root, 'http://127.0.0.1:${owned.port}/');
    addTearDown(proxy.close);
  });

  test(
    'normal path and query forward to the owned upstream through real TLS',
    () async {
      final client = HttpClient(context: proxy.clientContext)
        ..findProxy = (_) => 'DIRECT';
      try {
        final request = await client.postUrl(
          Uri.parse('${proxy.url}_matrix/client/versions?fixture=1'),
        );
        request.headers.set('Authorization', 'Bearer disposable-proxy-canary');
        request.write('disposable-body');
        final response = await request.close();
        expect(response.statusCode, 200);
        expect(jsonDecode(await response.transform(utf8.decoder).join()), {
          'path': '/_matrix/client/versions',
          'query': 'fixture=1',
          'authorization': 'Bearer disposable-proxy-canary',
          'forwarded_proto': 'https',
          'body': 'disposable-body',
        });
        expect(ownedRequests, hasLength(1));
        expect(otherRequests, isEmpty);
      } finally {
        client.close(force: true);
      }
    },
  );

  for (final prefix in ['_matrix/media/v3/', '_matrix/client/v1/media/']) {
    test('real TLS streams >20 MiB media through $prefix without buffering', () async {
      const length = 20 * 1024 * 1024 + 113;
      final expected = (await sha256.bind(fixtureBytes(length)).single)
          .toString();
      final uploaded = Completer<String>();
      mediaHandler = (request) async {
        expect(
          request.headers.value('authorization'),
          'Bearer disposable-proxy-canary',
        );
        expect(request.headers.value('x-forwarded-proto'), 'https');
        if (request.method == 'POST') {
          final digest = await verifyFixtureBytes(request, length);
          uploaded.complete(digest);
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({'sha256': digest, 'bytes': length}),
          );
        } else {
          request.response.headers.contentType = ContentType.binary;
          // Deliberately chunked: forwarding must not depend on Content-Length.
          await request.response.addStream(fixtureBytes(length));
        }
        await request.response.close();
      };
      final client = HttpClient(context: proxy.clientContext)
        ..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final upload = await client.postUrl(
        Uri.parse('${proxy.url}${prefix}upload'),
      );
      upload.headers.set('Authorization', 'Bearer disposable-proxy-canary');
      if (prefix.startsWith('_matrix/media/')) upload.contentLength = length;
      await upload.addStream(fixtureBytes(length));
      final response = await upload.close();
      expect(response.statusCode, 200);
      expect(jsonDecode(await response.transform(utf8.decoder).join()), {
        'sha256': expected,
        'bytes': length,
      });
      expect(await uploaded.future, expected);
      final download = await client.getUrl(
        Uri.parse('${proxy.url}${prefix}download/fixture/content'),
      );
      download.headers.set('Authorization', 'Bearer disposable-proxy-canary');
      final content = await download.close();
      expect(content.statusCode, 200);
      expect(await verifyFixtureBytes(content, length), expected);
      expect(otherRequests, isEmpty);
    });
  }

  test('non-media OAuth bodies keep the original 2 MiB bound', () async {
    final client = HttpClient(context: proxy.clientContext)
      ..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    final request = await client.postUrl(Uri.parse('${proxy.url}oauth/token'));
    await request.addStream(fixtureBytes(2 * 1024 * 1024 + 1));
    try {
      final response = await request.close();
      expect(response.statusCode, 413);
      await response.drain<void>();
    } on HttpException {
      // Cancelling the oversized request stream may close its connection
      // before a 413 header can be delivered. It must never reach upstream.
    }
    expect(ownedRequests, isEmpty);
  });

  test(
    'real TLS plus owned Unix-socket gateway streams >20 MiB both ways',
    () async {
      const length = 20 * 1024 * 1024 + 113;
      final root = await Directory.systemTemp.createTemp(
        'bloat-media-gateway-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      final child = File('${root.path}/child.dart');
      final data = File('${repoRoot.path}/tool/lib/media_proxy_test_data.dart')
          .uri;
      await child.writeAsString('''
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '$data';
Future<void> main() async {
  final server = await HttpServer.bind(InternetAddress(Platform.environment['BLOAT_FIXTURE_SOCKET']!, type: InternetAddressType.unix), 0);
  server.listen((request) async {
    if (request.uri.path.startsWith('/_matrix/client/v1/media/')) {
      if (request.method == 'POST') {
        final digest = await verifyFixtureBytes(request, $length);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'sha256': digest, 'bytes': $length}));
      } else {
        request.response.headers.contentType = ContentType.binary;
        await request.response.addStream(fixtureBytes($length));
      }
    } else {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'versions': ['v1.11'], 'path': request.uri.path}));
    }
    await request.response.close();
  });
  await Completer<void>().future;
}
''');
      final gateway = await LocalMatrixServer.create(
        Directory('${root.path}/gateway'),
        commandOverride: [
          Platform.resolvedExecutable,
          '--packages=${repoRoot.path}/.dart_tool/package_config.json',
          child.path,
        ],
      );
      addTearDown(gateway.stop);
      await gateway.start();
      final tls = await OAuthTlsProxy.create(
        Directory('${root.path}/tls'),
        gateway.url,
      );
      addTearDown(tls.close);
      final client = HttpClient(context: tls.clientContext)
        ..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final expected = (await sha256.bind(fixtureBytes(length)).single)
          .toString();
      final upload = await client.postUrl(
        Uri.parse('${tls.url}_matrix/client/v1/media/upload'),
      );
      upload.contentLength = length;
      await upload.addStream(fixtureBytes(length));
      final result = await upload.close();
      expect(result.statusCode, 200);
      expect(jsonDecode(await result.transform(utf8.decoder).join()), {
        'sha256': expected,
        'bytes': length,
      });
      final download = await client.getUrl(
        Uri.parse('${tls.url}_matrix/client/v1/media/download/fixture/content'),
      );
      final response = await download.close();
      expect(response.statusCode, 200);
      expect(await verifyFixtureBytes(response, length), expected);
    },
    timeout: const Timeout(Duration(seconds: 60)),
    onPlatform: const {
      'windows': Skip(
        "Requires the owned Matrix fixture's Unix-domain socket.",
      ),
    },
  );

  test(
    'streamed media redirects do not receive forwarded credentials',
    () async {
      mediaHandler = (request) async {
        request.response.statusCode = 307;
        request.response.headers.set(
          'Location',
          'http://127.0.0.1:${other.port}/unowned',
        );
        await request.response.close();
      };
      final client = HttpClient(context: proxy.clientContext)
        ..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(
        Uri.parse('${proxy.url}_matrix/media/v3/download/fixture/redirect'),
      );
      request.followRedirects = false;
      request.headers.set('Authorization', 'Bearer disposable-proxy-canary');
      final response = await request.close();
      expect(response.statusCode, 307);
      await response.drain<void>();
      expect(otherRequests, isEmpty);
    },
  );

  test(
    'absolute unowned target cannot receive an Authorization header',
    () async {
      final response = await rawRequest(
        proxy,
        'http://127.0.0.1:${other.port}/unowned',
      );
      expect(response, startsWith('HTTP/1.1 400 '));
      expect(ownedRequests, isEmpty);
      expect(otherRequests, isEmpty);
    },
  );

  test('absolute owned and network-path targets are rejected as forward-proxy syntax', () async {
    for (final target in [
      'http://127.0.0.1:${owned.port}/absolute',
      '//127.0.0.1:${other.port}/network-path',
    ]) {
      expect(await rawRequest(proxy, target), startsWith('HTTP/1.1 400 '));
    }
    expect(ownedRequests, isEmpty);
    expect(otherRequests, isEmpty);
  });
}
