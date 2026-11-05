// Real loopback TLS tests; no accounts, browser, or OS trust-store changes.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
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
  setUp(() async {
    ensurePrivateUmask();
    final root = await Directory.systemTemp.createTemp('bloat-tls-proxy-test-');
    addTearDown(() => root.delete(recursive: true));
    ownedRequests = [];
    otherRequests = [];
    Future<HttpServer> listener(List<Map<String, Object?>> requests) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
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
